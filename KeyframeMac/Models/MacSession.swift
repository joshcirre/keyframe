import Foundation
import AudioToolbox

// MARK: - Unified MIDI Control Bindings

enum ControlMIDIMessageType: String, Codable, CaseIterable, Equatable {
    case controlChange
    case noteOn

    var displayName: String {
        switch self {
        case .controlChange: return "Control Change"
        case .noteOn: return "Note"
        }
    }
}

enum ControlBindingBehavior: String, Codable, CaseIterable, Equatable {
    case continuous
    case trigger
    case toggle
    case momentary

    var displayName: String { rawValue.capitalized }
}

struct ControlMIDIInput: Codable, Equatable {
    var messageType: ControlMIDIMessageType
    var number: Int
    var channel: Int?
    var sourceName: String?

    var displayName: String {
        let message = messageType == .controlChange ? "CC \(number)" : "NOTE \(number)"
        let channelName = channel.map { "CH \($0)" } ?? "ANY CH"
        return "\(message) · \(channelName)"
    }
}

enum ControlActionKind: String, Codable, CaseIterable, Equatable {
    case pluginParameter
    case pluginEnabled
    case pluginVisibility
    case channelVolume
    case channelMute
}

struct ControlAction: Codable, Identifiable, Equatable {
    var id = UUID()
    var kind: ControlActionKind
    var channelId: UUID
    var pluginId: UUID?
    var parameterKeyPath: String?
    var parameterAddress: AUParameterAddress?
    var displayName: String
    var outputMinimum: Float = 0
    var outputMaximum: Float = 1
    var isInverted = false
}

struct ControlBinding: Codable, Identifiable, Equatable {
    var id = UUID()
    var name: String
    var input: ControlMIDIInput
    var behavior: ControlBindingBehavior
    var actions: [ControlAction]
    var consumesEvent = true
    var isEnabled = true
}

// MARK: - Session Store

/// Manages the current session and saved sessions for macOS
final class MacSessionStore: ObservableObject {

    // MARK: - Singleton

    #if DEBUG && KEYFRAME_REHEARSAL
    static let shared = MacRehearsal.makeStore()
    #else
    static let shared = MacSessionStore()
    #endif

    // MARK: - Published Properties

    @Published var currentSession: MacSession
    @Published var savedSessions: [MacSession] = []
    // The Mac setlist indexes legacy presets. The remote indexes flattened
    // sections. These positions are unrelated, even for identically named songs.
    @Published var currentPresetIndex: Int? {
        didSet {
            guard currentPresetIndex != nil else { return }
            currentSongId = nil
            currentSectionIndex = nil
            if !suppressBroadcast { onSectionListChanged?() }
        }
    }

    @Published var currentSongId: UUID? {
        didSet {
            if currentSongId != nil, currentPresetIndex != nil { currentPresetIndex = nil }
            // Wait for the matching section index. Broadcasting here would
            // briefly select the previous song’s section in the new song.
        }
    }

    @Published var currentSectionIndex: Int? {
        didSet {
            if !suppressBroadcast { notifySectionChanged() }
        }
    }

    /// Update the remote's bank after edits or when no section is selected.
    var onSectionListChanged: (() -> Void)?

    /// Callback when section changes - used for iOS sync (passes global index)
    var onSectionChanged: ((Int) -> Void)?

    /// Calculate and broadcast global section index
    private func notifySectionChanged() {
        guard let songId = currentSongId else { return }
        guard let sectionIndex = currentSectionIndex else {
            onSectionListChanged?()
            return
        }

        // Calculate global index
        var globalIndex = 0
        for song in currentSession.songs {
            if song.id == songId {
                guard song.sections.indices.contains(sectionIndex) else { return }
                onSectionChanged?(globalIndex + sectionIndex)
                return
            }
            globalIndex += song.sections.count
        }
    }

    /// Callback to sync AudioUnit state before saving - captures instrument/effect presets
    var onSyncAUState: (() -> Void)?

    /// Set to true to suppress broadcasting (e.g., when change came from iOS)
    var suppressBroadcast = false

    // Document state for file-based storage
    @Published var currentFileURL: URL?
    @Published var isDocumentDirty: Bool = false {
        didSet {
            // Remembered so work that never reached a file still prompts after a relaunch
            if oldValue != isDocumentDirty {
                defaults.set(isDocumentDirty, forKey: documentDirtyKey)
            }
        }
    }

    // MARK: - Persistence

    let defaults: UserDefaults
    private let recovery: SessionRecovery
    private let sessionsKey = "mac.savedSessions"
    private let currentSessionKey = "mac.currentSession"
    private let documentDirtyKey = "mac.currentSessionIsDirty"

    /// Stored shows that could not be read at launch. The original bytes are kept.
    private(set) var unreadableData: [UnreadableSessionData] = []

    /// The security-scoped file this session is being edited from
    var scopedFileURL: URL?

    // MARK: - Initialization

    init(defaults: UserDefaults = .standard, recovery: SessionRecovery? = nil) {
        self.defaults = defaults
        self.recovery = recovery ?? SessionRecovery(defaults: defaults)
        currentSession = MacSession()
        loadSessions()
        loadCurrentSession()
    }

    // MARK: - Session Management

    /// Record an edit: updates the crash-recovery copy and marks the document edited.
    func saveCurrentSession() {
        // NOTE: Only saves to UserDefaults (fast).
        // File saves are explicit via File > Save menu (triggers AU state sync).
        persistCurrentSession()

        // Untitled sessions count too - they have nowhere else to live
        if !isDocumentDirty {
            isDocumentDirty = true
        }
    }

    /// Update the crash-recovery copy without treating it as an edit
    func persistCurrentSession() {
        do {
            defaults.set(try JSONEncoder().encode(currentSession), forKey: currentSessionKey)
        } catch {
            print("MacSessionStore: Failed to store session: \(error)")
        }
    }

    func loadCurrentSession() {
        guard let data = defaults.data(forKey: currentSessionKey) else { return }

        do {
            currentSession = try MacSession.read(from: data)
            // Older versions never recorded this, so assume there may be unsaved work
            isDocumentDirty = defaults.object(forKey: documentDirtyKey) as? Bool
                ?? !currentSession.channels.isEmpty
        } catch {
            print("MacSessionStore: Failed to read current session: \(error)")
            unreadableData.append(recovery.setAside(data, label: "Last Session", error: error))
        }
    }

    func saveSessions() {
        do {
            defaults.set(try JSONEncoder().encode(savedSessions), forKey: sessionsKey)
        } catch {
            print("MacSessionStore: Failed to store saved sessions: \(error)")
        }
    }

    func loadSessions() {
        guard let data = defaults.data(forKey: sessionsKey) else { return }

        let (sessions, error) = SessionRecovery.decodeSessions(from: data)
        savedSessions = sessions.map { $0.migrated() }
        if let error {
            print("MacSessionStore: Failed to read some saved sessions: \(error)")
            unreadableData.append(recovery.setAside(data, label: "Saved Sessions", error: error))
        }
    }

    func addToSaved(_ session: MacSession) {
        var sessionToSave = session
        sessionToSave.id = UUID()  // New ID for saved copy
        savedSessions.append(sessionToSave)
        saveSessions()
    }

