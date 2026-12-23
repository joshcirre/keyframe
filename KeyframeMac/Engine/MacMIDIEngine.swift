import Combine
import CoreMIDI
import Foundation
import os

// MARK: - Note Ledger

/// Tracks which incoming notes are holding which instrument notes.
///
/// Several inputs can hold the same output note (snapped notes, layers, two keyboards), so
/// each output is counted and released only when its last holder lets go.
struct NoteLedger {
    struct Input: Hashable {
        let sourceName: String?
        let channel: UInt8
        let note: UInt8
    }

    struct Output: Hashable {
        let channelId: UUID
        let note: UInt8
    }

    private var active: [Input: [Output]] = [:]
    private var frozen: [Input: Set<Output>] = [:]
    private var holdCounts: [Output: Int] = [:]

    var isEmpty: Bool { active.isEmpty && frozen.isEmpty && holdCounts.isEmpty }

    /// Record a new note. Returns outputs to release first: a second note-on without a
    /// note-off in between replaces the earlier one.
    mutating func noteOn(_ input: Input, outputs: [Output]) -> [Output] {
        let released = release(active.removeValue(forKey: input) ?? [])
        guard !outputs.isEmpty else { return released }

        active[input] = outputs
        for output in outputs {
            holdCounts[output, default: 0] += 1
        }
        return released
    }

    /// Record a release. Returns the outputs to silence. While frozen, the note joins
    /// whatever the same key already left ringing, so it is still let go exactly once.
    mutating func noteOff(_ input: Input, isFrozen: Bool) -> [Output] {
        guard let outputs = active.removeValue(forKey: input) else { return [] }
        guard isFrozen else { return release(outputs) }

        for output in outputs where !frozen[input, default: []].insert(output).inserted {
            _ = release([output])
        }
        return []
    }

    mutating func releaseFrozen() -> [Output] {
        let outputs = frozen.values.flatMap { $0 }
        frozen.removeAll()
        return release(outputs)
    }

    /// Forget everything. Returns every output that was sounding.
    mutating func releaseAll() -> [Output] {
        let outputs = Array(holdCounts.keys)
        self = NoteLedger()
        return outputs
    }

    private mutating func release(_ outputs: [Output]) -> [Output] {
        outputs.filter { output in
            let count = holdCounts[output, default: 0]
            holdCounts[output] = count > 1 ? count - 1 : nil
            return count <= 1
        }
    }
}

// MARK: - Routing Snapshot

/// Everything the MIDI thread needs to decide where an event goes. The main thread builds a
/// new one whenever something changes, so the MIDI thread never reads live objects.
private struct MIDIRouting {
    struct Channel {
        let strip: MacChannelStrip
        let midiChannel: Int
        let sourceName: String?
        let hasInstrument: Bool
        let isScaleFiltered: Bool
        let isChordPadTarget: Bool
        let zones: [KeyboardZone]
    }

    var channels: [Channel] = []

    var rootNote = 0
    var scaleType: ScaleType = .major
    var filterMode: FilterMode = .snap
    var isScaleFilterEnabled = true

    var chordPadChannel = 10
    var chordPadSourceName: String?
    var chordMapping: ChordMapping = .defaultMapping

    var isLearningMode = false
    var isCCLearningMode = false
    var bindingLearnRequest: UUID?
    var isFreezeLearnMode = false
    var learningTarget: MIDILearnTarget?
    var presetTriggerLearnTarget: PresetTriggerLearnTarget?
    var songTriggerLearnTarget: SongTriggerLearnTarget?

    var midiMappings: [MIDICCMapping] = []
    var controlBindings: [ControlBinding] = []
    var presetTriggerMappings: [PresetTriggerMapping] = []
    var songTriggerMappings: [SongTriggerMapping] = []

    var freezeMode: FreezeMode = .sustain
    var freezeTriggerCC: Int?
    var freezeTriggerChannel: Int?
    var freezeTriggerSourceName: String?

    var isExternalPresetTriggerEnabled = false
    var externalPresetTriggerChannel = 1
    var externalPresetTriggerSource: String?
}

/// MIDI Engine for macOS - handles CoreMIDI input/output and Network MIDI
/// Adapted from iOS MIDIEngine
final class MacMIDIEngine: ObservableObject {

    // MARK: - Singleton

    #if DEBUG && KEYFRAME_REHEARSAL
    static let shared = MacMIDIEngine(defaults: MacRehearsal.defaults, connectsHardware: false)
    #else
    static let shared = MacMIDIEngine()
    #endif

    // MARK: - Published Properties

    @Published private(set) var isInitialized = false
    @Published private(set) var startupFailure: OSStatus?

    var isAvailable: Bool { startupFailure == nil }
    @Published private(set) var connectedSources: [MacMIDISourceInfo] = []
    @Published private(set) var lastReceivedMessage: String?
    @Published private(set) var lastActivity: Date?
    private var lastActivityUpdateTime: Date = .distantPast
    private var lastMessageUpdateTime: Date = .distantPast

    // MARK: - Scale/Chord Settings

    @Published var currentRootNote: Int = 0 {
        didSet { publishRouting() }
    }
    @Published var currentScaleType: ScaleType = .major {
        didSet { publishRouting() }
    }
    @Published var filterMode: FilterMode = .snap {
        didSet { publishRouting() }
    }
    @Published var isScaleFilterEnabled = true {
        didSet { publishRouting() }
    }

    // MARK: - ChordPad Settings

    @Published var chordPadChannel: Int = 10 {
        didSet {
            publishRouting()
            saveChordPadSettings()
        }
    }
    @Published var chordPadSourceName: String? = nil {
        didSet {
            publishRouting()
            saveChordPadSettings()
        }
    }
    var chordMapping: ChordMapping = .defaultMapping {
        didSet {
            publishRouting()
            saveChordPadSettings()
        }
    }

    // MARK: - MIDI Learn Mode

    @Published var isLearningMode = false {
        didSet { publishRouting() }
    }
    @Published var isCCLearningMode = false {
        didSet { publishRouting() }
    }
    var onNoteLearn: ((Int, Int, String?) -> Void)?
    var onCCLearn: ((Int, Int, String?) -> Void)?

    // MARK: - MIDI CC Mappings

    /// Active CC mappings - loaded from session on startup
    @Published var midiMappings: [MIDICCMapping] = [] {
        didSet { publishRouting() }
    }

    /// New cross-platform bindings can fan one MIDI input out to multiple actions.
    @Published var controlBindings: [ControlBinding] = [] {
        didSet { publishRouting() }
    }
    var isControlBindingLearning: Bool { bindingLearnRequest != nil }
    @Published private var bindingLearnRequest: UUID? {
        didSet { publishRouting() }
    }
    private var onControlBindingInputLearned: ((ControlMIDIInput) -> Void)?
    private var controlToggleStates: [UUID: Bool] = [:]
    private var controlInputHighStates: [UUID: Bool] = [:]

    /// When set, the next CC received will be mapped to this target
    @Published var learningTarget: MIDILearnTarget? {
        didSet { publishRouting() }
    }

    /// Callback when a CC mapping is completed
    var onMappingLearned: ((MIDICCMapping) -> Void)?

    // MARK: - Preset Trigger MIDI Learn

    /// Active preset trigger mappings - loaded from session
    @Published var presetTriggerMappings: [PresetTriggerMapping] = [] {
        didSet { publishRouting() }
    }

    /// When set, the next PC/CC/Note will be mapped to trigger this preset
    @Published var presetTriggerLearnTarget: PresetTriggerLearnTarget? {
        didSet { publishRouting() }
    }

    /// Callback when preset trigger mapping is learned
    var onPresetTriggerLearned: ((PresetTriggerMapping) -> Void)?

    // MARK: - Song Trigger MIDI Learn

    /// Active song trigger mappings - loaded from session
    @Published var songTriggerMappings: [SongTriggerMapping] = [] {
        didSet { publishRouting() }
    }

    /// When set, the next PC/CC/Note will be mapped to trigger this song/section
    @Published var songTriggerLearnTarget: SongTriggerLearnTarget? {
        didSet { publishRouting() }
    }

    /// Callback when song trigger mapping is learned
    var onSongTriggerLearned: ((SongTriggerMapping) -> Void)?
    // Sheet edits stay local until the user saves. Live Learn still commits immediately.
    private var captureSongTrigger: ((SongTriggerMapping) -> Void)?

    /// Callback to select a song/section when triggered by MIDI
    var onSongTriggerFired: ((UUID, Int?) -> Void)?

    // MARK: - MIDI Freeze/Hold

    /// Mirrors the state the MIDI thread acts on
    @Published private(set) var isFreezeActive = false
    @Published var freezeMode: FreezeMode = .sustain {
        didSet { publishRouting() }
    }

    // Freeze trigger mapping (learnable)
    var freezeTriggerCC: Int? = 64 {  // Default: sustain pedal (CC 64)
        didSet { publishRouting() }
    }
    var freezeTriggerChannel: Int? = nil {  // nil = any channel
        didSet { publishRouting() }
    }
    var freezeTriggerSourceName: String? = nil {  // nil = any source
        didSet { publishRouting() }
    }
    @Published var isFreezeLearnMode = false {
        didSet { publishRouting() }
    }
    var onFreezeLearn: ((Int, Int, String?) -> Void)?  // (cc, channel, sourceName)

