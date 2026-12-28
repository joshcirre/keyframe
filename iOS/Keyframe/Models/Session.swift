import Foundation
import AudioToolbox
import KeyframeKit
import UIKit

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

/// One destination in a MIDI control bundle. Parameter key paths are the persistent
/// identifier recommended by Audio Unit; the address is retained only as a fallback.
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

/// Represents a complete performance session configuration
/// Includes all channels, plugins, and song presets
struct Session: Codable, Identifiable, Equatable {
    let id: UUID
    var name: String
    var channels: [ChannelConfiguration]
    var masterVolume: Float
    var songs: [PerformanceSong]
    var activeSongId: UUID?
    var createdAt: Date
    var modifiedAt: Date
    /// Optional keeps sessions created before unified control bindings decodable.
    var controlBindings: [ControlBinding]?
    
    // MARK: - Initialization
    
    init(
        id: UUID = UUID(),
        name: String = "New Session",
        channels: [ChannelConfiguration] = [],
        masterVolume: Float = 1.0,
        songs: [PerformanceSong] = [],
        activeSongId: UUID? = nil,
        controlBindings: [ControlBinding] = []
    ) {
        self.id = id
        self.name = name
        self.channels = channels
        self.masterVolume = masterVolume
        self.songs = songs
        self.activeSongId = activeSongId
        self.createdAt = Date()
        self.modifiedAt = Date()
        self.controlBindings = controlBindings
    }
    
    // MARK: - Helpers
    
    var activeSong: PerformanceSong? {
        songs.first { $0.id == activeSongId }
    }
    
    mutating func touch() {
        modifiedAt = Date()
    }
}

// MARK: - Channel Configuration

enum ChannelKind: String, Codable, CaseIterable, Equatable {
    case instrument
    case audioInput

    var displayName: String {
        switch self {
        case .instrument: return "Instrument"
        case .audioInput: return "Audio"
        }
    }
}

/// A physical input is one-based, like the number printed on the interface.
/// Keep its identity so an unplug can't turn a different mic into the guitar.
struct AudioInputJack: Codable, Hashable {
    let portID: String
    let number: Int

    func isAvailable(on port: AudioRoutePort?) -> Bool {
        guard let port else { return false }
        return !portID.isEmpty && portID == port.id && number > 0 && number <= port.channelCount
    }
}

/// Configuration for a single channel in the session
struct ChannelConfiguration: Identifiable, Equatable {
    let id: UUID
    var kind: ChannelKind
    var name: String
    var instrument: PluginConfiguration?
    var effects: [PluginConfiguration]
    var volume: Float
    var pan: Float
    var isMuted: Bool
    var midiChannel: Int  // 1-16, 0 = omni (any channel)
    var midiSourceName: String?  // nil = any source, or specific controller name
    var bloomSlot: Int?
    var scaleFilterEnabled: Bool
    var isChordPadTarget: Bool
    var isSingleNoteTarget: Bool

    /// Octave transpose for this channel (-3 to +3 octaves)
    var octaveTranspose: Int

    /// Preferred hardware input for audio channels. nil = current/default session input.
    var audioInputPortUID: String?
    var audioInputDisplayName: String?
    /// nil preserves the original full input, including stereo sources.
    var inputJack: AudioInputJack?

    /// Preferred output pair for this channel. 0 = main output pair.
    var audioOutputPairIndex: Int

    // MIDI Control mapping (for fader/volume control)
    var controlSourceName: String?  // MIDI device that controls this channel's fader
    var controlChannel: Int?        // MIDI channel (1-16, nil = any channel)
    var controlCC: Int?             // CC number that controls volume (nil = not mapped)
    var controlNote: Int?           // Note number whose velocity controls volume (nil = not mapped)

    /// CC-to-AUParameter mappings for this channel's instrument
    var ccParameterMappings: [CCParameterMapping] = []