    func loadSession(_ session: MacSession) {
        currentSession = session.migrated()
        saveCurrentSession()
    }

    func deleteSession(_ session: MacSession) {
        savedSessions.removeAll { $0.id == session.id }
        saveSessions()
    }

    @discardableResult
    func updateSavedSession() -> Bool {
        saveCurrentSession()

        if let index = savedSessions.firstIndex(where: { $0.id == currentSession.id }) {
            savedSessions[index] = currentSession
            saveSessions()
            return true
        }
        return false
    }

    var isCurrentSessionSaved: Bool {
        savedSessions.contains { $0.id == currentSession.id }
    }

    // MARK: - Preset Management

    func setActivePreset(_ preset: MacPreset) {
        currentSession.activePresetId = preset.id
        saveCurrentSession()
    }

    func addPreset(_ preset: MacPreset) {
        currentSession.presets.append(preset)
        saveCurrentSession()
    }

    func updatePreset(_ preset: MacPreset) {
        if let index = currentSession.presets.firstIndex(where: { $0.id == preset.id }) {
            currentSession.presets[index] = preset
            saveCurrentSession()
        }
    }

    func deletePreset(_ preset: MacPreset) {
        currentSession.presets.removeAll { $0.id == preset.id }
        saveCurrentSession()
    }

    func movePreset(from source: Int, to destination: Int) {
        let preset = currentSession.presets.remove(at: source)
        currentSession.presets.insert(preset, at: destination)

        // Update order values
        for (index, var p) in currentSession.presets.enumerated() {
            p.order = index
            currentSession.presets[index] = p
        }
        saveCurrentSession()
    }

    // MARK: - Channel Management

    func addChannel(_ config: MacChannelConfiguration) {
        currentSession.channels.append(config)
        saveCurrentSession()
    }

    func updateChannel(_ config: MacChannelConfiguration) {
        if let index = currentSession.channels.firstIndex(where: { $0.id == config.id }) {
            currentSession.channels[index] = config
            saveCurrentSession()
        }
    }

    func removeChannel(at index: Int) {
        guard index < currentSession.channels.count else { return }
        let channelId = currentSession.channels[index].id
        currentSession.controlBindings?.removeAll { binding in
            binding.actions.contains { $0.channelId == channelId }
        }
        currentSession.midiMappings.removeAll { $0.targetChannelId == channelId }
        currentSession.channels.remove(at: index)
        saveCurrentSession()
    }

    // MARK: - MIDI Mapping Management

    func addMIDIMapping(_ mapping: MIDICCMapping) {
        // Remove any existing mapping for the same CC/channel/source combination
        currentSession.midiMappings.removeAll {
            $0.cc == mapping.cc &&
            $0.channel == mapping.channel &&
            $0.sourceName == mapping.sourceName
        }
        currentSession.midiMappings.append(mapping)
        saveCurrentSession()
    }

    func removeMIDIMapping(_ mapping: MIDICCMapping) {
        currentSession.midiMappings.removeAll { $0.id == mapping.id }
        saveCurrentSession()
    }

    func clearMIDIMappings() {
        currentSession.midiMappings.removeAll()
        saveCurrentSession()
    }

    /// Remove all mappings targeting a specific channel (called when channel is deleted)
    func removeMappingsForChannel(_ channelId: UUID) {
        currentSession.midiMappings.removeAll { $0.targetChannelId == channelId }
        saveCurrentSession()
    }

    var controlBindings: [ControlBinding] {
        currentSession.controlBindings ?? []
    }

    func upsertControlBinding(_ binding: ControlBinding) {
        var bindings = currentSession.controlBindings ?? []
        if let index = bindings.firstIndex(where: { $0.id == binding.id }) {
            bindings[index] = binding
        } else {
            bindings.append(binding)
        }
        currentSession.controlBindings = bindings
        saveCurrentSession()
    }

    func removeControlBinding(id: UUID) {
        currentSession.controlBindings?.removeAll { $0.id == id }
        saveCurrentSession()
    }

    func clearControlBindings() {
        currentSession.controlBindings = []
        saveCurrentSession()
    }

    func removeControlBindings(channelId: UUID, pluginId: UUID? = nil) {
        currentSession.controlBindings?.removeAll { binding in
            binding.actions.contains { action in
                action.channelId == channelId && (pluginId == nil || action.pluginId == pluginId)
            }
        }
        saveCurrentSession()
    }

    // MARK: - Preset Trigger Mapping Management

    func addPresetTriggerMapping(_ mapping: PresetTriggerMapping) {
        // Remove any existing mapping for the same trigger
        currentSession.presetTriggerMappings.removeAll {
            $0.triggerType == mapping.triggerType &&
            $0.data1 == mapping.data1 &&
            $0.channel == mapping.channel &&
            $0.sourceName == mapping.sourceName
        }
        currentSession.presetTriggerMappings.append(mapping)
        saveCurrentSession()
    }

    func removePresetTriggerMapping(_ mapping: PresetTriggerMapping) {
        currentSession.presetTriggerMappings.removeAll { $0.id == mapping.id }
        saveCurrentSession()
    }

    func addSongTriggerMapping(_ mapping: SongTriggerMapping) {
        // Remove any existing mapping for the same trigger
        currentSession.songTriggerMappings.removeAll {
            $0.triggerType == mapping.triggerType &&
            $0.data1 == mapping.data1 &&
            $0.channel == mapping.channel &&
            $0.sourceName == mapping.sourceName
        }
        currentSession.songTriggerMappings.append(mapping)
        saveCurrentSession()
    }

    func removeSongTriggerMapping(_ mapping: SongTriggerMapping) {
        currentSession.songTriggerMappings.removeAll { $0.id == mapping.id }
        saveCurrentSession()
    }

    func clearPresetTriggerMappings() {
        currentSession.presetTriggerMappings.removeAll()
        saveCurrentSession()
    }

    /// Find matching trigger for incoming MIDI
    func findPresetTrigger(type: PresetTriggerType, channel: Int, data1: Int, data2: Int, sourceName: String?) -> PresetTriggerMapping? {
        currentSession.presetTriggerMappings.first { mapping in
            mapping.matches(type: type, channel: channel, data1: data1, data2: data2, sourceName: sourceName)
        }
    }

    // MARK: - Setlist Management

    func addSetlist(_ setlist: Setlist) {
        currentSession.setlists.append(setlist)
        saveCurrentSession()
    }

    func updateSetlist(_ setlist: Setlist) {
        if let index = currentSession.setlists.firstIndex(where: { $0.id == setlist.id }) {
            currentSession.setlists[index] = setlist
            saveCurrentSession()
        }
    }

    func deleteSetlist(_ setlist: Setlist) {
        currentSession.setlists.removeAll { $0.id == setlist.id }
        if currentSession.activeSetlistId == setlist.id {
            currentSession.activeSetlistId = nil
        }
        saveCurrentSession()
    }

    func setActiveSetlist(_ setlist: Setlist?) {
        currentSession.activeSetlistId = setlist?.id
        saveCurrentSession()
    }