    // MARK: - Control Callbacks

    var onSongTrigger: ((Int, Int, String?) -> Void)?
    var onFaderControl: ((Int, Int, Int, String?) -> Void)?

    // iOS remote control callback - triggered when iOS sends preset change
    var onRemotePresetChange: ((Int) -> Void)?

    // MARK: - CoreMIDI

    private var midiClient: MIDIClientRef = 0
    private var inputPort: MIDIPortRef = 0
    private var outputPort: MIDIPortRef = 0

    // MARK: - MIDI Output Settings

    @Published private(set) var availableDestinations: [MacMIDIDestinationInfo] = []
    @Published private(set) var selectedDestinationEndpoint: MIDIEndpointRef? {
        didSet {
            if selectedDestinationEndpoint != oldValue { resetTempoTracking() }
        }
    }
    @Published private var savedDestinationName: String?

    enum Destination: Hashable {
        case none
        case offline(String)
        case port(MIDIEndpointRef)
    }

    var destination: Destination {
        get {
            if let selectedDestinationEndpoint { return .port(selectedDestinationEndpoint) }
            if let savedDestinationName { return .offline(savedDestinationName) }
            return .none
        }
        set {
            switch newValue {
            case .none:
                selectedDestinationEndpoint = nil
                savedDestinationName = nil
            case .port(let endpoint):
                guard let target = availableDestinations.first(where: { $0.endpoint == endpoint }) else { return }
                selectedDestinationEndpoint = endpoint
                savedDestinationName = target.name
            case .offline: return
            }
            saveOutputSettings()
        }
    }

    @Published var externalMIDIChannel: Int = 1 {
        didSet { saveOutputSettings() }
    }

    /// Network MIDI for iOS remote - enabled by default for seamless connection
    @Published var isNetworkSessionEnabled: Bool = true {
        didSet {
            configureNetworkSession()
            saveOutputSettings()
        }
    }

    var networkSessionName: String {
        MIDINetworkSession.default().localName
    }

    // MARK: - External Tempo Sync

    @Published var isExternalTempoSyncEnabled: Bool = false {
        didSet { saveOutputSettings() }
    }
    @Published var tapTempoCC: Int = 64 {
        didSet { saveOutputSettings() }
    }

    @Published var currentBPM: Int = 90

    // MARK: - Helix Integration

    /// Detected Helix device info (nil if not connected)
    @Published private(set) var detectedHelix: MacMIDIDestinationInfo?

    /// Auto-connect to detected Helix
    @Published var autoConnectHelix: Bool = true {
        didSet { saveOutputSettings() }
    }

    // MARK: - External Preset Trigger (MIDI controller → preset change)

    /// Enable external MIDI controller preset selection
    @Published var isExternalPresetTriggerEnabled: Bool = false {
        didSet {
            publishRouting()
            saveOutputSettings()
        }
    }

    /// MIDI channel to listen for preset triggers (1-16, channel 16 reserved for iOS remote)
    @Published var externalPresetTriggerChannel: Int = 1 {
        didSet {
            publishRouting()
            saveOutputSettings()
        }
    }

    /// Optional MIDI source filter for preset triggers (nil = any source)
    @Published var externalPresetTriggerSource: String? = nil {
        didSet {
            publishRouting()
            saveOutputSettings()
        }
    }

    /// Callback when external MIDI controller triggers a preset change
    var onExternalPresetTrigger: ((Int) -> Void)?

    // MARK: - Persistence Keys

    private let chordPadChannelKey = "mac.chordPadChannel"
    private let chordPadSourceNameKey = "mac.chordPadSourceName"
    private let chordMappingKey = "mac.chordMapping"
    private let selectedDestinationKey = "mac.midiOutputDestination"
    private let externalMIDIChannelKey = "mac.externalMIDIChannel"
    private let networkSessionEnabledKey = "mac.midiNetworkSessionEnabled"
    private let externalTempoSyncEnabledKey = "mac.externalTempoSyncEnabled"
    private let tapTempoCCKey = "mac.tapTempoCC"
    private let externalPresetTriggerEnabledKey = "mac.externalPresetTriggerEnabled"
    private let externalPresetTriggerChannelKey = "mac.externalPresetTriggerChannel"
    private let externalPresetTriggerSourceKey = "mac.externalPresetTriggerSource"
    private let autoConnectHelixKey = "mac.autoConnectHelix"

    private var lastSentTempo: Int?

    /// State shared between the main thread and CoreMIDI's thread. The lock is only ever
    /// held to swap a value or to update the ledger and hand notes to the instruments. The
    /// main thread does no UI, session or file work while holding it.
    private struct SharedState {
        var routing = MIDIRouting()
        var sourceNames: [MIDIEndpointRef: String] = [:]
        var connectedSourceNames: Set<String> = []
        var ledger = NoteLedger()
        var isFreezeActive = false
    }

    private let shared = OSAllocatedUnfairLock(uncheckedState: SharedState())

    /// Keyboard zones by channel id, kept from the session for the routing snapshot
    private var keyboardZones: [UUID: [KeyboardZone]] = [:]
    private var sessionObserver: AnyCancellable?

    private let defaults: UserDefaults
    private let connectsHardware: Bool
    private var isLoadingSettings = false

    // MARK: - Audio Engine Reference

    private weak var audioEngine: MacAudioEngine?
    private weak var sessionStore: MacSessionStore?

    // MARK: - Initialization

    /// - Parameter connectsHardware: False keeps CoreMIDI and Network MIDI untouched, for tests
    init(defaults: UserDefaults = .standard, connectsHardware: Bool = true) {
        self.defaults = defaults
        self.connectsHardware = connectsHardware

        // Applying a loaded value must not write back the settings not yet read
        isLoadingSettings = true
        loadChordPadSettings()
        loadOutputSettings()
        isLoadingSettings = false

        publishRouting()
        if connectsHardware {
            configureNetworkSession()
            setupMIDI()
        }
    }

    deinit {
        teardownMIDI()
    }

    func setAudioEngine(_ engine: MacAudioEngine) {
        self.audioEngine = engine
        engine.onRoutingChanged = { [weak self] in self?.publishRouting() }
        engine.onPanic = { [weak self] in self?.resetNotes() }
        publishRouting()
    }

    func setSessionStore(_ store: MacSessionStore) {
        self.sessionStore = store
        loadMappings(from: store.currentSession)

        sessionObserver = store.$currentSession
            .map { session in
                Dictionary(
                    session.channels.filter { !$0.keyboardZones.isEmpty }.map { ($0.id, $0.keyboardZones) },
                    uniquingKeysWith: { first, _ in first }
                )
            }
            .removeDuplicates()
            .sink { [weak self] zones in
                self?.keyboardZones = zones
                self?.publishRouting()
            }
    }

    // MARK: - Routing Snapshot

    /// Rebuild what the MIDI thread sees. Main thread only.
    private func publishRouting() {
        var routing = MIDIRouting()
        routing.channels = (audioEngine?.channelStrips ?? []).map { strip in
            MIDIRouting.Channel(
                strip: strip,
                midiChannel: strip.midiChannel,
                sourceName: strip.midiSourceName,
                hasInstrument: strip.instrumentInfo != nil,
                isScaleFiltered: strip.scaleFilterEnabled,
                isChordPadTarget: strip.isChordPadTarget,
                zones: keyboardZones[strip.id] ?? []
            )
        }
        routing.rootNote = currentRootNote
        routing.scaleType = currentScaleType
        routing.filterMode = filterMode
        routing.isScaleFilterEnabled = isScaleFilterEnabled
        routing.chordPadChannel = chordPadChannel
        routing.chordPadSourceName = chordPadSourceName
        routing.chordMapping = chordMapping
        routing.isLearningMode = isLearningMode
        routing.isCCLearningMode = isCCLearningMode
        routing.bindingLearnRequest = bindingLearnRequest
        routing.isFreezeLearnMode = isFreezeLearnMode
        routing.learningTarget = learningTarget
        routing.presetTriggerLearnTarget = presetTriggerLearnTarget
        routing.songTriggerLearnTarget = songTriggerLearnTarget
        routing.midiMappings = midiMappings
        routing.controlBindings = controlBindings
        routing.presetTriggerMappings = presetTriggerMappings
        routing.songTriggerMappings = songTriggerMappings
        routing.freezeMode = freezeMode
        routing.freezeTriggerCC = freezeTriggerCC
        routing.freezeTriggerChannel = freezeTriggerChannel
        routing.freezeTriggerSourceName = freezeTriggerSourceName
        routing.isExternalPresetTriggerEnabled = isExternalPresetTriggerEnabled
        routing.externalPresetTriggerChannel = externalPresetTriggerChannel
        routing.externalPresetTriggerSource = externalPresetTriggerSource

        let newRouting = routing
        shared.withLockUnchecked { $0.routing = newRouting }
    }

    private var routing: MIDIRouting {
        shared.withLockUnchecked { $0.routing }
    }

    func startControlBindingLearn(_ completion: @escaping (ControlMIDIInput) -> Void) {
        guard isAvailable else { return }
        cancelPendingLearn()
        onControlBindingInputLearned = completion
        bindingLearnRequest = UUID()
    }