    init(
        id: UUID = UUID(),
        kind: ChannelKind = .instrument,
        name: String = "New Channel",
        instrument: PluginConfiguration? = nil,
        effects: [PluginConfiguration] = [],
        volume: Float = 1.0,
        pan: Float = 0.0,
        isMuted: Bool = false,
        midiChannel: Int = 0,
        midiSourceName: String? = "__none__",  // Default to NONE - user must select input
        scaleFilterEnabled: Bool = true,
        isChordPadTarget: Bool = false,
        isSingleNoteTarget: Bool = false,
        octaveTranspose: Int = 0,
        audioInputPortUID: String? = nil,
        audioInputDisplayName: String? = nil,
        inputJack: AudioInputJack? = nil,
        audioOutputPairIndex: Int = 0,
        controlSourceName: String? = nil,
        controlChannel: Int? = nil,
        controlCC: Int? = nil,
        controlNote: Int? = nil,
        ccParameterMappings: [CCParameterMapping] = []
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
        self.isSingleNoteTarget = isSingleNoteTarget
        self.octaveTranspose = octaveTranspose
        self.audioInputPortUID = audioInputPortUID
        self.audioInputDisplayName = audioInputDisplayName
        self.inputJack = inputJack
        self.audioOutputPairIndex = audioOutputPairIndex
        self.controlSourceName = controlSourceName
        self.controlChannel = controlChannel
        self.controlCC = controlCC
        self.controlNote = controlNote
        self.ccParameterMappings = ccParameterMappings
    }
}

// MARK: - ChannelConfiguration Codable (backwards compatible)

extension ChannelConfiguration: Codable {
    enum CodingKeys: String, CodingKey {
        case id, kind, name, instrument, effects, volume, pan, isMuted
        case midiChannel, midiSourceName, scaleFilterEnabled, bloomSlot
        case isChordPadTarget, isSingleNoteTarget, octaveTranspose
        case audioInputPortUID, audioInputDisplayName, inputJack, audioOutputPairIndex
        case controlSourceName, controlChannel, controlCC, controlNote
        case ccParameterMappings
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)

        id = try container.decode(UUID.self, forKey: .id)
        kind = try container.decodeIfPresent(ChannelKind.self, forKey: .kind) ?? .instrument
        name = try container.decode(String.self, forKey: .name)
        instrument = try container.decodeIfPresent(PluginConfiguration.self, forKey: .instrument)
        effects = try container.decodeIfPresent([PluginConfiguration].self, forKey: .effects) ?? []
        volume = try container.decodeIfPresent(Float.self, forKey: .volume) ?? 1.0
        pan = try container.decodeIfPresent(Float.self, forKey: .pan) ?? 0.0
        isMuted = try container.decodeIfPresent(Bool.self, forKey: .isMuted) ?? false
        midiChannel = try container.decodeIfPresent(Int.self, forKey: .midiChannel) ?? 0
        midiSourceName = try container.decodeIfPresent(String.self, forKey: .midiSourceName)  // Missing means ALL: NONE is stored as "__none__"
        bloomSlot = try container.decodeIfPresent(Int.self, forKey: .bloomSlot)
        scaleFilterEnabled = try container.decodeIfPresent(Bool.self, forKey: .scaleFilterEnabled) ?? true
        isChordPadTarget = try container.decodeIfPresent(Bool.self, forKey: .isChordPadTarget) ?? false
        // New fields - default to false/0 if missing
        isSingleNoteTarget = try container.decodeIfPresent(Bool.self, forKey: .isSingleNoteTarget) ?? false
        octaveTranspose = try container.decodeIfPresent(Int.self, forKey: .octaveTranspose) ?? 0
        audioInputPortUID = try container.decodeIfPresent(String.self, forKey: .audioInputPortUID)
        audioInputDisplayName = try container.decodeIfPresent(String.self, forKey: .audioInputDisplayName)
        inputJack = try container.decodeIfPresent(AudioInputJack.self, forKey: .inputJack)
        audioOutputPairIndex = try container.decodeIfPresent(Int.self, forKey: .audioOutputPairIndex) ?? 0
        controlSourceName = try container.decodeIfPresent(String.self, forKey: .controlSourceName)
        controlChannel = try container.decodeIfPresent(Int.self, forKey: .controlChannel)
        controlCC = try container.decodeIfPresent(Int.self, forKey: .controlCC)
        controlNote = try container.decodeIfPresent(Int.self, forKey: .controlNote)
        ccParameterMappings = try container.decodeIfPresent([CCParameterMapping].self, forKey: .ccParameterMappings) ?? []
    }
}

// MARK: - Plugin Configuration