    private func recalledPreset(for entry: SetlistEntry) -> MacPreset? {
        guard let index = currentSession.presets.firstIndex(where: { $0.id == entry.presetId }) else { return nil }
        currentPresetIndex = index
        return currentSession.presets[index]
    }

    /// Navigate to next song in active setlist, returns the preset to activate
    func nextSetlistEntry() -> MacPreset? {
        guard let setlistId = currentSession.activeSetlistId,
              var setlist = currentSession.setlists.first(where: { $0.id == setlistId }),
              let entry = setlist.next() else { return nil }

        // Update the setlist in the session
        if let index = currentSession.setlists.firstIndex(where: { $0.id == setlistId }) {
            currentSession.setlists[index] = setlist
            saveCurrentSession()
        }

        return recalledPreset(for: entry)
    }

    /// Navigate to previous song in active setlist, returns the preset to activate
    func previousSetlistEntry() -> MacPreset? {
        guard let setlistId = currentSession.activeSetlistId,
              var setlist = currentSession.setlists.first(where: { $0.id == setlistId }),
              let entry = setlist.previous() else { return nil }

        // Update the setlist in the session
        if let index = currentSession.setlists.firstIndex(where: { $0.id == setlistId }) {
            currentSession.setlists[index] = setlist
            saveCurrentSession()
        }

        return recalledPreset(for: entry)
    }

    /// Jump to specific position in setlist
    func goToSetlistEntry(at index: Int) -> MacPreset? {
        guard let setlistId = currentSession.activeSetlistId,
              var setlist = currentSession.setlists.first(where: { $0.id == setlistId }),
              let entry = setlist.goTo(index: index) else { return nil }

        // Update the setlist in the session
        if let idx = currentSession.setlists.firstIndex(where: { $0.id == setlistId }) {
            currentSession.setlists[idx] = setlist
            saveCurrentSession()
        }

        return recalledPreset(for: entry)
    }
}

// MARK: - Session Model

struct MacSession: Codable, Identifiable {
    /// 1 (or missing): channel references used ids that changed every launch.
    /// 2: channel references use the channel configuration's id.
    static let currentFormatVersion = 2

    var formatVersion = MacSession.currentFormatVersion
    var id = UUID()
    var name: String = "Untitled Session"
    var channels: [MacChannelConfiguration] = []
    var presets: [MacPreset] = []  // Legacy presets (for backwards compatibility)
    var songs: [MacSong] = []       // New Song→Section model
    var activePresetId: UUID?
    var masterVolume: Float = 1.0
    var midiMappings: [MIDICCMapping] = []
    var presetTriggerMappings: [PresetTriggerMapping] = []
    var songTriggerMappings: [SongTriggerMapping] = []  // MIDI triggers for songs/sections
    /// Optional keeps documents created before unified control bindings decodable.
    var controlBindings: [ControlBinding]?

    // Setlist support
    var setlists: [Setlist] = []
    var activeSetlistId: UUID?

    // Global settings
    var spilloverEnabled: Bool = true  // Smooth preset transitions

    var activePreset: MacPreset? {
        presets.first { $0.id == activePresetId }
    }

    var activeSetlist: Setlist? {
        setlists.first { $0.id == activeSetlistId }
    }

    /// Display name for window title
    var displayName: String {
        name.isEmpty ? "Untitled Session" : name
    }
}

// MARK: - Setlist Model

struct Setlist: Codable, Identifiable, Equatable {
    var id = UUID()
    var name: String
    var entries: [SetlistEntry] = []
    var currentIndex: Int = 0

    init(name: String = "New Setlist") {
        self.name = name
    }

    var currentEntry: SetlistEntry? {
        guard currentIndex >= 0 && currentIndex < entries.count else { return nil }
        return entries[currentIndex]
    }

    var currentPresetId: UUID? {
        currentEntry?.presetId
    }

    var hasNext: Bool {
        currentIndex < entries.count - 1
    }

    var hasPrevious: Bool {
        currentIndex > 0
    }

    mutating func next() -> SetlistEntry? {
        guard hasNext else { return nil }
        currentIndex += 1
        return currentEntry
    }

    mutating func previous() -> SetlistEntry? {
        guard hasPrevious else { return nil }
        currentIndex -= 1
        return currentEntry
    }

    mutating func goTo(index: Int) -> SetlistEntry? {
        guard index >= 0 && index < entries.count else { return nil }
        currentIndex = index
        return currentEntry
    }
}

struct SetlistEntry: Codable, Identifiable, Equatable {
    var id = UUID()
    var presetId: UUID
    var notes: String = ""          // Performance notes for this song
    var pauseAfter: Bool = false    // Optional pause between songs

    init(presetId: UUID, notes: String = "") {
        self.presetId = presetId
        self.notes = notes
    }
}

// MARK: - Channel Configuration

enum MacChannelKind: String, Codable, CaseIterable, Equatable {
    case instrument
    case audioInput

    var displayName: String {
        switch self {
        case .instrument: return "Instrument"
        case .audioInput: return "Audio"
        }
    }
}

struct MacChannelConfiguration: Identifiable, Equatable {
    var id = UUID()
    var kind: MacChannelKind
    var name: String
    var instrument: MacPluginConfiguration?
    var effects: [MacPluginConfiguration]
    var volume: Float
    var pan: Float
    var isMuted: Bool
    var midiChannel: Int
    var midiSourceName: String?
    var scaleFilterEnabled: Bool
    var isChordPadTarget: Bool

    /// The input device captured when the audio channel was configured.
    /// macOS follows the system input; these values are retained for display
    /// and future explicit device routing.
    var audioInputDeviceUID: String?
    var audioInputDisplayName: String?

    // Optional CC control mapping
    var controlSourceName: String?
    var controlChannel: Int?
    var controlCC: Int?

    // Keyboard zones (empty = full range, current behavior)
    var keyboardZones: [KeyboardZone] = []

    init(
        id: UUID = UUID(),
        kind: MacChannelKind = .instrument,
        name: String = "New Channel",
        instrument: MacPluginConfiguration? = nil,
        effects: [MacPluginConfiguration] = [],
        volume: Float = 1.0,
        pan: Float = 0.0,
        isMuted: Bool = false,
        midiChannel: Int = 0,
        midiSourceName: String? = nil,
        scaleFilterEnabled: Bool = false,
        isChordPadTarget: Bool = false,
        audioInputDeviceUID: String? = nil,
        audioInputDisplayName: String? = nil,
        keyboardZones: [KeyboardZone] = []
    ) {
        self.id = id
        self.kind = kind
        self.name = name
        self.instrument = instrument
        self.effects = effects
        self.volume = volume
        self.pan = pan
        self.isMuted = isMuted
        self.midiChannel = midiChannel
        self.midiSourceName = midiSourceName
        self.scaleFilterEnabled = scaleFilterEnabled
        self.isChordPadTarget = isChordPadTarget
        self.audioInputDeviceUID = audioInputDeviceUID
        self.audioInputDisplayName = audioInputDisplayName
        self.keyboardZones = keyboardZones
    }