    func cancelControlBindingLearn() {
        bindingLearnRequest = nil
        onControlBindingInputLearned = nil
    }

    func upsertControlBinding(_ binding: ControlBinding) {
        if let index = controlBindings.firstIndex(where: { $0.id == binding.id }) {
            controlBindings[index] = binding
        } else {
            controlBindings.append(binding)
        }
        sessionStore?.upsertControlBinding(binding)
    }

    func removeControlBinding(id: UUID) {
        controlBindings.removeAll { $0.id == id }
        sessionStore?.removeControlBinding(id: id)
    }

    // MARK: - Persistence

    private func loadChordPadSettings() {
        if defaults.object(forKey: chordPadChannelKey) != nil {
            chordPadChannel = defaults.integer(forKey: chordPadChannelKey)
        }

        chordPadSourceName = defaults.string(forKey: chordPadSourceNameKey)

        if let data = defaults.data(forKey: chordMappingKey),
           let mapping = try? JSONDecoder().decode(ChordMapping.self, from: data) {
            chordMapping = mapping
        }
    }

    private func saveChordPadSettings() {
        guard !isLoadingSettings else { return }

        defaults.set(chordPadChannel, forKey: chordPadChannelKey)
        defaults.set(chordPadSourceName, forKey: chordPadSourceNameKey)

        if let data = try? JSONEncoder().encode(chordMapping) {
            defaults.set(data, forKey: chordMappingKey)
        }
    }

    private func loadOutputSettings() {
        // Network MIDI: default to true (enabled) for seamless iOS remote connection
        // Only disable if user explicitly turned it off
        if defaults.object(forKey: networkSessionEnabledKey) != nil {
            isNetworkSessionEnabled = defaults.bool(forKey: networkSessionEnabledKey)
        } else {
            // First launch: auto-enable network MIDI
            isNetworkSessionEnabled = true
        }

        if defaults.object(forKey: externalMIDIChannelKey) != nil {
            externalMIDIChannel = defaults.integer(forKey: externalMIDIChannelKey)
        }

        isExternalTempoSyncEnabled = defaults.bool(forKey: externalTempoSyncEnabledKey)
        if defaults.object(forKey: tapTempoCCKey) != nil {
            tapTempoCC = defaults.integer(forKey: tapTempoCCKey)
        }

        // External preset trigger settings
        isExternalPresetTriggerEnabled = defaults.bool(forKey: externalPresetTriggerEnabledKey)
        if defaults.object(forKey: externalPresetTriggerChannelKey) != nil {
            externalPresetTriggerChannel = defaults.integer(forKey: externalPresetTriggerChannelKey)
        }
        externalPresetTriggerSource = defaults.string(forKey: externalPresetTriggerSourceKey)

        // Helix auto-connect (default true)
        if defaults.object(forKey: autoConnectHelixKey) != nil {
            autoConnectHelix = defaults.bool(forKey: autoConnectHelixKey)
        }

        savedDestinationName = defaults.string(forKey: selectedDestinationKey)
    }

    private func saveOutputSettings() {
        guard !isLoadingSettings else { return }

        defaults.set(externalMIDIChannel, forKey: externalMIDIChannelKey)
        defaults.set(isNetworkSessionEnabled, forKey: networkSessionEnabledKey)
        defaults.set(isExternalTempoSyncEnabled, forKey: externalTempoSyncEnabledKey)
        defaults.set(tapTempoCC, forKey: tapTempoCCKey)

        // External preset trigger settings
        defaults.set(isExternalPresetTriggerEnabled, forKey: externalPresetTriggerEnabledKey)
        defaults.set(externalPresetTriggerChannel, forKey: externalPresetTriggerChannelKey)
        defaults.set(externalPresetTriggerSource, forKey: externalPresetTriggerSourceKey)

        // Helix auto-connect
        defaults.set(autoConnectHelix, forKey: autoConnectHelixKey)

        defaults.set(savedDestinationName, forKey: selectedDestinationKey)
    }

    // MARK: - MIDI Setup

    /// A failed service is different from an empty device list. Rescanning
    /// cannot create the missing MIDI client or its input and output ports.
    func checkStartup(_ status: OSStatus) -> Bool {
        guard status != noErr else { return true }
        startupFailure = status
        return false
    }

    private func setupMIDI() {
        var status: OSStatus

        status = MIDIClientCreateWithBlock("Keyframe Mac" as CFString, &midiClient) { [weak self] notification in
            self?.handleMIDINotification(notification)
        }

        guard checkStartup(status) else {
            print("MacMIDIEngine: Failed to create client: \(status)")
            return
        }

        status = MIDIInputPortCreateWithProtocol(
            midiClient,
            "Input" as CFString,
            ._1_0,
            &inputPort
        ) { [weak self] eventList, srcConnRefCon in
            var sourceName: String? = nil
            if let refCon = srcConnRefCon {
                let endpoint = MIDIEndpointRef(truncatingIfNeeded: UInt(bitPattern: refCon))
                sourceName = self?.shared.withLockUnchecked { $0.sourceNames[endpoint] }
            }
            self?.handleMIDIEventList(eventList, sourceName: sourceName)
        }

        guard checkStartup(status) else {
            print("MacMIDIEngine: Failed to create input port: \(status)")
            return
        }

        status = MIDIOutputPortCreate(
            midiClient,
            "Output" as CFString,
            &outputPort
        )

        guard checkStartup(status) else {
            print("MacMIDIEngine: Failed to create output port: \(status)")
            return
        }

        isInitialized = true
        connectToAllSources()
        refreshDestinations()

        print("MacMIDIEngine: Initialized successfully")
    }

    private func teardownMIDI() {
        if inputPort != 0 { MIDIPortDispose(inputPort) }
        if outputPort != 0 { MIDIPortDispose(outputPort) }
        if midiClient != 0 { MIDIClientDispose(midiClient) }
    }

    // MARK: - Network MIDI

    private func configureNetworkSession() {
        guard connectsHardware, !isLoadingSettings else { return }

        let networkSession = MIDINetworkSession.default()

        networkSession.isEnabled = isNetworkSessionEnabled
        networkSession.connectionPolicy = isNetworkSessionEnabled ? .anyone : .noOne

        if isNetworkSessionEnabled {
            print("MacMIDIEngine: Network MIDI session '\(networkSession.localName)' enabled")
        }

        refreshDestinations()
    }

    // MARK: - Notifications

    private func handleMIDINotification(_ notification: UnsafePointer<MIDINotification>) {
        if notification.pointee.messageID == .msgSetupChanged {
            DispatchQueue.main.async { [weak self] in
                self?.connectToAllSources()
                self?.refreshDestinations()
            }
        }
    }

    // MARK: - Source Management

    func connectToAllSources() {
        guard isInitialized else { return }

        // Built aside and swapped in whole, so a note arriving meanwhile keeps its source
        let endpoints = (0..<MIDIGetNumberOfSources()).map { index in
            let source = MIDIGetSource(index)
            return (source: source, name: getEndpointName(source) ?? "Unknown")
        }
        shared.withLockUnchecked { state in
            state.sourceNames = Dictionary(endpoints.map { ($0.source, $0.name) }, uniquingKeysWith: { first, _ in first })
        }

        var sources: [MacMIDISourceInfo] = []
        for (source, name) in endpoints {
            let refCon = UnsafeMutableRawPointer(bitPattern: Int(source))
            let status = MIDIPortConnectSource(inputPort, source, refCon)

            if status == noErr {
                let info = MacMIDISourceInfo(endpoint: source, name: name, isConnected: true)
                sources.append(info)
                print("MacMIDIEngine: Connected to '\(name)'")
            }
        }

        setConnectedSources(sources)
    }

    func setConnectedSources(_ sources: [MacMIDISourceInfo]) {
        shared.withLockUnchecked { $0.connectedSourceNames = Set(sources.map(\.name)) }
        DispatchQueue.main.async { [weak self] in
            self?.connectedSources = sources
        }
    }

    /// A channel's saved source is not connected (unplugged, or renamed by macOS).
    /// Until it returns, the channel can be played from any source.
    func isSourceMissing(_ sourceName: String?) -> Bool {
        guard let sourceName else { return false }
        return !connectedSources.contains { $0.name == sourceName }
    }

    func refreshDestinations() {
        guard isInitialized else { return }
        let destinations = (0..<MIDIGetNumberOfDestinations()).map { index in
            let endpoint = MIDIGetDestination(index)
            return MacMIDIDestinationInfo(endpoint: endpoint, name: getEndpointName(endpoint) ?? "Unknown")
        }
        DispatchQueue.main.async { [weak self] in
            self?.setAvailableDestinations(destinations)
        }
    }

    /// A disconnected port must stop receiving messages without erasing its
    /// name. The same endpoint number can later belong to another device.
    func setAvailableDestinations(_ destinations: [MacMIDIDestinationInfo]) {
        availableDestinations = destinations
        detectedHelix = destinations.last {
            let name = $0.name.lowercased()
            return name.contains("helix") || name.contains("hx stomp") || name.contains("hx effects")
        }
        if let savedDestinationName {
            let matches = destinations.filter { $0.name == savedDestinationName }
            if !matches.contains(where: { $0.endpoint == selectedDestinationEndpoint }) {
                selectedDestinationEndpoint = matches.first?.endpoint
            }
        } else if autoConnectHelix, let detectedHelix {
            destination = .port(detectedHelix.endpoint)
        }
    }