/// Configuration for a loaded plugin (instrument or effect)
struct PluginConfiguration: Codable, Identifiable, Equatable {
    let id: UUID
    var name: String
    var manufacturerName: String
    var componentType: UInt32
    var componentSubType: UInt32
    var componentManufacturer: UInt32
    var presetData: Data?
    /// Used for first load. Subsequent native AU edits live in presetData.
    var patch: SoundPatch?
    var isBypassed: Bool
    
    init(
        id: UUID = UUID(),
        name: String,
        manufacturerName: String,
        componentType: UInt32,
        componentSubType: UInt32,
        componentManufacturer: UInt32,
        presetData: Data? = nil,
        isBypassed: Bool = false
    ) {
        self.id = id
        self.name = name
        self.manufacturerName = manufacturerName
        self.componentType = componentType
        self.componentSubType = componentSubType
        self.componentManufacturer = componentManufacturer
        self.presetData = presetData
        self.isBypassed = isBypassed
    }
    
    var audioComponentDescription: AudioComponentDescription {
        AudioComponentDescription(
            componentType: componentType,
            componentSubType: componentSubType,
            componentManufacturer: componentManufacturer,
            componentFlags: 0,
            componentFlagsMask: 0
        )
    }
}

/// A patch is loaded once per channel. Switching sections only changes
/// which parts follow the input, their dynamics and their mixer levels.
struct BloomScene: Codable, Equatable {
    struct Lane: Codable, Equatable {
        var slot: Int
        var channelID: UUID
        var part: BloomPart
        var style: BloomStyle
        var velocity: Int
    }
    var inputID: UUID
    var effectID: UUID
    var setup: GuitarSetup
    var lanes: [Lane]
    var fadeSeconds: Double = 0
}

// MARK: - Performance Song

/// Optional display information from a Mac set. The occurrence belongs to the
/// set position, so adjacent repeats of one song still get separate rows.
struct PresetChart: Codable, Equatable {
    let occurrence: UUID
    let meter: String?
    let bars: Int?
    let chords: [KeyframeKit.Chord]
    let originalRoot: Int?
    let useFlats: Bool
    let fade: Double?

    func symbols(in root: Int) -> [String] {
        chords.map { $0.shifted(by: root - (originalRoot ?? root), flats: useFlats) }
    }
}

/// A song with scale settings and channel state presets
struct PerformanceSong: Codable, Identifiable, Equatable {
    let id: UUID
    var name: String              // Preset name (e.g., "Clean Chorus")
    var songName: String?         // Optional song name (e.g., "The Joy")
    var rootNote: Int
    var scaleType: ScaleType
    var filterMode: FilterMode
    var chordPadPerformanceMode: ChordPadPerformanceMode
    var chordPadNoteCount: ChordPadNoteCount
    var chordPadStrumIntervalMs: Double
    var chordPadArpPattern: ChordPadArpPattern
    var chordPadArpRate: ChordPadArpRate
    var transposeEnabled: Bool
    var transposeBaseNote: Int
    var bpm: Int?
    var channelStates: [ChannelPresetState]
    var bloom: BloomScene?
    var chart: PresetChart?
    var order: Int  // For setlist ordering

    // MIDI trigger mapping (for selecting this song via MIDI)
    var triggerSourceName: String?  // MIDI device that can trigger this song
    var triggerChannel: Int?        // MIDI channel (1-16, nil = any channel)
    var triggerNote: Int?           // Note number that triggers this song (nil = not mapped)

    // External MIDI output messages (sent when this song is selected)
    var externalMIDIMessages: [ExternalMIDIMessage]

    init(
        id: UUID = UUID(),
        name: String,
        songName: String? = nil,
        rootNote: Int = 0,
        scaleType: ScaleType = .major,
        filterMode: FilterMode = .snap,
        chordPadPerformanceMode: ChordPadPerformanceMode = .hit,
        chordPadNoteCount: ChordPadNoteCount = .three,
        chordPadStrumIntervalMs: Double = 22,
        chordPadArpPattern: ChordPadArpPattern = .up,
        chordPadArpRate: ChordPadArpRate = .eighth,
        transposeEnabled: Bool = false,
        transposeBaseNote: Int? = nil,
        bpm: Int? = nil,
        channelStates: [ChannelPresetState] = [],
        order: Int = 0,
        triggerSourceName: String? = nil,
        triggerChannel: Int? = nil,
        triggerNote: Int? = nil,
        externalMIDIMessages: [ExternalMIDIMessage] = []
    ) {
        self.id = id
        self.name = name
        self.songName = songName
        self.rootNote = rootNote
        self.scaleType = scaleType
        self.filterMode = filterMode
        self.chordPadPerformanceMode = chordPadPerformanceMode
        self.chordPadNoteCount = chordPadNoteCount
        self.chordPadStrumIntervalMs = chordPadStrumIntervalMs
        self.chordPadArpPattern = chordPadArpPattern
        self.chordPadArpRate = chordPadArpRate
        self.transposeEnabled = transposeEnabled
        self.transposeBaseNote = transposeBaseNote ?? rootNote
        self.bpm = bpm
        self.channelStates = channelStates
        self.order = order
        self.triggerSourceName = triggerSourceName
        self.triggerChannel = triggerChannel
        self.triggerNote = triggerNote
        self.externalMIDIMessages = externalMIDIMessages
    }
    