    /// Declare an effect that finished loading, at the position its slot has in the chain.
    /// Effects can finish loading in a different order than they were added.
    mutating func insertEffect(_ effect: MacPluginConfiguration, inOrderOf slots: [MacEffectSlot]) {
        let laterIds = Set(slots.drop { $0.id != effect.id }.dropFirst().map(\.id))
        let position = effects.firstIndex { laterIds.contains($0.id) } ?? effects.endIndex
        effects.insert(effect, at: position)
    }
}

// Keep sessions created before audio channels were introduced readable.
extension MacChannelConfiguration: Codable {
    private enum CodingKeys: String, CodingKey {
        case id, kind, name, instrument, effects, volume, pan, isMuted
        case midiChannel, midiSourceName, scaleFilterEnabled, isChordPadTarget
        case audioInputDeviceUID, audioInputDisplayName
        case controlSourceName, controlChannel, controlCC, keyboardZones
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decodeIfPresent(UUID.self, forKey: .id) ?? UUID()
        kind = try container.decodeIfPresent(MacChannelKind.self, forKey: .kind) ?? .instrument
        name = try container.decodeIfPresent(String.self, forKey: .name) ?? "New Channel"
        instrument = try container.decodeIfPresent(MacPluginConfiguration.self, forKey: .instrument)
        effects = try container.decodeIfPresent([MacPluginConfiguration].self, forKey: .effects) ?? []
        volume = try container.decodeIfPresent(Float.self, forKey: .volume) ?? 1
        pan = try container.decodeIfPresent(Float.self, forKey: .pan) ?? 0
        isMuted = try container.decodeIfPresent(Bool.self, forKey: .isMuted) ?? false
        midiChannel = try container.decodeIfPresent(Int.self, forKey: .midiChannel) ?? 0
        midiSourceName = try container.decodeIfPresent(String.self, forKey: .midiSourceName)
        scaleFilterEnabled = try container.decodeIfPresent(Bool.self, forKey: .scaleFilterEnabled) ?? false
        isChordPadTarget = try container.decodeIfPresent(Bool.self, forKey: .isChordPadTarget) ?? false
        audioInputDeviceUID = try container.decodeIfPresent(String.self, forKey: .audioInputDeviceUID)
        audioInputDisplayName = try container.decodeIfPresent(String.self, forKey: .audioInputDisplayName)
        controlSourceName = try container.decodeIfPresent(String.self, forKey: .controlSourceName)
        controlChannel = try container.decodeIfPresent(Int.self, forKey: .controlChannel)
        controlCC = try container.decodeIfPresent(Int.self, forKey: .controlCC)
        keyboardZones = try container.decodeIfPresent([KeyboardZone].self, forKey: .keyboardZones) ?? []
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(id, forKey: .id)
        try container.encode(kind, forKey: .kind)
        try container.encode(name, forKey: .name)
        try container.encodeIfPresent(instrument, forKey: .instrument)
        try container.encode(effects, forKey: .effects)
        try container.encode(volume, forKey: .volume)
        try container.encode(pan, forKey: .pan)
        try container.encode(isMuted, forKey: .isMuted)
        try container.encode(midiChannel, forKey: .midiChannel)
        try container.encodeIfPresent(midiSourceName, forKey: .midiSourceName)
        try container.encode(scaleFilterEnabled, forKey: .scaleFilterEnabled)
        try container.encode(isChordPadTarget, forKey: .isChordPadTarget)
        try container.encodeIfPresent(audioInputDeviceUID, forKey: .audioInputDeviceUID)
        try container.encodeIfPresent(audioInputDisplayName, forKey: .audioInputDisplayName)
        try container.encodeIfPresent(controlSourceName, forKey: .controlSourceName)
        try container.encodeIfPresent(controlChannel, forKey: .controlChannel)
        try container.encodeIfPresent(controlCC, forKey: .controlCC)
        try container.encode(keyboardZones, forKey: .keyboardZones)
    }
}

// MARK: - Keyboard Zone (for splits/layers)

struct KeyboardZone: Codable, Identifiable, Equatable {
    var id = UUID()
    var name: String = "Zone"
    var lowNote: Int = 0            // MIDI note 0-127
    var highNote: Int = 127         // MIDI note 0-127
    var transpose: Int = 0          // Semitones (-48 to +48)
    var velocityCurve: VelocityCurve = .linear
    var velocityFixed: Int = 100    // Fixed velocity value (when curve = .fixed)
    var isEnabled: Bool = true

    init(
        name: String = "Zone",
        lowNote: Int = 0,
        highNote: Int = 127,
        transpose: Int = 0,
        velocityCurve: VelocityCurve = .linear,
        isEnabled: Bool = true
    ) {
        self.name = name
        self.lowNote = lowNote
        self.highNote = highNote
        self.transpose = transpose
        self.velocityCurve = velocityCurve
        self.isEnabled = isEnabled
    }

    /// Check if a note falls within this zone
    func contains(note: Int) -> Bool {
        isEnabled && note >= lowNote && note <= highNote
    }

    /// Apply zone transformations to a note
    func transform(note: Int, velocity: Int) -> (note: Int, velocity: Int)? {
        guard contains(note: note) else { return nil }

        let transposedNote = note + transpose
        guard transposedNote >= 0 && transposedNote <= 127 else { return nil }

        let adjustedVelocity: Int
        switch velocityCurve {
        case .linear:
            adjustedVelocity = velocity
        case .soft:
            // Compress velocity - quieter overall
            adjustedVelocity = Int(sqrt(Double(velocity) / 127.0) * 127.0)
        case .hard:
            // Expand velocity - louder overall
            adjustedVelocity = Int(pow(Double(velocity) / 127.0, 2) * 127.0)
        case .fixed:
            adjustedVelocity = velocityFixed
        }

        return (transposedNote, min(127, max(1, adjustedVelocity)))
    }

    /// Note name for display
    static func noteName(for midiNote: Int) -> String {
        let noteNames = ["C", "C#", "D", "D#", "E", "F", "F#", "G", "G#", "A", "A#", "B"]
        let octave = (midiNote / 12) - 1
        let noteName = noteNames[midiNote % 12]
        return "\(noteName)\(octave)"
    }
}

enum VelocityCurve: String, Codable, CaseIterable {
    case linear = "Linear"
    case soft = "Soft"
    case hard = "Hard"
    case fixed = "Fixed"
}

// MARK: - Plugin Configuration

struct MacPluginConfiguration: Codable, Identifiable, Equatable {
    var id = UUID()
    var name: String
    var manufacturerName: String
    var audioComponentDescription: AudioComponentDescription
    var presetData: Data?
    var isBypassed: Bool = false
}

// MARK: - Preset Model

struct MacPreset: Codable, Identifiable, Equatable {
    var id = UUID()
    var name: String
    var songName: String?
    var rootNote: NoteName?
    var scale: ScaleType?
    var filterMode: FilterMode
    var bpm: Double?
    var channelStates: [MacChannelState]
    var order: Int

    // MIDI trigger
    var triggerSourceName: String?
    var triggerChannel: Int?
    var triggerNote: Int?

    // External MIDI messages to send when preset is selected
    var externalMIDIMessages: [ExternalMIDIMessage] = []