    /// Manually connect to detected Helix
    func connectToHelix() {
        guard let helix = detectedHelix else {
            print("MacMIDIEngine: No Helix detected")
            return
        }
        destination = .port(helix.endpoint)
        print("MacMIDIEngine: Connected to Helix '\(helix.name)'")
    }

    /// Check if currently connected to Helix
    var isConnectedToHelix: Bool {
        guard let helix = detectedHelix,
              let selected = selectedDestinationEndpoint else { return false }
        return helix.endpoint == selected
    }

    private func getEndpointName(_ endpoint: MIDIEndpointRef) -> String? {
        var name: Unmanaged<CFString>?
        let status = MIDIObjectGetStringProperty(endpoint, kMIDIPropertyName, &name)

        if status == noErr, let name = name {
            return name.takeRetainedValue() as String
        }
        return nil
    }

    // MARK: - External MIDI Output

    func sendExternalMIDIMessages(_ messages: [ExternalMIDIMessage]) {
        guard let destination = selectedDestinationEndpoint else { return }
        guard outputPort != 0 else { return }

        for message in messages {
            sendMIDIMessage(message, to: destination)
        }
    }

    private func sendMIDIMessage(_ message: ExternalMIDIMessage, to destination: MIDIEndpointRef) {
        let channel = UInt8(externalMIDIChannel - 1)

        let midiBytes: [UInt8]
        switch message.type {
        case .noteOn:
            midiBytes = [0x90 | channel, UInt8(message.data1), UInt8(message.data2)]
        case .noteOff:
            midiBytes = [0x80 | channel, UInt8(message.data1), UInt8(message.data2)]
        case .controlChange:
            midiBytes = [0xB0 | channel, UInt8(message.data1), UInt8(message.data2)]
        case .programChange:
            midiBytes = [0xC0 | channel, UInt8(message.data1)]
        }

        var packetList = MIDIPacketList()
        var packet = MIDIPacketListInit(&packetList)
        packet = MIDIPacketListAdd(&packetList, 1024, packet, 0, midiBytes.count, midiBytes)

        MIDISend(outputPort, destination, &packetList)
    }

    func sendTapTempo(bpm: Int) {
        guard isExternalTempoSyncEnabled else { return }
        guard let destination = selectedDestinationEndpoint else { return }
        guard outputPort != 0 else { return }

        if let lastTempo = lastSentTempo, lastTempo == bpm { return }
        lastSentTempo = bpm

        let channel = UInt8(externalMIDIChannel - 1)
        let ccNumber = UInt8(tapTempoCC)
        let midiBytes: [UInt8] = [0xB0 | channel, ccNumber, 127]

        let intervalSeconds = 60.0 / Double(bpm)
        let intervalHostTime = secondsToHostTime(intervalSeconds)
        let now = mach_absolute_time()

        let numTaps = 8
        let bufferSize = 1024
        let packetListPtr = UnsafeMutableRawPointer.allocate(byteCount: bufferSize, alignment: 4)
            .assumingMemoryBound(to: MIDIPacketList.self)
        defer { packetListPtr.deallocate() }

        var packet = MIDIPacketListInit(packetListPtr)

        for i in 0..<numTaps {
            let timestamp = now + intervalHostTime * UInt64(i)
            packet = MIDIPacketListAdd(packetListPtr, bufferSize, packet, timestamp, midiBytes.count, midiBytes)
        }

        MIDISend(outputPort, destination, packetListPtr)
        print("MacMIDIEngine: Sent tap tempo at \(bpm) BPM")
    }

    func resetTempoTracking() {
        lastSentTempo = nil
    }

    private func secondsToHostTime(_ seconds: Double) -> UInt64 {
        var timebaseInfo = mach_timebase_info_data_t()
        mach_timebase_info(&timebaseInfo)
        let nanoseconds = seconds * 1_000_000_000
        return UInt64(nanoseconds * Double(timebaseInfo.denom) / Double(timebaseInfo.numer))
    }

    // MARK: - MIDI Event Processing

    func handleMIDIEventList(_ eventList: UnsafePointer<MIDIEventList>, sourceName: String?) {
        let numPackets = Int(eventList.pointee.numPackets)
        guard numPackets > 0 else { return }

        let wordsOffset = MemoryLayout<MIDIEventPacket>.offset(of: \.words)!
        var packet = UnsafeRawPointer(eventList)
            .advanced(by: MemoryLayout<MIDIEventList>.offset(of: \.packet)!)
            .assumingMemoryBound(to: MIDIEventPacket.self)

        for _ in 0..<numPackets {
            // Read the words in place: a packet is only as long as its word count says
            let words = UnsafeBufferPointer(
                start: UnsafeRawPointer(packet).advanced(by: wordsOffset).assumingMemoryBound(to: UInt32.self),
                count: min(Int(packet.pointee.wordCount), 64)
            )
            Self.forEachChannelVoiceMessage(in: words) { word in
                handleChannelVoiceMessage(word, sourceName: sourceName)
            }
            packet = UnsafePointer(MIDIEventPacketNext(packet))
        }

        // Throttle lastActivity updates to max 10Hz to reduce main thread load
        let now = Date()
        if now.timeIntervalSince(lastActivityUpdateTime) > 0.1 {
            lastActivityUpdateTime = now
            DispatchQueue.main.async { [weak self] in
                self?.lastActivity = now
            }
        }
    }

    /// Length in 32-bit words of each Universal MIDI Packet message type
    private static let wordsPerMessageType = [1, 1, 1, 2, 2, 4, 1, 1, 2, 2, 2, 3, 3, 4, 4, 4]

    /// Walk a packet message by message, passing on MIDI 1.0 Channel Voice messages (type 0x2)
    static func forEachChannelVoiceMessage(in words: UnsafeBufferPointer<UInt32>, _ body: (UInt32) -> Void) {
        var index = 0
        while index < words.count {
            let messageType = Int(words[index] >> 28)  // Upper nibble = UMP message type
            if messageType == 0x2 {
                body(words[index])
            }
            index += wordsPerMessageType[messageType]
        }
    }

    private func handleChannelVoiceMessage(_ word: UInt32, sourceName: String?) {
        let status = UInt8((word >> 16) & 0xFF)
        let data1 = UInt8((word >> 8) & 0x7F)
        let data2 = UInt8(word & 0x7F)
        let channel = status & 0x0F

        switch status & 0xF0 {
        case 0x90:
            if data2 > 0 {
                processNoteOn(note: data1, velocity: data2, channel: channel, sourceName: sourceName)
            } else {
                processNoteOff(note: data1, channel: channel, sourceName: sourceName)
            }
        case 0x80:
            processNoteOff(note: data1, channel: channel, sourceName: sourceName)
        case 0xB0:
            processCC(cc: data1, value: data2, channel: channel, sourceName: sourceName)
        case 0xC0:
            processProgramChange(program: data1, channel: channel, sourceName: sourceName)
        case 0xE0:
            processPitchBend(lsb: data1, msb: data2, channel: channel, sourceName: sourceName)
        default:
            break
        }
    }

    // MARK: - Note Processing

    /// The channels an event plays
    private func targets(in routing: MIDIRouting, sourceName: String?, midiChannel: Int) -> [MIDIRouting.Channel] {
        let onChannel = routing.channels.filter { $0.midiChannel == 0 || $0.midiChannel == midiChannel }

        let matches = onChannel.filter { $0.sourceName == nil || $0.sourceName == sourceName }
        if !matches.isEmpty { return matches }

        // Fallback: a renamed device no longer matches the saved source, which would silently
        // drop everything it plays. Only for channels whose own source is not connected - an
        // unrelated keyboard must not play an instrument reserved for one that is.
        let connected = shared.withLockUnchecked { $0.connectedSourceNames }
        return onChannel.filter { channel in
            guard let savedSource = channel.sourceName else { return false }
            return channel.hasInstrument && !connected.contains(savedSource)
        }
    }

    /// Update the ledger and send in one step, so a release on another thread can never fall
    /// between a note being recorded and being played.
    private func play(
        _ input: NoteLedger.Input,
        notes: [(strip: MacChannelStrip, note: UInt8, velocity: UInt8)]
    ) {
        shared.withLockUnchecked { state in
            let outputs = notes.map { NoteLedger.Output(channelId: $0.strip.id, note: $0.note) }
            Self.sendNoteOffs(state.ledger.noteOn(input, outputs: outputs), routing: state.routing)
            for (strip, note, velocity) in notes {
                strip.sendMIDI(noteOn: note, velocity: velocity)
            }
        }
    }

    private static func sendNoteOffs(_ outputs: [NoteLedger.Output], routing: MIDIRouting) {
        for output in outputs {
            routing.channels.first { $0.strip.id == output.channelId }?.strip.sendMIDI(noteOff: output.note)
        }
    }