    var keyDisplayName: String {
        let noteName = NoteName(rawValue: rootNote)?.displayName ?? "?"
        return "\(noteName) \(scaleType.rawValue)"
    }
    
    var keyShortName: String {
        let noteName = NoteName(rawValue: rootNote)?.displayName ?? "?"
        let suffix = scaleType == .major ? "maj" : "min"
        return "\(noteName)\(suffix)"
    }

    var playedRootNote: Int {
        transposeEnabled ? transposeBaseNote : rootNote
    }

    var playedKeyDisplayName: String {
        let noteName = NoteName(rawValue: playedRootNote)?.displayName ?? "?"
        return "\(noteName) \(scaleType.rawValue)"
    }

    var playedKeyShortName: String {
        let noteName = NoteName(rawValue: playedRootNote)?.displayName ?? "?"
        let suffix = scaleType == .major ? "maj" : "min"
        return "\(noteName)\(suffix)"
    }

    var transposeSemitones: Int {
        guard transposeEnabled else { return 0 }
        return NoteName.signedSemitoneDistance(from: playedRootNote, to: rootNote)
    }

    var transposeSemitoneDisplay: String {
        let semitones = transposeSemitones
        if semitones == 0 {
            return "0 ST"
        }

        let sign = semitones > 0 ? "+" : ""
        return "\(sign)\(semitones) ST"
    }

    var transposeDescription: String? {
        guard transposeEnabled else { return nil }

        let direction: String
        if transposeSemitones == 0 {
            direction = "UNISON"
        } else if transposeSemitones > 0 {
            direction = "UP \(abs(transposeSemitones)) SEMITONE\(abs(transposeSemitones) == 1 ? "" : "S")"
        } else {
            direction = "DOWN \(abs(transposeSemitones)) SEMITONE\(abs(transposeSemitones) == 1 ? "" : "S")"
        }

        return "PLAY \(playedKeyDisplayName.uppercased()) -> SOUND \(keyDisplayName.uppercased()) (\(direction))"
    }
}

// MARK: - PerformanceSong Codable (backwards compatible)

extension PerformanceSong {
    enum CodingKeys: String, CodingKey {
        case id, name, songName, rootNote, scaleType, filterMode
        case chordPadPerformanceMode, chordPadNoteCount, chordPadStrumIntervalMs, chordPadArpPattern, chordPadArpRate
        case transposeEnabled, transposeBaseNote
        case bpm, channelStates, order, bloom, chart
        case triggerSourceName, triggerChannel, triggerNote
        case externalMIDIMessages
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)