    // Backing track for this preset
    var backingTrack: BackingTrack?

    init(
        id: UUID = UUID(),
        name: String = "New Preset",
        songName: String? = nil,
        rootNote: NoteName? = nil,
        scale: ScaleType? = nil,
        filterMode: FilterMode = .snap,
        bpm: Double? = nil,
        channelStates: [MacChannelState] = [],
        order: Int = 0,
        externalMIDIMessages: [ExternalMIDIMessage] = [],
        backingTrack: BackingTrack? = nil
    ) {
        self.id = id
        self.name = name
        self.songName = songName
        self.rootNote = rootNote
        self.scale = scale
        self.filterMode = filterMode
        self.bpm = bpm
        self.channelStates = channelStates
        self.order = order
        self.externalMIDIMessages = externalMIDIMessages
        self.backingTrack = backingTrack
    }
}

// MARK: - Song Model (contains sections/presets)

struct MacSong: Codable, Identifiable, Equatable {
    var id = UUID()
    var name: String
    var bpm: Double?
    var rootNote: NoteName?
    var scale: ScaleType?
    var externalMIDIMessages: [ExternalMIDIMessage] = []
    var sections: [SongSection] = []
    var order: Int

    init(
        id: UUID = UUID(),
        name: String = "New Song",
        bpm: Double? = nil,
        rootNote: NoteName? = nil,
        scale: ScaleType? = nil,
        externalMIDIMessages: [ExternalMIDIMessage] = [],
        sections: [SongSection] = [],
        order: Int = 0
    ) {
        self.id = id
        self.name = name
        self.bpm = bpm
        self.rootNote = rootNote
        self.scale = scale
        self.externalMIDIMessages = externalMIDIMessages
        self.sections = sections
        self.order = order
    }
}

// MARK: - Song Section (preset within a song)

struct SongSection: Codable, Identifiable, Equatable {
    var id = UUID()
    var name: String
    var channelStates: [MacChannelState] = []
    var externalMIDIMessages: [ExternalMIDIMessage] = []
    var order: Int

    init(
        id: UUID = UUID(),
        name: String = "New Section",
        channelStates: [MacChannelState] = [],
        externalMIDIMessages: [ExternalMIDIMessage] = [],
        order: Int = 0
    ) {
        self.id = id
        self.name = name
        self.channelStates = channelStates
        self.externalMIDIMessages = externalMIDIMessages
        self.order = order
    }
}

// MARK: - Backing Track

struct BackingTrack: Codable, Identifiable, Equatable {
    var id = UUID()
    var name: String
    var fileBookmark: Data?         // Security-scoped bookmark for file access
    var filePath: String?           // Original file path (for display)
    var startPosition: Double = 0   // Start position in seconds
    var volume: Float = 1.0
    var isStereoSplit: Bool = false // True = left channel is click, right is music
    var clickVolume: Float = 1.0    // Volume for click track (left channel when split)
    var musicVolume: Float = 1.0    // Volume for music track (right channel when split)
    var autoStart: Bool = true      // Auto-start when preset is selected
    var loopEnabled: Bool = false

    init(
        name: String,
        fileBookmark: Data? = nil,
        filePath: String? = nil,
        autoStart: Bool = true
    ) {
        self.name = name
        self.fileBookmark = fileBookmark
        self.filePath = filePath
        self.autoStart = autoStart
    }

    /// Resolve the security-scoped bookmark to get the file URL
    func resolveBookmark() -> URL? {
        guard let bookmark = fileBookmark else { return nil }

        var isStale = false
        do {
            let url = try URL(resolvingBookmarkData: bookmark, options: .withSecurityScope, relativeTo: nil, bookmarkDataIsStale: &isStale)
            if isStale {
                print("BackingTrack: Bookmark is stale for '\(name)'")
            }
            return url
        } catch {
            print("BackingTrack: Failed to resolve bookmark: \(error)")
            return nil
        }
    }
}

// MARK: - Channel State (for presets)

struct MacChannelState: Codable, Identifiable, Equatable {
    var id = UUID()
    var channelId: UUID
    var channelIndex: Int?  // Index for matching when UUIDs change across rebuilds (optional for backwards compat)
    var volume: Float
    var pan: Float
    var isMuted: Bool
    var isSoloed: Bool

    init(
        channelId: UUID,
        channelIndex: Int? = nil,
        volume: Float = 1.0,
        pan: Float = 0.0,
        isMuted: Bool = false,
        isSoloed: Bool = false
    ) {
        self.channelId = channelId
        self.channelIndex = channelIndex
        self.volume = volume
        self.pan = pan
        self.isMuted = isMuted
        self.isSoloed = isSoloed
    }
}

// MARK: - MIDI CC Mapping

/// Target types for MIDI CC mappings
enum MIDIMappingTarget: String, Codable, Equatable {
    case channelVolume      // Control a channel's volume fader
    case channelPan         // Control a channel's pan knob
    case channelMute        // Toggle a channel's mute
    case masterVolume       // Control master volume
    case pluginParameter    // Control a specific plugin parameter
}

/// A mapping from a MIDI CC to a controllable parameter
struct MIDICCMapping: Codable, Identifiable, Equatable, Hashable {
    var id = UUID()
    var cc: Int                         // CC number (0-127)
    var channel: Int?                   // MIDI channel (1-16, nil = any)
    var sourceName: String?             // MIDI source name (nil = any)
    var target: MIDIMappingTarget       // What to control
    var targetChannelId: UUID?          // For channel-specific targets
    var targetPluginId: UUID?           // For plugin parameter targets
    var targetParameterIndex: Int?      // Plugin parameter index
    var displayName: String             // User-friendly description

    init(
        cc: Int,
        channel: Int? = nil,
        sourceName: String? = nil,
        target: MIDIMappingTarget,
        targetChannelId: UUID? = nil,
        targetPluginId: UUID? = nil,
        targetParameterIndex: Int? = nil,
        displayName: String = ""
    ) {
        self.cc = cc
        self.channel = channel
        self.sourceName = sourceName
        self.target = target
        self.targetChannelId = targetChannelId
        self.targetPluginId = targetPluginId
        self.targetParameterIndex = targetParameterIndex
        self.displayName = displayName
    }

    /// Human-readable description of the mapping
    var description: String {
        let source = "CC \(cc)" + (channel != nil ? " Ch\(channel!)" : "")
        return "\(source) → \(displayName)"
    }
}

/// Represents the target being learned during MIDI Learn
struct MIDILearnTarget: Equatable {
    // These three transient targets identify a single listening request. Two
    // consecutive attempts for the same control must reject each other's replies.
    let requestID = UUID()
    var target: MIDIMappingTarget
    var channelId: UUID?
    var pluginId: UUID?
    var parameterIndex: Int?
    var displayName: String

    static func channelVolume(channelId: UUID, name: String) -> MIDILearnTarget {
        MIDILearnTarget(target: .channelVolume, channelId: channelId, displayName: "\(name) Volume")
    }

    static func channelPan(channelId: UUID, name: String) -> MIDILearnTarget {
        MIDILearnTarget(target: .channelPan, channelId: channelId, displayName: "\(name) Pan")
    }