    private func processNoteOn(note: UInt8, velocity: UInt8, channel: UInt8, sourceName: String?) {
        let midiChannel = Int(channel) + 1
        let routing = self.routing

        if let request = routing.bindingLearnRequest {
            let input = ControlMIDIInput(messageType: .noteOn, number: Int(note), channel: midiChannel, sourceName: sourceName)
            finishControlBindingLearn(input, request: request)
            return
        }

        if applyControlBindings(
            routing.controlBindings,
            messageType: .noteOn,
            number: Int(note),
            rawValue: Int(velocity),
            channel: midiChannel,
            sourceName: sourceName,
            isRelease: false
        ) {
            return
        }

        // Preset trigger learn mode - capture Note On
        if let target = routing.presetTriggerLearnTarget {
            completePresetTriggerLearn(type: .noteOn, channel: midiChannel, data1: Int(note), data2: Int(velocity), sourceName: sourceName, target: target)
            return
        }

        // Song trigger learn mode - capture Note On
        if let target = routing.songTriggerLearnTarget {
            completeSongTriggerLearn(type: .noteOn, channel: midiChannel, data1: Int(note), data2: Int(velocity), sourceName: sourceName, target: target)
            return
        }

        // Triggers come before routing: a note that switches sections must not also play
        if checkPresetTriggers(routing.presetTriggerMappings, type: .noteOn, channel: midiChannel, data1: Int(note), data2: Int(velocity), sourceName: sourceName) {
            return
        }
        if checkSongTriggers(routing.songTriggerMappings, type: .noteOn, channel: midiChannel, data1: Int(note), data2: Int(velocity), sourceName: sourceName) {
            return
        }

        if routing.isLearningMode {
            DispatchQueue.main.async { [weak self] in
                self?.onNoteLearn?(Int(note), midiChannel, sourceName)
            }
            return
        }

        let input = NoteLedger.Input(sourceName: sourceName, channel: channel, note: note)

        // ChordPad processing
        if let chordPadSource = routing.chordPadSourceName,
           chordPadSource == sourceName,
           midiChannel == routing.chordPadChannel,
           routing.chordMapping.buttonMap[Int(note)] != nil {
            processChordTrigger(input, velocity: velocity, routing: routing)
            return
        }

        var notes: [(strip: MacChannelStrip, note: UInt8, velocity: UInt8)] = []
        for target in targets(in: routing, sourceName: sourceName, midiChannel: midiChannel) {
            for (zoneNote, zoneVelocity) in Self.applyKeyboardZones(target.zones, note: note, velocity: velocity) {
                // Apply scale filter
                let played = target.isScaleFiltered && routing.isScaleFilterEnabled
                    ? Self.applyScaleFilter(note: zoneNote, routing: routing)
                    : zoneNote
                if let played {
                    notes.append((target.strip, played, zoneVelocity))
                }
            }
        }
        play(input, notes: notes)

        // Defer non-critical work (throttled to reduce main thread load)
        let now = Date()
        if now.timeIntervalSince(lastMessageUpdateTime) > 0.1 {
            lastMessageUpdateTime = now
            DispatchQueue.main.async { [weak self] in
                self?.onSongTrigger?(Int(note), midiChannel, sourceName)
                self?.lastReceivedMessage = "\(sourceName ?? "?"): Note \(note) vel \(velocity) ch \(channel + 1)"
            }
        }
    }

    /// The notes and velocities a key plays through a channel's keyboard zones
    private static func applyKeyboardZones(_ zones: [KeyboardZone], note: UInt8, velocity: UInt8) -> [(note: UInt8, velocity: UInt8)] {
        // If no zones configured, pass through unchanged (full range)
        guard !zones.isEmpty else { return [(note, velocity)] }

        return zones.compactMap { zone in
            zone.transform(note: Int(note), velocity: Int(velocity)).map { (UInt8($0.note), UInt8($0.velocity)) }
        }
    }

    private func processNoteOff(note: UInt8, channel: UInt8, sourceName: String?) {
        _ = applyControlBindings(
            routing.controlBindings,
            messageType: .noteOn,
            number: Int(note),
            rawValue: 0,
            channel: Int(channel) + 1,
            sourceName: sourceName,
            isRelease: true
        )

        // Always release what the note-on played. If a binding or trigger consumed the
        // note-on there is nothing recorded, and this does nothing.
        let input = NoteLedger.Input(sourceName: sourceName, channel: channel, note: note)
        shared.withLockUnchecked { state in
            let released = state.ledger.noteOff(input, isFrozen: state.isFreezeActive)
            Self.sendNoteOffs(released, routing: state.routing)
        }
    }

    private func processCC(cc: UInt8, value: UInt8, channel: UInt8, sourceName: String?) {
        let midiChannel = Int(channel) + 1
        let routing = self.routing

        if let request = routing.bindingLearnRequest {
            let input = ControlMIDIInput(messageType: .controlChange, number: Int(cc), channel: midiChannel, sourceName: sourceName)
            finishControlBindingLearn(input, request: request)
            return
        }

        if applyControlBindings(
            routing.controlBindings,
            messageType: .controlChange,
            number: Int(cc),
            rawValue: Int(value),
            channel: midiChannel,
            sourceName: sourceName,
            isRelease: false
        ) {
            updateLastMessage("\(sourceName ?? "?"): CC \(cc) = \(value) ch \(channel + 1) [control]")
            return
        }

        // Preset trigger learn mode - capture CC for preset triggering
        if let target = routing.presetTriggerLearnTarget {
            completePresetTriggerLearn(type: .controlChange, channel: midiChannel, data1: Int(cc), data2: Int(value), sourceName: sourceName, target: target)
            return
        }

        // Song trigger learn mode - capture CC for song triggering
        if let target = routing.songTriggerLearnTarget {
            completeSongTriggerLearn(type: .controlChange, channel: midiChannel, data1: Int(cc), data2: Int(value), sourceName: sourceName, target: target)
            return
        }

        // Check for preset trigger mappings (CC-based triggers)
        if checkPresetTriggers(routing.presetTriggerMappings, type: .controlChange, channel: midiChannel, data1: Int(cc), data2: Int(value), sourceName: sourceName) {
            return
        }

        // Check for song trigger mappings (CC-based triggers)
        if checkSongTriggers(routing.songTriggerMappings, type: .controlChange, channel: midiChannel, data1: Int(cc), data2: Int(value), sourceName: sourceName) {
            return
        }

        // Freeze Learn mode - intercept CC for freeze trigger assignment
        if routing.isFreezeLearnMode {
            DispatchQueue.main.async { [weak self] in
                self?.onFreezeLearn?(Int(cc), midiChannel, sourceName)
                self?.isFreezeLearnMode = false
            }
            return
        }

        // Check for freeze trigger CC
        if let triggerCC = routing.freezeTriggerCC, Int(cc) == triggerCC {
            let channelMatch = routing.freezeTriggerChannel == nil || routing.freezeTriggerChannel == midiChannel
            let sourceMatch = routing.freezeTriggerSourceName == nil || routing.freezeTriggerSourceName == sourceName

            if channelMatch && sourceMatch {
                handleFreezeTrigger(value: value, mode: routing.freezeMode)
                return  // Don't pass freeze CC to instruments
            }
        }

        // MIDI Learn mode - capture CC for fader/pan mapping
        if let target = routing.learningTarget {
            completeMIDILearn(cc: Int(cc), channel: midiChannel, sourceName: sourceName, target: target)
            return
        }

        if routing.isCCLearningMode {
            DispatchQueue.main.async { [weak self] in
                self?.onCCLearn?(Int(cc), midiChannel, sourceName)
            }
            return
        }

        // Check for iOS remote control messages on channel 16
        if midiChannel == 16 {
            DispatchQueue.main.async { [weak self] in
                self?.handleRemoteControlCC(cc: Int(cc), value: Int(value))
            }
            return
        }

        // Check for learned MIDI mappings
        if applyMIDIMappings(routing.midiMappings, cc: Int(cc), value: Int(value), channel: midiChannel, sourceName: sourceName) {
            // Mapping was applied, don't pass through to channels
            updateLastMessage("\(sourceName ?? "?"): CC \(cc) = \(value) ch \(channel + 1) [mapped]")
            return
        }

        DispatchQueue.main.async { [weak self] in
            self?.onFaderControl?(Int(cc), Int(value), midiChannel, sourceName)
        }

        for target in targets(in: routing, sourceName: sourceName, midiChannel: midiChannel) {
            target.strip.sendMIDI(controlChange: cc, value: value)
        }

        updateLastMessage("\(sourceName ?? "?"): CC \(cc) = \(value) ch \(channel + 1)")
    }

    // MARK: - Unified Control Binding Execution

    private func applyControlBindings(
        _ controlBindings: [ControlBinding],
        messageType: ControlMIDIMessageType,
        number: Int,
        rawValue: Int,
        channel: Int,
        sourceName: String?,
        isRelease: Bool
    ) -> Bool {
        let bindings = controlBindings.filter { binding in
            binding.isEnabled &&
            binding.input.messageType == messageType &&
            binding.input.number == number &&
            (binding.input.channel == nil || binding.input.channel == channel) &&
            (binding.input.sourceName == nil || binding.input.sourceName == sourceName)
        }

        guard !bindings.isEmpty else { return false }

        for binding in bindings {
            guard let value = controlValue(for: binding, rawValue: rawValue, isRelease: isRelease) else { continue }
            DispatchQueue.main.async { [weak self] in
                guard let self, self.controlBindings.contains(binding) else { return }
                self.execute(binding.actions, normalizedValue: value)
            }
        }

        return bindings.contains(where: \.consumesEvent)
    }