        id = try container.decode(UUID.self, forKey: .id)
        name = try container.decode(String.self, forKey: .name)
        songName = try container.decodeIfPresent(String.self, forKey: .songName)
        rootNote = try container.decodeIfPresent(Int.self, forKey: .rootNote) ?? 0
        scaleType = try container.decodeIfPresent(ScaleType.self, forKey: .scaleType) ?? .major
        filterMode = try container.decodeIfPresent(FilterMode.self, forKey: .filterMode) ?? .snap
        chordPadPerformanceMode = try container.decodeIfPresent(ChordPadPerformanceMode.self, forKey: .chordPadPerformanceMode) ?? .hit
        chordPadNoteCount = try container.decodeIfPresent(ChordPadNoteCount.self, forKey: .chordPadNoteCount) ?? .three
        chordPadStrumIntervalMs = try container.decodeIfPresent(Double.self, forKey: .chordPadStrumIntervalMs) ?? 22
        chordPadArpPattern = try container.decodeIfPresent(ChordPadArpPattern.self, forKey: .chordPadArpPattern) ?? .up
        chordPadArpRate = try container.decodeIfPresent(ChordPadArpRate.self, forKey: .chordPadArpRate) ?? .eighth
        transposeEnabled = try container.decodeIfPresent(Bool.self, forKey: .transposeEnabled) ?? false
        transposeBaseNote = try container.decodeIfPresent(Int.self, forKey: .transposeBaseNote) ?? rootNote
        bpm = try container.decodeIfPresent(Int.self, forKey: .bpm)
        bloom = try container.decodeIfPresent(BloomScene.self, forKey: .bloom)
        chart = try container.decodeIfPresent(PresetChart.self, forKey: .chart)
        channelStates = try container.decodeIfPresent([ChannelPresetState].self, forKey: .channelStates) ?? []
        order = try container.decodeIfPresent(Int.self, forKey: .order) ?? 0
        triggerSourceName = try container.decodeIfPresent(String.self, forKey: .triggerSourceName)
        triggerChannel = try container.decodeIfPresent(Int.self, forKey: .triggerChannel)
        triggerNote = try container.decodeIfPresent(Int.self, forKey: .triggerNote)
        externalMIDIMessages = try container.decodeIfPresent([ExternalMIDIMessage].self, forKey: .externalMIDIMessages) ?? []
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)

        try container.encode(id, forKey: .id)
        try container.encode(name, forKey: .name)
        try container.encodeIfPresent(songName, forKey: .songName)
        try container.encode(rootNote, forKey: .rootNote)
        try container.encode(scaleType, forKey: .scaleType)
        try container.encode(filterMode, forKey: .filterMode)
        try container.encode(chordPadPerformanceMode, forKey: .chordPadPerformanceMode)
        try container.encode(chordPadNoteCount, forKey: .chordPadNoteCount)
        try container.encode(chordPadStrumIntervalMs, forKey: .chordPadStrumIntervalMs)
        try container.encode(chordPadArpPattern, forKey: .chordPadArpPattern)
        try container.encode(chordPadArpRate, forKey: .chordPadArpRate)
        try container.encode(transposeEnabled, forKey: .transposeEnabled)
        try container.encode(transposeBaseNote, forKey: .transposeBaseNote)
        try container.encodeIfPresent(bpm, forKey: .bpm)
        try container.encodeIfPresent(bloom, forKey: .bloom)
        try container.encodeIfPresent(chart, forKey: .chart)
        try container.encode(channelStates, forKey: .channelStates)
        try container.encode(order, forKey: .order)
        try container.encodeIfPresent(triggerSourceName, forKey: .triggerSourceName)
        try container.encodeIfPresent(triggerChannel, forKey: .triggerChannel)
        try container.encodeIfPresent(triggerNote, forKey: .triggerNote)
        try container.encode(externalMIDIMessages, forKey: .externalMIDIMessages)
    }
}

// MARK: - Default Session

extension Session {
    /// Only the untouched starting preset can be replaced by the local rig.
    /// A session with no channels can still contain carefully prepared MIDI cues.
    var isBlankForGuitar: Bool {
        guard name == "Untitled", channels.isEmpty, controlBindings?.isEmpty != false,
              songs.count == 1, let song = activeSong else { return false }
        return song == PerformanceSong(id: song.id, name: "DEFAULT", bpm: 120)
    }

    /// Create a default empty session
    static func defaultSession() -> Session {
        let songs = [
            PerformanceSong(name: "DEFAULT", rootNote: 0, scaleType: .major, bpm: 120, order: 0)
        ]

        return Session(
            name: "Untitled",
            channels: [],
            songs: songs,
            activeSongId: songs.first?.id
        )
    }
}

// MARK: - Session Store

/// Manages persistence of sessions
@Observable
@MainActor
final class SessionStore {

    #if DEBUG && targetEnvironment(simulator)
    static let shared = Walkthrough.enabled ? Walkthrough.library() : SessionStore()
    #else
    static let shared = SessionStore()
    #endif

    var currentSession: Session
    var savedSessions: [Session] = []

    /// Set when stored sessions could not be read or written. The UI shows it and may clear it.
    var recoveryMessage: String?