    static func channelMute(channelId: UUID, name: String) -> MIDILearnTarget {
        MIDILearnTarget(target: .channelMute, channelId: channelId, displayName: "\(name) Mute")
    }

    static var masterVolume: MIDILearnTarget {
        MIDILearnTarget(target: .masterVolume, displayName: "Master Volume")
    }

    static func pluginParameter(pluginId: UUID, parameterIndex: Int, parameterName: String) -> MIDILearnTarget {
        MIDILearnTarget(target: .pluginParameter, pluginId: pluginId, parameterIndex: parameterIndex, displayName: parameterName)
    }
}

// MARK: - Preset Trigger Mapping

/// Type of MIDI message that triggers a preset
enum PresetTriggerType: String, Codable, CaseIterable {
    case programChange = "Program Change"
    case controlChange = "Control Change"
    case noteOn = "Note On"

    var icon: String {
        switch self {
        case .programChange: return "pc.badge"
        case .controlChange: return "dial.min"
        case .noteOn: return "pianokeys"
        }
    }
}

/// Maps a MIDI message to a preset index
/// Supports Program Change, Control Change (value-based), or Note On triggers
struct PresetTriggerMapping: Codable, Identifiable, Equatable, Hashable {
    var id = UUID()
    var triggerType: PresetTriggerType
    var channel: Int?               // MIDI channel (1-16, nil = any)
    var sourceName: String?         // MIDI source filter (nil = any)
    var data1: Int                  // PC number, CC number, or Note number (0-127)
    var data2Min: Int?              // For CC/Note: min value (nil = 64 for toggle)
    var data2Max: Int?              // For CC/Note: max value (nil = 127)
    var presetIndex: Int            // Target preset index in session
    var displayName: String         // User-friendly description

    init(
        triggerType: PresetTriggerType,
        channel: Int? = nil,
        sourceName: String? = nil,
        data1: Int,
        data2Min: Int? = nil,
        data2Max: Int? = nil,
        presetIndex: Int,
        displayName: String = ""
    ) {
        self.triggerType = triggerType
        self.channel = channel
        self.sourceName = sourceName
        self.data1 = data1
        self.data2Min = data2Min
        self.data2Max = data2Max
        self.presetIndex = presetIndex
        self.displayName = displayName
    }

    /// Check if incoming MIDI matches this trigger
    func matches(type: PresetTriggerType, channel: Int, data1: Int, data2: Int, sourceName: String?) -> Bool {
        guard self.triggerType == type else { return false }
        guard self.data1 == data1 else { return false }

        // Channel filter (nil = any)
        if let requiredChannel = self.channel, requiredChannel != channel { return false }

        // Source filter (nil = any)
        if let requiredSource = self.sourceName, requiredSource != sourceName { return false }

        // For CC/Note, check value range
        if type == .controlChange || type == .noteOn {
            let minVal = data2Min ?? 64  // Default: trigger on values >= 64
            let maxVal = data2Max ?? 127
            guard data2 >= minVal && data2 <= maxVal else { return false }
        }

        return true
    }

    /// Human-readable trigger description
    var triggerDescription: String {
        var parts: [String] = []

        switch triggerType {
        case .programChange:
            parts.append("PC \(data1)")
        case .controlChange:
            parts.append("CC \(data1)")
        case .noteOn:
            parts.append("Note \(KeyboardZone.noteName(for: data1))")
        }

        if let ch = channel {
            parts.append("Ch \(ch)")
        }

        return parts.joined(separator: " ")
    }
}

/// Represents what we're learning during preset trigger MIDI Learn
struct PresetTriggerLearnTarget: Equatable {
    let requestID = UUID()
    var presetIndex: Int
    var presetName: String
}

// MARK: - Song Trigger Mapping

/// Maps a MIDI message to a song or section
/// Supports Program Change, Control Change (value-based), or Note On triggers
struct SongTriggerMapping: Codable, Identifiable, Equatable, Hashable {
    var id = UUID()
    var triggerType: PresetTriggerType
    var channel: Int?               // MIDI channel (1-16, nil = any)
    var sourceName: String?         // MIDI source filter (nil = any)
    var data1: Int                  // PC number, CC number, or Note number (0-127)
    var data2Min: Int?              // For CC/Note: min value (nil = 64 for toggle)
    var data2Max: Int?              // For CC/Note: max value (nil = 127)
    var targetSongId: UUID          // Target song ID
    var targetSectionIndex: Int?    // Target section index (nil = first section / song start)
    var displayName: String         // User-friendly description

    init(
        triggerType: PresetTriggerType,
        channel: Int? = nil,
        sourceName: String? = nil,
        data1: Int,
        data2Min: Int? = nil,
        data2Max: Int? = nil,
        targetSongId: UUID,
        targetSectionIndex: Int? = nil,
        displayName: String = ""
    ) {
        self.triggerType = triggerType
        self.channel = channel
        self.sourceName = sourceName
        self.data1 = data1
        self.data2Min = data2Min
        self.data2Max = data2Max
        self.targetSongId = targetSongId
        self.targetSectionIndex = targetSectionIndex
        self.displayName = displayName
    }

    /// Check if incoming MIDI matches this trigger
    func matches(type: PresetTriggerType, channel: Int, data1: Int, data2: Int, sourceName: String?) -> Bool {
        guard self.triggerType == type else { return false }
        guard self.data1 == data1 else { return false }

        // Channel filter (nil = any)
        if let requiredChannel = self.channel, requiredChannel != channel { return false }

        // Source filter (nil = any)
        if let requiredSource = self.sourceName, requiredSource != sourceName { return false }

        // For CC/Note, check value range
        if type == .controlChange || type == .noteOn {
            let minVal = data2Min ?? 64  // Default: trigger on values >= 64
            let maxVal = data2Max ?? 127
            guard data2 >= minVal && data2 <= maxVal else { return false }
        }

        return true
    }

    /// Human-readable trigger description
    var triggerDescription: String {
        var parts: [String] = []

        switch triggerType {
        case .programChange:
            parts.append("PC \(data1)")
        case .controlChange:
            parts.append("CC \(data1)")
        case .noteOn:
            parts.append("Note \(KeyboardZone.noteName(for: data1))")
        }

        if let ch = channel {
            parts.append("Ch \(ch)")
        }

        return parts.joined(separator: " ")
    }
}

/// Represents what we're learning during song trigger MIDI Learn
struct SongTriggerLearnTarget: Equatable {
    let requestID = UUID()
    var songId: UUID
    var songName: String
    var sectionIndex: Int?
    var sectionName: String?
}

// MARK: - AudioComponentDescription Codable