    private func controlValue(for binding: ControlBinding, rawValue: Int, isRelease: Bool) -> Float? {
        switch binding.behavior {
        case .continuous:
            guard !isRelease else { return nil }
            return Float(min(max(rawValue, 0), 127)) / 127

        case .trigger:
            let threshold = binding.input.messageType == .controlChange ? 63 : 0
            guard !isRelease, rawValue > threshold else { return nil }
            return 1

        case .momentary:
            if binding.input.messageType == .controlChange {
                return rawValue > 63 ? 1 : 0
            }
            return isRelease ? 0 : 1

        case .toggle:
            guard !isRelease else { return nil }
            if binding.input.messageType == .controlChange {
                let isHigh = rawValue > 63
                let wasHigh = controlInputHighStates[binding.id, default: false]
                controlInputHighStates[binding.id] = isHigh
                guard isHigh && !wasHigh else { return nil }
            }
            let newValue = !controlToggleStates[binding.id, default: false]
            controlToggleStates[binding.id] = newValue
            return newValue ? 1 : 0
        }
    }

    private func execute(_ actions: [ControlAction], normalizedValue: Float) {
        guard let audioEngine, let sessionStore else { return }

        for action in actions {
            guard let channelIndex = sessionStore.currentSession.channels.firstIndex(where: { $0.id == action.channelId }),
                  let channel = audioEngine.channelStrips.first(where: { $0.id == action.channelId }) else { continue }

            // The slot a plugin occupies now, which only its id can tell
            let slotIndex = channel.effectSlots.firstIndex { $0.id == action.pluginId }
            let value = action.isInverted ? 1 - normalizedValue : normalizedValue

            switch action.kind {
            case .channelVolume:
                channel.volume = value
                sessionStore.currentSession.channels[channelIndex].volume = value

            case .channelMute:
                let muted = value >= 0.5
                channel.isMuted = muted
                sessionStore.currentSession.channels[channelIndex].isMuted = muted

            case .pluginParameter:
                guard let slotIndex else { continue }
                _ = channel.setEffectParameter(
                    at: slotIndex,
                    keyPath: action.parameterKeyPath,
                    fallbackAddress: action.parameterAddress,
                    normalizedValue: value,
                    outputMinimum: action.outputMinimum,
                    outputMaximum: action.outputMaximum
                )

            case .pluginEnabled:
                guard let slotIndex else { continue }
                // The strip reports the change, which stores it like any other mixer edit
                channel.setEffectBypassed(value < 0.5, at: slotIndex)

            case .pluginVisibility:
                guard let slotIndex else { continue }
                let windowManager = PluginWindowManager.shared
                if value >= 0.5 {
                    windowManager.openEffectEditor(for: channel, effectIndex: slotIndex, channelName: sessionStore.currentSession.channels[channelIndex].name)
                } else {
                    if let windowId = channel.effectWindowId(at: slotIndex) {
                        windowManager.hideWindow(id: windowId)
                    }
                }
            }
        }
    }

    // MARK: - MIDI Learn

    // Learning finishes on the main thread. The checks there also ignore further messages
    // that arrived before the learn mode was switched off.

    // Only one editor can own the next MIDI event, even across Mac windows.
    private func cancelPendingLearn() {
        if isControlBindingLearning { cancelControlBindingLearn() }
        if learningTarget != nil { cancelMIDILearn() }
        if presetTriggerLearnTarget != nil { cancelPresetTriggerLearn() }
        if songTriggerLearnTarget != nil { cancelSongTriggerLearn() }
    }

    private func finishControlBindingLearn(_ input: ControlMIDIInput, request: UUID) {
        DispatchQueue.main.async { [weak self] in
            guard let self, self.bindingLearnRequest == request else { return }
            let completion = self.onControlBindingInputLearned
            self.cancelControlBindingLearn()
            completion?(input)
        }
    }

    /// Start learning a MIDI CC for the specified target
    func startMIDILearn(for target: MIDILearnTarget) {
        guard isAvailable else { return }
        cancelPendingLearn()
        learningTarget = target
        print("MacMIDIEngine: Learning MIDI CC for '\(target.displayName)'")
    }

    /// Cancel MIDI learn mode
    func cancelMIDILearn() {
        learningTarget = nil
    }

    /// Complete MIDI learn by creating a mapping
    private func completeMIDILearn(cc: Int, channel: Int, sourceName: String?, target: MIDILearnTarget) {
        let mapping = MIDICCMapping(
            cc: cc,
            channel: channel,
            sourceName: sourceName,
            target: target.target,
            targetChannelId: target.channelId,
            targetPluginId: target.pluginId,
            targetParameterIndex: target.parameterIndex,
            displayName: target.displayName
        )

        DispatchQueue.main.async { [weak self] in
            guard let self, self.learningTarget == target else { return }
            self.learningTarget = nil

            // Learning a control again replaces what it did before
            self.midiMappings.removeAll {
                $0.cc == mapping.cc && $0.channel == mapping.channel && $0.sourceName == mapping.sourceName
            }
            self.midiMappings.append(mapping)
            self.sessionStore?.addMIDIMapping(mapping)
            self.onMappingLearned?(mapping)

            print("MacMIDIEngine: Learned CC \(cc) ch\(channel) → '\(target.displayName)'")
        }
    }

    /// Apply learned MIDI mappings to incoming CC
    /// Returns true if a mapping was found and applied
    private func applyMIDIMappings(_ midiMappings: [MIDICCMapping], cc: Int, value: Int, channel: Int, sourceName: String?) -> Bool {
        // Find matching mappings
        let matchingMappings = midiMappings.filter { mapping in
            mapping.cc == cc &&
            (mapping.channel == nil || mapping.channel == channel) &&
            (mapping.sourceName == nil || mapping.sourceName == sourceName)
        }

        guard !matchingMappings.isEmpty else { return false }

        DispatchQueue.main.async { [weak self] in
            guard let self, let audioEngine = self.audioEngine else { return }
            let normalizedValue = Float(value) / 127.0

            // The player may have removed this mapping or opened another show
            // while the message waited for the main queue.
            for mapping in matchingMappings where self.midiMappings.contains(mapping) {
                let strip = audioEngine.channelStrips.first { $0.id == mapping.targetChannelId }

                switch mapping.target {
                case .channelVolume:
                    strip?.volume = normalizedValue

                case .channelPan:
                    // Pan: 0 = left (-1), 64 = center (0), 127 = right (1)
                    strip?.pan = (normalizedValue * 2.0) - 1.0

                case .channelMute:
                    // Toggle on any non-zero value, or use threshold
                    strip?.isMuted = value > 63

                case .masterVolume:
                    audioEngine.masterVolume = normalizedValue

                case .pluginParameter:
                    // TODO: Implement plugin parameter control
                    // Requires access to AU parameters via AudioUnit API
                    break
                }
            }
        }

        return true
    }

    /// Load every mapping and trigger from a session (call when session changes)
    func loadMappings(from session: MacSession, removingChannel removed: UUID? = nil) {
        if let removed {
            if learningTarget?.channelId == removed { cancelMIDILearn() }
        } else {
            cancelPendingLearn()
        }
        midiMappings = session.midiMappings
        controlBindings = session.controlBindings ?? []
        presetTriggerMappings = session.presetTriggerMappings
        songTriggerMappings = session.songTriggerMappings
        print("MacMIDIEngine: Loaded \(midiMappings.count) legacy mappings, \(controlBindings.count) control bindings, \(presetTriggerMappings.count) preset triggers and \(songTriggerMappings.count) song triggers")
    }

    /// Remove a specific mapping
    func removeMapping(_ mapping: MIDICCMapping) {
        midiMappings.removeAll { $0.id == mapping.id }
        sessionStore?.removeMIDIMapping(mapping)
    }

    // MARK: - Preset Trigger MIDI Learn

    /// Start learning a MIDI trigger for the specified preset
    func startPresetTriggerLearn(forPresetIndex index: Int, presetName: String) {
        guard isAvailable else { return }
        cancelPendingLearn()
        presetTriggerLearnTarget = PresetTriggerLearnTarget(presetIndex: index, presetName: presetName)
        print("MacMIDIEngine: Learning preset trigger for '\(presetName)' (index \(index))")
    }

    /// Cancel preset trigger learn mode
    func cancelPresetTriggerLearn() {
        presetTriggerLearnTarget = nil
    }