    @ObservationIgnored private let fileStore: SessionFileStore
    @ObservationIgnored private let saveDelay: TimeInterval
    @ObservationIgnored private var pendingSave: DispatchWorkItem?
    /// Last version of each saved session sent to disk, so saving one does not rewrite the others.
    @ObservationIgnored private var storedSessions: [UUID: Session]
    private var failedSaves: [SessionFileStore.Slot: String] = [:]

    var currentSaveFailed: Bool {
        failedSaves[.current] != nil || savedCopyNeedsRetry(currentSession.id)
    }

    func savedCopyNeedsRetry(_ id: UUID) -> Bool {
        failedSaves[.saved(id)] != nil
    }

    private convenience init() {
        self.init(directory: SessionFileStore.defaultDirectory, legacyDefaults: .standard)
    }

    init(directory: URL, legacyDefaults: UserDefaults? = nil, saveDelay: TimeInterval = 0.5) {
        let fileStore = SessionFileStore(directory: directory)
        let contents = fileStore.load(migratingFrom: legacyDefaults)

        self.fileStore = fileStore
        self.saveDelay = saveDelay
        currentSession = contents.current ?? Session.defaultSession()
        savedSessions = contents.saved
        storedSessions = Dictionary(contents.saved.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        recoveryMessage = contents.problems.isEmpty ? nil : contents.problems.joined(separator: "\n")

        let center = NotificationCenter.default
        center.addObserver(forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.writePendingSaveInBackground() }
        }
        center.addObserver(forName: UIApplication.willTerminateNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.flushPendingSave() }
        }
    }

    /// Music can still be playing, so this must not wait for the disk on the main queue.
    private func writePendingSaveInBackground() {
        let endTask = UIApplication.beginSaveTask { [weak self] in self?.flushPendingSave() }
        writePendingSave()
        afterPendingWrites { endTask() }
    }

    /// Schedules a save. Calls made while one is already scheduled share it, so a fader
    /// sweep writes at most once per `saveDelay` and never waits longer than that.
    func saveCurrentSession() {
        currentSession.touch()

        guard pendingSave == nil else { return }
        let save = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated { self?.writeCurrentSession() }
        }
        pendingSave = save
        DispatchQueue.main.asyncAfter(deadline: .now() + saveDelay, execute: save)
    }

    /// Writes any scheduled save and waits until everything is on disk.
    func flushPendingSave() {
        writePendingSave()
        fileStore.waitForPendingWrites()
    }

    /// Starts any scheduled save now, without waiting for it.
    func writePendingSave() {
        if pendingSave != nil {
            writeCurrentSession()
        }
    }

    /// Calls back on the main queue once every write requested so far has finished.
    func afterPendingWrites(_ completion: @escaping @MainActor () -> Void) {
        fileStore.afterPendingWrites {
            DispatchQueue.main.async { completion() }
        }
    }

    private func writeCurrentSession() {
        pendingSave?.cancel()
        pendingSave = nil
        write(currentSession, to: .current)
    }

    private func write(_ session: Session, to slot: SessionFileStore.Slot) {
        fileStore.save(session, to: slot) { [weak self] error in
            DispatchQueue.main.async {
                self?.finishedSaving(session, to: slot, error: error)
            }
        }
    }

    private func finishedSaving(_ session: Session, to slot: SessionFileStore.Slot, error: Error?) {
        guard let error else {
            clearSaveFailure(for: slot)
            return
        }
        // Report once, not on every retry, so that the message can be dismissed.
        guard failedSaves[slot] == nil else { return }
        let message = "\"\(session.name)\" could not be saved: \(error.localizedDescription)"
        failedSaves[slot] = message
        recoveryMessage = message
    }

    private func clearSaveFailure(for slot: SessionFileStore.Slot) {
        guard let resolved = failedSaves[slot] else { return }
        failedSaves[slot] = nil
        // A retry can finish before Settings closes. Keep unrelated notices.
        if recoveryMessage == resolved { recoveryMessage = failedSaves.values.first }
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

    func removeControlBindings(channelId: UUID, pluginId: UUID? = nil) {
        currentSession.controlBindings?.removeAll { binding in
            binding.actions.contains { action in
                action.channelId == channelId && (pluginId == nil || action.pluginId == pluginId)
            }
        }
        saveCurrentSession()
    }
    
    /// Sync plugin preset state from AudioEngine's live channel strips back to the session config.
    /// Call this before saving to ensure instrument/effect presets are persisted.
    func syncPluginStateFromAudioEngine() {
        let strips = AudioEngine.shared.channelStrips

        for strip in strips {
            guard let index = currentSession.channels.firstIndex(where: { $0.id == strip.id }) else { continue }
            strip.captureState(into: &currentSession.channels[index])
        }

        print("SessionStore: Synced plugin state from \(strips.count) channel strips")
    }

    /// Copy the state of one live plugin into the session.
    func capturePluginState(ofSlot id: UUID, from strip: ChannelStrip) {
        guard let index = currentSession.channels.firstIndex(where: { $0.id == strip.id }) else { return }
        strip.captureState(ofSlot: id, into: &currentSession.channels[index])
    }

    /// Save an effect that finished loading, in the place it has in the chain.
    func addEffect(_ plugin: PluginConfiguration, to strip: ChannelStrip) {
        guard let index = currentSession.channels.firstIndex(where: { $0.id == strip.id }) else { return }
        currentSession.channels[index].effects.append(plugin)
        strip.sortEffects(in: &currentSession.channels[index])
        saveCurrentSession()
    }

    // MARK: - Unreadable Presets

    /// Tell the performer which plugins are not playing their saved sound.
    func reportUnreadablePresets(in strips: [ChannelStrip]) {
        let names = strips.flatMap(\.unreadableSlots).map { "\"\($0.name)\"" }
        guard !names.isEmpty else { return }
        let message = "The saved sound of \(names.formatted()) could not be read, so the default sound is playing. "
            + "The unreadable data was kept. To replace it, edit the plugin or choose Use Current Sound in the channel's settings."
        recoveryMessage = [recoveryMessage, message].compactMap { $0 }.joined(separator: "\n")
    }

    /// The performer accepts what an unreadable plugin sounds like now. The old preset moves to
    /// the recovery folder first, and stays protected if that fails.
    /// This finishes before returning, so that a Save As right after it has the new sound.
    func useCurrentSound(ofSlot id: UUID, in strip: ChannelStrip) {
        guard strip.unreadableSlots.contains(where: { $0.id == id }),
              let channel = currentSession.channels.firstIndex(where: { $0.id == strip.id }) else { return }
        let config = currentSession.channels[channel]
        let effect = config.effects.firstIndex { $0.id == id }
        guard let plugin = effect.map({ config.effects[$0] }) ?? config.instrument, plugin.id == id else { return }

        guard let sound = strip.liveState(ofSlot: id) else {
            recoveryMessage = "The current sound of \"\(plugin.name)\" was not saved, because the plugin did not provide it. Its old data was kept."
            return
        }
        do {
            try fileStore.keepForRecovery(plugin.presetData ?? Data(), named: "Preset-\(id.uuidString)")
        } catch {
            recoveryMessage = "The current sound of \"\(plugin.name)\" was not saved, because its old data could not be set aside: \(error.localizedDescription)"
            return
        }

        if let effect {
            currentSession.channels[channel].effects[effect].presetData = sound
        } else {
            currentSession.channels[channel].instrument?.presetData = sound
        }
        strip.replaceSavedState(ofSlot: id, with: sound)
        saveCurrentSession()
    }

    func saveSessions() {
        for session in savedSessions where storedSessions[session.id] != session || savedCopyNeedsRetry(session.id) {
            storedSessions[session.id] = session
            write(session, to: .saved(session.id))
        }

        let remainingIDs = Set(savedSessions.map(\.id))
        for id in storedSessions.keys where !remainingIDs.contains(id) {
            storedSessions[id] = nil
            clearSaveFailure(for: .saved(id))
            fileStore.deleteSavedSession(id: id)
        }
    }
    
    /// Adds a saved session, or replaces the one with the same id, without opening it. When it
    /// cannot be written this throws and takes it back out. Unlike other saves it does not set
    /// `recoveryMessage`, because that alert would cover the controls when nobody asked to save.
    func importSession(_ session: Session) async throws {
        let previous = savedSessions.first { $0.id == session.id }
        // Before the first wait, so that nobody can open the old version from here on
        replaceSavedSession(id: session.id, with: session)

        let error = await withCheckedContinuation { continuation in
            fileStore.save(session, to: .saved(session.id)) { continuation.resume(returning: $0) }
        }
        guard let error else { return }
        // The performer may have saved over it or deleted it while it was being written
        if savedSessions.contains(session) {
            replaceSavedSession(id: session.id, with: previous)
        }
        throw error
    }

    private func replaceSavedSession(id: UUID, with session: Session?) {
        let index = savedSessions.firstIndex { $0.id == id } ?? savedSessions.endIndex
        let range = index..<min(index + 1, savedSessions.endIndex)
        savedSessions.replaceSubrange(range, with: [session].compactMap { $0 })
        storedSessions[id] = session
    }

    func saveSessionAs(_ name: String) {
        // Sync plugin state before saving
        syncPluginStateFromAudioEngine()
        
        // Create a NEW session with a new ID (standard "Save As" behavior)
        // This allows the original saved session to remain unchanged
        let newSession = Session(
            id: UUID(),  // New ID!
            name: name,
            channels: currentSession.channels,
            masterVolume: currentSession.masterVolume,
            songs: currentSession.songs,
            activeSongId: currentSession.activeSongId,
            controlBindings: currentSession.controlBindings ?? []
        )

        // Switch current session to the new one
        currentSession = newSession
        saveCurrentSession()

        // Add to saved sessions list
        savedSessions.append(newSession)
        saveSessions()

        print("SessionStore: Created new session '\(name)' with ID \(newSession.id)")
    }

    /// Update the saved copy of the current session (if it exists in saved sessions)
    /// Returns true if an existing saved session was updated, false if not found
    @discardableResult
    func updateSavedSession() -> Bool {
        // Sync plugin state before saving
        syncPluginStateFromAudioEngine()
        saveCurrentSession()

        // Find and update the saved copy if it exists
        if let index = savedSessions.firstIndex(where: { $0.id == currentSession.id }) {
            savedSessions[index] = currentSession
            saveSessions()
            print("SessionStore: Updated saved session '\(currentSession.name)'")
            return true
        }
        return false
    }

    func loadSession(_ session: Session) {
        currentSession = session
        saveCurrentSession()
    }

    func deleteSession(_ session: Session) {
        savedSessions.removeAll { $0.id == session.id }
        saveSessions()
    }
    
    // MARK: - Song Management
    
    func setActiveSong(_ song: PerformanceSong) {
        currentSession.activeSongId = song.id
        saveCurrentSession()
    }
    
    func addSong(_ song: PerformanceSong) {
        var newSong = song
        newSong.order = currentSession.songs.count
        currentSession.songs.append(newSong)
        saveCurrentSession()
    }
    
    func updateSong(_ song: PerformanceSong) {
        if let index = currentSession.songs.firstIndex(where: { $0.id == song.id }) {
            currentSession.songs[index] = song
            saveCurrentSession()
        }
    }
    
    func deleteSong(_ song: PerformanceSong) {
        currentSession.songs.removeAll { $0.id == song.id }
        if currentSession.activeSongId == song.id {
            currentSession.activeSongId = currentSession.songs.first?.id
        }
        saveCurrentSession()
    }

    func moveSong(from sourceIndex: Int, to destinationIndex: Int) {
        guard sourceIndex != destinationIndex,
              sourceIndex >= 0, sourceIndex < currentSession.songs.count,
              destinationIndex >= 0, destinationIndex < currentSession.songs.count else {
            return
        }

        let song = currentSession.songs.remove(at: sourceIndex)
        currentSession.songs.insert(song, at: destinationIndex)

        // Update order values to match array positions
        for (index, _) in currentSession.songs.enumerated() {
            currentSession.songs[index].order = index
        }

        saveCurrentSession()
    }

    // MARK: - Channel Management
    
    func updateChannel(_ channel: ChannelConfiguration) {
        if let index = currentSession.channels.firstIndex(where: { $0.id == channel.id }) {
            currentSession.channels[index] = channel
            saveCurrentSession()
        }
    }
}

// MARK: - Background Time

extension UIApplication {
    /// Ask for time to finish saving after the app leaves the screen. Call the result when
    /// done. The task ends once, however often that is called and even if time runs out first.
    static func beginSaveTask(onExpiration: @escaping () -> Void) -> () -> Void {
        var identifier = UIBackgroundTaskIdentifier.invalid
        let end = {
            guard identifier != .invalid else { return }
            shared.endBackgroundTask(identifier)
            identifier = .invalid
        }
        identifier = shared.beginBackgroundTask(withName: "Save session") {
            onExpiration()
            end()
        }
        return end
    }
}