extension AudioComponentDescription: @retroactive Codable {
    enum CodingKeys: String, CodingKey {
        case componentType, componentSubType, componentManufacturer, componentFlags, componentFlagsMask
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            componentType: try container.decode(UInt32.self, forKey: .componentType),
            componentSubType: try container.decode(UInt32.self, forKey: .componentSubType),
            componentManufacturer: try container.decode(UInt32.self, forKey: .componentManufacturer),
            componentFlags: try container.decodeIfPresent(UInt32.self, forKey: .componentFlags) ?? 0,
            componentFlagsMask: try container.decodeIfPresent(UInt32.self, forKey: .componentFlagsMask) ?? 0
        )
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(componentType, forKey: .componentType)
        try container.encode(componentSubType, forKey: .componentSubType)
        try container.encode(componentManufacturer, forKey: .componentManufacturer)
        try container.encode(componentFlags, forKey: .componentFlags)
        try container.encode(componentFlagsMask, forKey: .componentFlagsMask)
    }
}

extension AudioComponentDescription: @retroactive Equatable {
    public static func == (lhs: AudioComponentDescription, rhs: AudioComponentDescription) -> Bool {
        lhs.componentType == rhs.componentType &&
        lhs.componentSubType == rhs.componentSubType &&
        lhs.componentManufacturer == rhs.componentManufacturer
    }
}

// MARK: - Migration

/// Saving a session this version only partly understands would discard the rest of it
struct MacNewerVersionError: LocalizedError {
    var errorDescription: String? {
        "This session was made with a newer version of Keyframe. Update Keyframe to open it."
    }
}

extension MacSession {
    private struct Version: Decodable {
        var formatVersion: Int?
    }

    /// Throws when the data comes from a newer version. Checked before decoding, because a
    /// newer format may not decode at all, and that should not be reported as damage.
    static func requireSupportedVersion(_ data: Data) throws {
        if let version = (try? JSONDecoder().decode(Version.self, from: data))?.formatVersion,
           version > currentFormatVersion {
            throw MacNewerVersionError()
        }
    }

    /// Decode a stored session and bring it up to date
    static func read(from data: Data) throws -> MacSession {
        try requireSupportedVersion(data)
        return try JSONDecoder().decode(MacSession.self, from: data).migrated()
    }

    /// Bring sessions saved by older versions up to date.
    ///
    /// Older versions gave every channel a new id at each launch, so stored channel
    /// references point at ids that no longer exist. References are repaired only from
    /// the channel index recorded alongside them; anything else is left untouched.
    func migrated() -> MacSession {
        guard formatVersion < Self.currentFormatVersion else { return self }

        var session = self
        let channelIds = channels.map(\.id)
        let knownIds = Set(channelIds)

        // What each old id referred to, wherever a channel state recorded it.
        // An id seen at two positions is ambiguous and is not used for mappings.
        let allStates = presets.flatMap(\.channelStates) + songs.flatMap { $0.sections.flatMap(\.channelStates) }
        var positions: [UUID: Set<Int>] = [:]
        for state in allStates where !knownIds.contains(state.channelId) {
            if let index = state.channelIndex, channelIds.indices.contains(index) {
                positions[state.channelId, default: []].insert(index)
            }
        }

        func migrate(_ states: [MacChannelState]) -> [MacChannelState] {
            var taken = Set(states.map(\.channelId)).intersection(knownIds)
            return states.map { original in
                var state = original
                // Solo did nothing when these were captured, so a stored flag was never
                // heard. It counts again once the section is re-captured.
                state.isSoloed = false

                if !knownIds.contains(state.channelId),
                   let index = state.channelIndex,
                   channelIds.indices.contains(index),
                   taken.insert(channelIds[index]).inserted {
                    state.channelId = channelIds[index]
                }
                return state
            }
        }

        for index in session.presets.indices {
            session.presets[index].channelStates = migrate(session.presets[index].channelStates)
        }
        for songIndex in session.songs.indices {
            for index in session.songs[songIndex].sections.indices {
                session.songs[songIndex].sections[index].channelStates =
                    migrate(session.songs[songIndex].sections[index].channelStates)
            }
        }
        for index in session.midiMappings.indices {
            guard let target = session.midiMappings[index].targetChannelId,
                  !knownIds.contains(target),
                  let candidates = positions[target], candidates.count == 1,
                  let position = candidates.first else { continue }
            session.midiMappings[index].targetChannelId = channelIds[position]
        }

        session.formatVersion = Self.currentFormatVersion
        return session
    }
}

// MARK: - Live State Capture

extension MacSession {
    /// Copy mixer settings from the running strips, matched by channel id
    mutating func captureMixerState(from strips: [MacChannelStrip]) {
        for strip in strips {
            guard let index = channels.firstIndex(where: { $0.id == strip.id }) else { continue }
            channels[index].volume = strip.volume
            channels[index].pan = strip.pan
            channels[index].isMuted = strip.isMuted
            for slot in strip.effectSlots {
                guard let effectIndex = channels[index].effects.firstIndex(where: { $0.id == slot.id }) else { continue }
                channels[index].effects[effectIndex].isBypassed = slot.isBypassed
            }
        }
    }

    /// Copy everything the running strips know, including plugin state.
    ///
    /// A plugin with no live instance (missing on this Mac, failed, still loading) is left
    /// exactly as configured. Only an explicit removal deletes a declared plugin.
    mutating func captureLiveState(from strips: [MacChannelStrip]) {
        captureMixerState(from: strips)

        for strip in strips {
            guard let index = channels.firstIndex(where: { $0.id == strip.id }) else { continue }
            channels[index].midiChannel = strip.midiChannel
            channels[index].midiSourceName = strip.midiSourceName
            channels[index].scaleFilterEnabled = strip.scaleFilterEnabled
            channels[index].isChordPadTarget = strip.isChordPadTarget

            if let info = strip.instrumentInfo, let instrument = strip.instrument {
                let description = instrument.audioComponentDescription
                if channels[index].instrument == nil {
                    channels[index].instrument = MacPluginConfiguration(
                        name: info.name,
                        manufacturerName: info.manufacturerName,
                        audioComponentDescription: description
                    )
                }
                if channels[index].instrument?.audioComponentDescription == description,
                   let state = strip.saveInstrumentState() {
                    channels[index].instrument?.presetData = state
                }
            }

            for effectIndex in channels[index].effects.indices {
                if let state = strip.saveEffectState(id: channels[index].effects[effectIndex].id) {
                    channels[index].effects[effectIndex].presetData = state
                }
            }
        }
    }
}

// MARK: - Tolerant Decoding

// Synthesized Codable ignores property defaults, so a field added in a later version would
// make every older file unreadable. These decoders default missing fields instead. A field
// that is present but invalid still fails, so damaged data is reported and never replaced.

private extension KeyedDecodingContainer {
    func value<T: Decodable>(_ key: Key, default fallback: @autoclosure () -> T) throws -> T {
        try decodeIfPresent(T.self, forKey: key) ?? fallback()
    }

    func optional<T: Decodable>(_ key: Key) throws -> T? {
        try decodeIfPresent(T.self, forKey: key)
    }
}