    /// Complete preset trigger learning
    private func completePresetTriggerLearn(type: PresetTriggerType, channel: Int, data1: Int, data2: Int, sourceName: String?, target: PresetTriggerLearnTarget) {
        let mapping = PresetTriggerMapping(
            triggerType: type,
            channel: channel,
            sourceName: sourceName,
            data1: data1,
            data2Min: type == .programChange ? nil : 64,
            data2Max: type == .programChange ? nil : 127,
            presetIndex: target.presetIndex,
            displayName: target.presetName
        )

        DispatchQueue.main.async { [weak self] in
            guard let self, self.presetTriggerLearnTarget == target else { return }
            self.presetTriggerLearnTarget = nil

            self.presetTriggerMappings.removeAll {
                $0.triggerType == type && $0.data1 == data1 && $0.channel == channel && $0.sourceName == sourceName
            }
            self.presetTriggerMappings.append(mapping)
            self.sessionStore?.addPresetTriggerMapping(mapping)
            self.onPresetTriggerLearned?(mapping)

            print("MacMIDIEngine: Learned \(type.rawValue) \(data1) ch\(channel) → preset '\(target.presetName)'")
        }
    }

    /// Check for matching preset trigger and fire if found
    /// Returns true if a trigger was matched
    private func checkPresetTriggers(_ presetTriggerMappings: [PresetTriggerMapping], type: PresetTriggerType, channel: Int, data1: Int, data2: Int, sourceName: String?) -> Bool {
        guard let mapping = presetTriggerMappings.first(where: { $0.matches(type: type, channel: channel, data1: data1, data2: data2, sourceName: sourceName) }) else {
            return false
        }

        DispatchQueue.main.async { [weak self] in
            guard let self, self.presetTriggerMappings.contains(mapping) else { return }
            self.onExternalPresetTrigger?(mapping.presetIndex)
        }

        print("MacMIDIEngine: Preset trigger matched → index \(mapping.presetIndex)")
        return true
    }

    // MARK: - Song Trigger Learn

    /// Start learning a MIDI trigger for a song or section
    func startSongTriggerLearn(songId: UUID, songName: String, sectionIndex: Int? = nil, sectionName: String? = nil,
                               capture: ((SongTriggerMapping) -> Void)? = nil) {
        guard isAvailable else { return }
        cancelPendingLearn()
        captureSongTrigger = capture
        songTriggerLearnTarget = SongTriggerLearnTarget(
            songId: songId,
            songName: songName,
            sectionIndex: sectionIndex,
            sectionName: sectionName
        )
        let targetDesc = sectionName != nil ? "\(songName) / \(sectionName!)" : songName
        print("MacMIDIEngine: Learning song trigger for '\(targetDesc)'")
    }

    /// Cancel song trigger learn mode
    func cancelSongTriggerLearn() {
        captureSongTrigger = nil
        songTriggerLearnTarget = nil
    }

    /// Complete song trigger learning
    private func completeSongTriggerLearn(type: PresetTriggerType, channel: Int, data1: Int, data2: Int, sourceName: String?, target: SongTriggerLearnTarget) {
        let displayName = target.sectionName != nil
            ? "\(target.songName) / \(target.sectionName!)"
            : target.songName

        let mapping = SongTriggerMapping(
            triggerType: type,
            channel: channel,
            sourceName: sourceName,
            data1: data1,
            data2Min: type == .programChange ? nil : 64,
            data2Max: type == .programChange ? nil : 127,
            targetSongId: target.songId,
            targetSectionIndex: target.sectionIndex,
            displayName: displayName
        )

        DispatchQueue.main.async { [weak self] in
            guard let self, self.songTriggerLearnTarget == target else { return }
            let capture = self.captureSongTrigger
            self.cancelSongTriggerLearn()
            if let capture {
                capture(mapping)
                return
            }

            self.songTriggerMappings.removeAll {
                $0.triggerType == type && $0.data1 == data1 && $0.channel == channel && $0.sourceName == sourceName
            }
            self.songTriggerMappings.append(mapping)
            self.sessionStore?.addSongTriggerMapping(mapping)
            self.onSongTriggerLearned?(mapping)

            print("MacMIDIEngine: Learned \(type.rawValue) \(data1) ch\(channel) → song '\(displayName)'")
        }
    }

    /// Check for matching song trigger and fire if found
    /// Returns true if a trigger was matched
    private func checkSongTriggers(_ songTriggerMappings: [SongTriggerMapping], type: PresetTriggerType, channel: Int, data1: Int, data2: Int, sourceName: String?) -> Bool {
        guard let mapping = songTriggerMappings.first(where: { $0.matches(type: type, channel: channel, data1: data1, data2: data2, sourceName: sourceName) }) else {
            return false
        }

        DispatchQueue.main.async { [weak self] in
            guard let self, self.songTriggerMappings.contains(mapping) else { return }
            self.onSongTriggerFired?(mapping.targetSongId, mapping.targetSectionIndex)
        }

        print("MacMIDIEngine: Song trigger matched → \(mapping.displayName)")
        return true
    }

    /// Remove a preset trigger mapping
    func removePresetTriggerMapping(_ mapping: PresetTriggerMapping) {
        presetTriggerMappings.removeAll { $0.id == mapping.id }
        sessionStore?.removePresetTriggerMapping(mapping)
    }

    /// Remove a song trigger mapping
    func removeSongTriggerMapping(_ mapping: SongTriggerMapping) {
        songTriggerMappings.removeAll { $0.id == mapping.id }
        sessionStore?.removeSongTriggerMapping(mapping)
    }

    private func processProgramChange(program: UInt8, channel: UInt8, sourceName: String?) {
        let midiChannel = Int(channel) + 1
        let routing = self.routing

        // Preset trigger learn mode - capture Program Change
        if let target = routing.presetTriggerLearnTarget {
            completePresetTriggerLearn(type: .programChange, channel: midiChannel, data1: Int(program), data2: 0, sourceName: sourceName, target: target)
            return
        }

        // Song trigger learn mode - capture Program Change
        if let target = routing.songTriggerLearnTarget {
            completeSongTriggerLearn(type: .programChange, channel: midiChannel, data1: Int(program), data2: 0, sourceName: sourceName, target: target)
            return
        }

        // Check for song trigger mappings (PC-based triggers)
        if checkSongTriggers(routing.songTriggerMappings, type: .programChange, channel: midiChannel, data1: Int(program), data2: 0, sourceName: sourceName) {
            // Song trigger matched, but still process iOS remote below if on channel 16
            guard midiChannel == 16 else { return }
        }

        // iOS remote preset change on channel 16
        if midiChannel == 16 {
            DispatchQueue.main.async { [weak self] in
                self?.onRemotePresetChange?(Int(program))
            }
            print("MacMIDIEngine: Remote preset change to index \(program)")
            return
        }

        // Check for learned preset trigger mappings first
        if checkPresetTriggers(routing.presetTriggerMappings, type: .programChange, channel: midiChannel, data1: Int(program), data2: 0, sourceName: sourceName) {
            return
        }

        // Legacy: External MIDI controller preset trigger (simple channel-based)
        if routing.isExternalPresetTriggerEnabled && midiChannel == routing.externalPresetTriggerChannel {
            // Check source filter if configured
            if let requiredSource = routing.externalPresetTriggerSource {
                guard sourceName == requiredSource else { return }
            }

            DispatchQueue.main.async { [weak self] in
                self?.onExternalPresetTrigger?(Int(program))
            }
            print("MacMIDIEngine: External preset trigger to index \(program) from \(sourceName ?? "unknown")")
        }
    }

    private func processPitchBend(lsb: UInt8, msb: UInt8, channel: UInt8, sourceName: String?) {
        for target in targets(in: routing, sourceName: sourceName, midiChannel: Int(channel) + 1) {
            target.strip.sendMIDI(pitchBend: lsb, msb: msb)
        }
    }

    // MARK: - Remote Control (iOS)

    private func handleRemoteControlCC(cc: Int, value: Int) {
        // Channel 16 CCs are reserved for iOS remote control
        // CC 1-99: Channel volume (channel index = cc number)
        // CC 101-199: Channel mute (channel index = cc - 100)
        // CC 120 value 1: Request session sync

        guard let audioEngine = audioEngine else { return }

        if cc >= 1 && cc <= 99 {
            // Volume control
            let channelIndex = cc - 1
            if channelIndex < audioEngine.channelStrips.count {
                let volume = Float(value) / 127.0
                audioEngine.channelStrips[channelIndex].volume = volume
                print("MacMIDIEngine: Remote volume ch\(channelIndex) = \(volume)")
            }
        } else if cc >= 101 && cc <= 199 {
            // Mute control
            let channelIndex = cc - 101
            if channelIndex < audioEngine.channelStrips.count {
                let muted = value > 63
                audioEngine.channelStrips[channelIndex].isMuted = muted
                print("MacMIDIEngine: Remote mute ch\(channelIndex) = \(muted)")
            }
        } else if cc == 121 && value == 1 {
            // Pull presets request from iOS
            print("MacMIDIEngine: iOS requested preset pull")
            sendPresetsToiOS()
        }
    }

    // MARK: - iOS Preset Sync

    /// SysEx command bytes for Keyframe protocol
    /// Format: F0 7D 4B 46 <command> <data...> F7
    private enum SysExCommand: UInt8 {
        case presetData = 0x01        // Full preset list (response to pull request)
        case presetChanged = 0x02     // Current preset index changed
        case channelVolume = 0x03     // Channel volume changed
        case channelMute = 0x04       // Channel mute state changed
    }

    /// Broadcast current preset index to iOS
    /// Called when preset changes from external MIDI, setlist, or Mac UI
    func broadcastPresetChange(index: Int) {
        guard isNetworkSessionEnabled else { return }

        let networkDestinations = availableDestinations.filter { dest in
            dest.name.contains("Network") || dest.name.contains("Session")
        }

        guard !networkDestinations.isEmpty else { return }

        // Simple format: just the index as a single byte (0-127)
        let sysexData: [UInt8] = [0xF0, 0x7D, 0x4B, 0x46, SysExCommand.presetChanged.rawValue, UInt8(min(index, 127)), 0xF7]

        for dest in networkDestinations {
            sendSysEx(sysexData, to: dest.endpoint)
        }

        print("MacMIDIEngine: Broadcast preset change to iOS: index \(index)")
    }

    /// Broadcast channel volume change to iOS
    func broadcastVolumeChange(channelIndex: Int, volume: Float) {
        guard isNetworkSessionEnabled else { return }

        let networkDestinations = availableDestinations.filter { dest in
            dest.name.contains("Network") || dest.name.contains("Session")
        }

        guard !networkDestinations.isEmpty else { return }

        // Format: [channel index, volume 0-127]
        let volumeByte = UInt8(min(max(volume, 0), 1) * 127)
        let sysexData: [UInt8] = [0xF0, 0x7D, 0x4B, 0x46, SysExCommand.channelVolume.rawValue, UInt8(channelIndex), volumeByte, 0xF7]

        for dest in networkDestinations {
            sendSysEx(sysexData, to: dest.endpoint)
        }
    }

    /// Broadcast channel mute change to iOS
    func broadcastMuteChange(channelIndex: Int, isMuted: Bool) {
        guard isNetworkSessionEnabled else { return }

        let networkDestinations = availableDestinations.filter { dest in
            dest.name.contains("Network") || dest.name.contains("Session")
        }

        guard !networkDestinations.isEmpty else { return }

        // Format: [channel index, mute state (0 or 1)]
        let sysexData: [UInt8] = [0xF0, 0x7D, 0x4B, 0x46, SysExCommand.channelMute.rawValue, UInt8(channelIndex), isMuted ? 1 : 0, 0xF7]

        for dest in networkDestinations {
            sendSysEx(sysexData, to: dest.endpoint)
        }
    }

    /// Send all presets to iOS via SysEx
    /// Format: F0 7D 4B 46 <command> <json-data...> F7
    private func sendPresetsToiOS() {
        guard let sessionStore = sessionStore else {
            print("MacMIDIEngine: Cannot send presets - no session store")
            return
        }

        // Find the iOS device endpoint (Network MIDI source that sent the request)
        // For now, send to all Network MIDI destinations
        let networkSources = availableDestinations.filter { dest in
            dest.name.contains("Network") || dest.name.contains("Session")
        }

        guard !networkSources.isEmpty else {
            print("MacMIDIEngine: No Network MIDI destinations found for preset sync")
            return
        }

        // Create lightweight preset data for iOS
        let presets: [RemotePresetData] = sessionStore.currentSession.presets.enumerated().map { index, preset in
            RemotePresetData(
                index: index,
                name: preset.name,
                songName: preset.songName,
                bpm: preset.bpm != nil ? Int(preset.bpm!) : nil,
                rootNote: preset.rootNote?.midiValue,
                scale: preset.scale?.rawValue
            )
        }

        guard let jsonData = try? JSONEncoder().encode(presets) else {
            print("MacMIDIEngine: Failed to encode presets")
            return
        }

        // SysEx header: F0 7D (non-commercial) 4B 46 (KF = Keyframe) 01 (preset data)
        var sysexData: [UInt8] = [0xF0, 0x7D, 0x4B, 0x46, 0x01]

        // Encode JSON as 7-bit safe (split each byte into two 4-bit nibbles)
        for byte in jsonData {
            sysexData.append((byte >> 4) & 0x0F)
            sysexData.append(byte & 0x0F)
        }

        sysexData.append(0xF7)

        // Send to all network destinations
        for dest in networkSources {
            sendSysEx(sysexData, to: dest.endpoint)
        }

        print("MacMIDIEngine: Sent \(presets.count) presets to iOS (\(sysexData.count) bytes)")
    }

    private func sendSysEx(_ data: [UInt8], to destination: MIDIEndpointRef) {
        guard outputPort != 0 else { return }

        let bufferSize = data.count + 100
        let packetListPtr = UnsafeMutableRawPointer.allocate(byteCount: bufferSize, alignment: 4)
            .assumingMemoryBound(to: MIDIPacketList.self)
        defer { packetListPtr.deallocate() }

        var packet = MIDIPacketListInit(packetListPtr)
        packet = MIDIPacketListAdd(packetListPtr, bufferSize, packet, 0, data.count, data)

        MIDISend(outputPort, destination, packetListPtr)
    }

    // MARK: - Scale Filtering

    /// The note to play, or nil when the filter blocks it
    private static func applyScaleFilter(note: UInt8, routing: MIDIRouting) -> UInt8? {
        switch routing.filterMode {
        case .block:
            return ScaleEngine.isInScale(note: note, root: routing.rootNote, scale: routing.scaleType) ? note : nil
        case .snap:
            return ScaleEngine.snapToScale(note: note, root: routing.rootNote, scale: routing.scaleType)
        }
    }

    // MARK: - Chord Triggering

    private func processChordTrigger(_ input: NoteLedger.Input, velocity: UInt8, routing: MIDIRouting) {
        guard let chordNotes = ChordEngine.processChordTrigger(
            inputNote: input.note,
            mapping: routing.chordMapping,
            rootNote: routing.rootNote,
            scaleType: routing.scaleType,
            baseOctave: routing.chordMapping.baseOctave
        ) else { return }

        let targets = routing.channels.filter(\.isChordPadTarget)
        play(input, notes: targets.flatMap { target in
            chordNotes.map { (target.strip, $0, velocity) }
        })

        updateLastMessage("Chord: \(chordNotes.map { String($0) }.joined(separator: ","))")
    }

    // MARK: - Song/Preset Changes

    func applySongSettings(_ song: Song) {
        currentRootNote = song.rootNote
        currentScaleType = song.scaleType
        filterMode = song.filterMode
    }

    // MARK: - Freeze/Hold

    private func handleFreezeTrigger(value: UInt8, mode: FreezeMode) {
        updateFreeze { isActive in
            switch mode {
            case .sustain:
                // Sustain mode: active while pedal pressed (value > 63)
                return value > 63
            case .toggle:
                // Toggle mode: latch on/off with each press (only on press, not release)
                return value > 63 ? !isActive : isActive
            }
        }
    }

    /// Change the freeze state, letting go of frozen notes when it ends
    private func updateFreeze(_ change: (Bool) -> Bool) {
        shared.withLockUnchecked { state in
            state.isFreezeActive = change(state.isFreezeActive)
            if !state.isFreezeActive {
                Self.sendNoteOffs(state.ledger.releaseFrozen(), routing: state.routing)
            }
        }

        // Update published property on main thread for UI
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            // Re-read current state (may have changed since lock released)
            self.isFreezeActive = self.shared.withLockUnchecked { $0.isFreezeActive }
        }
    }

    /// Release all frozen notes by sending note-off to their target channels (smooth off)
    func releaseFrozenNotes() {
        shared.withLockUnchecked { state in
            Self.sendNoteOffs(state.ledger.releaseFrozen(), routing: state.routing)
        }
    }

    /// Manually toggle freeze state (for UI button)
    func toggleFreeze() {
        updateFreeze { !$0 }
    }

    /// Forget all held notes and end freeze, after panic or when the show is replaced
    func resetNotes() {
        releaseAllActiveNotes()
        updateFreeze { _ in false }
    }

    /// Clear freeze trigger mapping
    func clearFreezeTrigger() {
        freezeTriggerCC = nil
        freezeTriggerChannel = nil
        freezeTriggerSourceName = nil
    }

    /// Release all active notes (for preset switching)
    func releaseAllActiveNotes() {
        shared.withLockUnchecked { state in
            Self.sendNoteOffs(state.ledger.releaseAll(), routing: state.routing)
        }
    }

    /// True when no note is being tracked as held
    var isNoteLedgerEmpty: Bool {
        shared.withLockUnchecked { $0.ledger.isEmpty }
    }

    // MARK: - Helpers

    private func updateLastMessage(_ message: String) {
        // Throttle to max 10Hz to reduce SwiftUI update overhead
        let now = Date()
        guard now.timeIntervalSince(lastMessageUpdateTime) > 0.1 else { return }
        lastMessageUpdateTime = now

        DispatchQueue.main.async { [weak self] in
            self?.lastReceivedMessage = message
        }
    }
}

// MARK: - MIDI Source Info

struct MacMIDISourceInfo: Identifiable {
    let id = UUID()
    let endpoint: MIDIEndpointRef
    let name: String
    var isConnected: Bool
}

// MARK: - MIDI Destination Info

struct MacMIDIDestinationInfo: Identifiable, Equatable {
    let id = UUID()
    let endpoint: MIDIEndpointRef
    let name: String

    static func == (lhs: MacMIDIDestinationInfo, rhs: MacMIDIDestinationInfo) -> Bool {
        lhs.endpoint == rhs.endpoint
    }
}