extension MacSession {
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        // Every version has written channels. Requiring it keeps an unrelated JSON file
        // from opening as an empty show.
        channels = try c.decode([MacChannelConfiguration].self, forKey: .channels)
        formatVersion = try c.value(.formatVersion, default: 1)
        id = try c.value(.id, default: UUID())
        name = try c.value(.name, default: "Untitled Session")
        presets = try c.value(.presets, default: [])
        songs = try c.value(.songs, default: [])
        activePresetId = try c.optional(.activePresetId)
        masterVolume = try c.value(.masterVolume, default: 1)
        midiMappings = try c.value(.midiMappings, default: [])
        presetTriggerMappings = try c.value(.presetTriggerMappings, default: [])
        songTriggerMappings = try c.value(.songTriggerMappings, default: [])
        controlBindings = try c.optional(.controlBindings)
        setlists = try c.value(.setlists, default: [])
        activeSetlistId = try c.optional(.activeSetlistId)
        spilloverEnabled = try c.value(.spilloverEnabled, default: true)
    }
}

extension Setlist {
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.value(.id, default: UUID())
        name = try c.value(.name, default: "New Setlist")
        entries = try c.value(.entries, default: [])
        currentIndex = try c.value(.currentIndex, default: 0)
    }
}

extension SetlistEntry {
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.value(.id, default: UUID())
        presetId = try c.decode(UUID.self, forKey: .presetId)
        notes = try c.value(.notes, default: "")
        pauseAfter = try c.value(.pauseAfter, default: false)
    }
}

extension KeyboardZone {
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.value(.id, default: UUID())
        name = try c.value(.name, default: "Zone")
        lowNote = try c.value(.lowNote, default: 0)
        highNote = try c.value(.highNote, default: 127)
        transpose = try c.value(.transpose, default: 0)
        velocityCurve = try c.value(.velocityCurve, default: .linear)
        velocityFixed = try c.value(.velocityFixed, default: 100)
        isEnabled = try c.value(.isEnabled, default: true)
    }
}

extension MacPluginConfiguration {
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.value(.id, default: UUID())
        name = try c.value(.name, default: "Plugin")
        manufacturerName = try c.value(.manufacturerName, default: "")
        audioComponentDescription = try c.decode(AudioComponentDescription.self, forKey: .audioComponentDescription)
        presetData = try c.optional(.presetData)
        isBypassed = try c.value(.isBypassed, default: false)
    }
}

extension MacPreset {
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.value(.id, default: UUID())
        name = try c.value(.name, default: "New Preset")
        songName = try c.optional(.songName)
        rootNote = try c.optional(.rootNote)
        scale = try c.optional(.scale)
        filterMode = try c.value(.filterMode, default: .snap)
        bpm = try c.optional(.bpm)
        channelStates = try c.value(.channelStates, default: [])
        order = try c.value(.order, default: 0)
        triggerSourceName = try c.optional(.triggerSourceName)
        triggerChannel = try c.optional(.triggerChannel)
        triggerNote = try c.optional(.triggerNote)
        externalMIDIMessages = try c.value(.externalMIDIMessages, default: [])
        backingTrack = try c.optional(.backingTrack)
    }
}

extension MacSong {
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.value(.id, default: UUID())
        name = try c.value(.name, default: "New Song")
        bpm = try c.optional(.bpm)
        rootNote = try c.optional(.rootNote)
        scale = try c.optional(.scale)
        externalMIDIMessages = try c.value(.externalMIDIMessages, default: [])
        sections = try c.value(.sections, default: [])
        order = try c.value(.order, default: 0)
    }
}

extension SongSection {
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.value(.id, default: UUID())
        name = try c.value(.name, default: "New Section")
        channelStates = try c.value(.channelStates, default: [])
        externalMIDIMessages = try c.value(.externalMIDIMessages, default: [])
        order = try c.value(.order, default: 0)
    }
}

extension BackingTrack {
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.value(.id, default: UUID())
        name = try c.value(.name, default: "Backing Track")
        fileBookmark = try c.optional(.fileBookmark)
        filePath = try c.optional(.filePath)
        startPosition = try c.value(.startPosition, default: 0)
        volume = try c.value(.volume, default: 1)
        isStereoSplit = try c.value(.isStereoSplit, default: false)
        clickVolume = try c.value(.clickVolume, default: 1)
        musicVolume = try c.value(.musicVolume, default: 1)
        autoStart = try c.value(.autoStart, default: true)
        loopEnabled = try c.value(.loopEnabled, default: false)
    }
}

extension MacChannelState {
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.value(.id, default: UUID())
        channelId = try c.decode(UUID.self, forKey: .channelId)
        channelIndex = try c.optional(.channelIndex)
        volume = try c.value(.volume, default: 1)
        pan = try c.value(.pan, default: 0)
        isMuted = try c.value(.isMuted, default: false)
        isSoloed = try c.value(.isSoloed, default: false)
    }
}

extension MIDICCMapping {
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.value(.id, default: UUID())
        cc = try c.decode(Int.self, forKey: .cc)
        channel = try c.optional(.channel)
        sourceName = try c.optional(.sourceName)
        target = try c.decode(MIDIMappingTarget.self, forKey: .target)
        targetChannelId = try c.optional(.targetChannelId)
        targetPluginId = try c.optional(.targetPluginId)
        targetParameterIndex = try c.optional(.targetParameterIndex)
        displayName = try c.value(.displayName, default: "")
    }
}

extension PresetTriggerMapping {
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.value(.id, default: UUID())
        triggerType = try c.decode(PresetTriggerType.self, forKey: .triggerType)
        channel = try c.optional(.channel)
        sourceName = try c.optional(.sourceName)
        data1 = try c.decode(Int.self, forKey: .data1)
        data2Min = try c.optional(.data2Min)
        data2Max = try c.optional(.data2Max)
        presetIndex = try c.decode(Int.self, forKey: .presetIndex)
        displayName = try c.value(.displayName, default: "")
    }
}

extension SongTriggerMapping {
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.value(.id, default: UUID())
        triggerType = try c.decode(PresetTriggerType.self, forKey: .triggerType)
        channel = try c.optional(.channel)
        sourceName = try c.optional(.sourceName)
        data1 = try c.decode(Int.self, forKey: .data1)
        data2Min = try c.optional(.data2Min)
        data2Max = try c.optional(.data2Max)
        targetSongId = try c.decode(UUID.self, forKey: .targetSongId)
        targetSectionIndex = try c.optional(.targetSectionIndex)
        displayName = try c.value(.displayName, default: "")
    }
}

extension ControlAction {
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.value(.id, default: UUID())
        kind = try c.decode(ControlActionKind.self, forKey: .kind)
        channelId = try c.decode(UUID.self, forKey: .channelId)
        pluginId = try c.optional(.pluginId)
        parameterKeyPath = try c.optional(.parameterKeyPath)
        parameterAddress = try c.optional(.parameterAddress)
        displayName = try c.value(.displayName, default: "")
        outputMinimum = try c.value(.outputMinimum, default: 0)
        outputMaximum = try c.value(.outputMaximum, default: 1)
        isInverted = try c.value(.isInverted, default: false)
    }
}

extension ControlBinding {
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.value(.id, default: UUID())
        name = try c.value(.name, default: "")
        input = try c.decode(ControlMIDIInput.self, forKey: .input)
        behavior = try c.value(.behavior, default: .continuous)
        actions = try c.value(.actions, default: [])
        consumesEvent = try c.value(.consumesEvent, default: true)
        isEnabled = try c.value(.isEnabled, default: true)
    }
}
