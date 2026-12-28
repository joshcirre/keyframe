import AudioToolbox
import CoreMIDI
import Foundation
import UIKit

/// Configuration for a single expression axis mapping
struct ExpressionAxisMapping: Codable, Identifiable, Equatable {
    var id = UUID()
    var name: String = "Expression"
    var sourceName: String? = nil  // nil = use global source, specific = dedicated source
    var inputCC: Int = 1
    var inputChannel: Int = 0  // 0 = any
    var outputCC: Int = 1
    var enabled: Bool = true
    var invert: Bool = false
    var outputAsPitchBend: Bool = false
    var pitchBendDown: Bool = false
    var scale: Double = 1.0  // 0.05 to 1.0
    var affectChordTargets: Bool = false  // Whether this axis also sends to ChordPad target channels
    
    static func defaultAxis1() -> ExpressionAxisMapping {
        ExpressionAxisMapping(name: "Mod Wheel", inputCC: 1, outputCC: 1)
    }
    
    static func defaultAxis2() -> ExpressionAxisMapping {
        ExpressionAxisMapping(name: "Filter", inputCC: 74, outputCC: 74)
    }
    
    static func defaultAxis3() -> ExpressionAxisMapping {
        ExpressionAxisMapping(name: "Vibrato", inputCC: 2, outputCC: 2, outputAsPitchBend: true, pitchBendDown: false, scale: 0.25)
    }
    
    static func defaultAxis4() -> ExpressionAxisMapping {
        ExpressionAxisMapping(name: "Expression", inputCC: 11, outputCC: 11)
    }
}

enum ChordPadPerformanceMode: String, Codable, CaseIterable, Hashable {
    case hit = "Hit"
    case strum = "Strum"
    case arp = "Arp"
}

enum ChordPadArpPattern: String, Codable, CaseIterable, Hashable {
    case up = "Up"
    case down = "Down"
    case upDown = "Up-Down"
    case random = "Random"
}

enum ChordPadArpRate: String, Codable, CaseIterable, Hashable {
    case quarter = "1/4"
    case eighth = "1/8"
    case sixteenth = "1/16"

    var quarterNoteMultiplier: Double {
        switch self {
        case .quarter: return 1.0
        case .eighth: return 0.5
        case .sixteenth: return 0.25
        }
    }
}

enum ChordPadNoteCount: Int, Codable, CaseIterable, Hashable {
    case three = 3
    case four = 4
    case five = 5

    var displayName: String {
        "\(rawValue)"
    }
}

private struct ChordArpState {
    var notes: [UInt8]
    var stepIndex: Int = 0
    var direction: Int = 1
}

/// Integrated MIDI Engine with built-in scale filtering and chord generation
/// Replaces the need for a separate Scale Filter AUv3
@Observable
@MainActor
final class MIDIEngine {

    struct MIDIChannelVoiceMessage: Sendable, Equatable {
        let status: UInt8
        let data1: UInt8
        let data2: UInt8
    }

    // MARK: - Singleton

    static let shared = MIDIEngine()

    // MARK: - Observable Properties

    enum StartupFailure: Equatable {
        case service(OSStatus)
        case input(OSStatus)
        case output(OSStatus)

        var message: String {
            switch self {
            case .service(let status): "Couldn’t connect to the MIDI service (\(status))."
            case .input(let status): "Couldn’t open the MIDI input (\(status))."
            case .output(let status): "Couldn’t open the MIDI output (\(status))."
            }
        }
    }

    private(set) var startupFailure: StartupFailure?
    private(set) var isInitialized = false
    private(set) var connectedSources: [MIDISourceInfo] = []
    private(set) var lastReceivedMessage: String?
    private(set) var lastActivity: Date?

    // MARK: - Scale/Chord Settings

    var currentRootNote: Int = 0  // C
    var currentChordRootNote: Int = 0  // ChordPad/song harmonic root
    var currentScaleType: ScaleType = .major
    var filterMode: FilterMode = .snap
    var currentTransposeSemitones: Int = 0
    var isScaleFilterEnabled = true

    // MARK: - ChordPad Settings (persisted)

    private enum SettingsGroup {
        case chordPad
        case output
    }

    /// Flag to prevent saving during load
    @ObservationIgnored private var isLoadingSettings = false
    @ObservationIgnored private var unsavedSettings: Set<SettingsGroup> = []
    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private let sessionStore: SessionStore

    var chordPadSourceName: String? = nil {  // nil = disabled
        didSet {
            scheduleSettingsSave(.chordPad)
        }
    }

    /// MIDI channel for chord triggers (1-16, 0 = any)
    var chordZoneChannel: Int = 10 {
        didSet {
            scheduleSettingsSave(.chordPad)
        }
    }

    /// MIDI channel for single note triggers (1-16, 0 = any)
    var singleNoteZoneChannel: Int = 10 {
        didSet {
            scheduleSettingsSave(.chordPad)
        }
    }

    var chordMapping: ChordMapping = .defaultMapping {
        didSet {
            scheduleSettingsSave(.chordPad)
        }
    }

    var chordPadPerformanceMode: ChordPadPerformanceMode = .hit {
        didSet {
            scheduleSettingsSave(.chordPad)
        }
    }

    var chordPadStrumIntervalMs: Double = 22 {
        didSet {
            let clampedValue = min(max(chordPadStrumIntervalMs, 0), 120)
            if chordPadStrumIntervalMs != clampedValue {
                chordPadStrumIntervalMs = clampedValue
                return
            }
            scheduleSettingsSave(.chordPad)
        }
    }

    var chordPadArpPattern: ChordPadArpPattern = .up {
        didSet {
            scheduleSettingsSave(.chordPad)
        }
    }

    var chordPadArpRate: ChordPadArpRate = .eighth {
        didSet {
            scheduleSettingsSave(.chordPad)
        }
    }

    var chordPadNoteCount: ChordPadNoteCount = .three {
        didSet {
            scheduleSettingsSave(.chordPad)
        }
    }
    
    // MARK: - Expression Axis Mappings (Dynamic Array)
    
    /// Global source for expression controllers (shared by all axes unless overridden)
    var expressionSourceName: String? = nil {
        didSet {
            scheduleSettingsSave(.chordPad)
        }
    }
    
    /// Dynamic array of expression axis mappings
    var expressionAxes: [ExpressionAxisMapping] = [] {
        didSet {
            scheduleSettingsSave(.chordPad)
        }
    }
    
    /// Maximum number of expression axes allowed
    let maxExpressionAxes = 8
    
    /// Force all pitch bend from LUMI to channel 1 (for non-MPE synths)
    var forcePitchBendToChannel1: Bool = false {
        didSet {
            scheduleSettingsSave(.chordPad)
        }
    }

    /// Whether legacy expression axes (1-4) also affect ChordPad target channels
    var legacyExpressionAffectChordTargets: Bool = false {
        didSet {
            scheduleSettingsSave(.chordPad)
        }
    }
    
    /// Add a new expression axis
    func addExpressionAxis() {
        guard expressionAxes.count < maxExpressionAxes else { return }
        let newAxis = ExpressionAxisMapping(name: "Axis \(expressionAxes.count + 1)")
        expressionAxes.append(newAxis)
    }
    
    /// Remove an expression axis by ID
    func removeExpressionAxis(id: UUID) {
        expressionAxes.removeAll { $0.id == id }
    }
    
    /// Update an expression axis
    func updateExpressionAxis(_ axis: ExpressionAxisMapping) {
        if let index = expressionAxes.firstIndex(where: { $0.id == axis.id }) {
            expressionAxes[index] = axis
        }
    }
    
    // MARK: - Legacy Global Expression Mappings (Axis 1 - e.g., joystick Y)
    
    /// Source for global expression controller (e.g., joystick)
    var globalExpressionSourceName: String? = nil {
        didSet {
            scheduleSettingsSave(.chordPad)
        }
    }
    
    /// CC number to listen for from the expression source (default: CC1 = modulation)
    var globalExpressionInputCC: Int = 1 {
        didSet {
            scheduleSettingsSave(.chordPad)
        }
    }
    
    /// MIDI channel to listen for (0 = any, 1-16 = specific channel)
    var globalExpressionInputChannel: Int = 0 {
        didSet {
            scheduleSettingsSave(.chordPad)
        }
    }
    
    /// CC number to output to all instruments (default: CC1 = modulation)
    var globalExpressionOutputCC: Int = 1 {
        didSet {
            axis1Control = nil
            scheduleSettingsSave(.chordPad)
        }
    }
    
    /// Whether global expression is enabled
    var globalExpressionEnabled: Bool = false {
        didSet {
            axis1Control = nil
            scheduleSettingsSave(.chordPad)
        }
    }
    
    // MARK: - Global Expression Mappings (Axis 2 - e.g., joystick X)
    
    /// CC number to listen for second axis (default: CC74 = filter)
    var globalExpression2InputCC: Int = 74 {
        didSet {
            scheduleSettingsSave(.chordPad)
        }
    }
    
    /// MIDI channel to listen for axis 2 (0 = any, 1-16 = specific)
    var globalExpression2InputChannel: Int = 0 {
        didSet {
            scheduleSettingsSave(.chordPad)
        }
    }
    
    /// CC number to output for second axis (default: CC74 = filter)
    var globalExpression2OutputCC: Int = 74 {
        didSet {
            axis2Control = nil
            scheduleSettingsSave(.chordPad)
        }
    }
    
    /// Whether second axis is enabled
    var globalExpression2Enabled: Bool = false {
        didSet {
            axis2Control = nil
            scheduleSettingsSave(.chordPad)
        }
    }
    
    /// Invert axis 2 output (127 - value) for filter-style controls
    var globalExpression2Invert: Bool = false {
        didSet {
            scheduleSettingsSave(.chordPad)
        }
    }
    
    // MARK: - Global Expression Mappings (Axis 3)
    
    var globalExpression3InputCC: Int = 2 {
        didSet {
            scheduleSettingsSave(.chordPad)
        }
    }
    
    var globalExpression3InputChannel: Int = 0 {
        didSet {
            scheduleSettingsSave(.chordPad)
        }
    }
    
    var globalExpression3OutputCC: Int = 2 {
        didSet {
            scheduleSettingsSave(.chordPad)
        }
    }
    
    var globalExpression3Enabled: Bool = false {
        didSet {
            scheduleSettingsSave(.chordPad)
        }
    }
    
    /// Output as pitch bend instead of CC (for vibrato)
    var globalExpression3OutputPitchBend: Bool = false {
        didSet {
            scheduleSettingsSave(.chordPad)
        }
    }
    
    /// Pitch bend direction: false = up from center, true = down from center
    var globalExpression3PitchBendDown: Bool = false {
        didSet {
            scheduleSettingsSave(.chordPad)
        }
    }
    
    /// Scale for axis 3 output (0.1 to 1.0, default 1.0 = full range)
    var globalExpression3Scale: Double = 1.0 {
        didSet {
            scheduleSettingsSave(.chordPad)
        }
    }
    
    // MARK: - Global Expression Mappings (Axis 4)
    
    var globalExpression4InputCC: Int = 11 {
        didSet {
            scheduleSettingsSave(.chordPad)
        }
    }
    
    var globalExpression4InputChannel: Int = 0 {
        didSet {
            scheduleSettingsSave(.chordPad)
        }
    }
    
    var globalExpression4OutputCC: Int = 11 {
        didSet {
            scheduleSettingsSave(.chordPad)
        }
    }
    
    var globalExpression4Enabled: Bool = false {
        didSet {
            scheduleSettingsSave(.chordPad)
        }
    }
    
    /// Output as pitch bend instead of CC (for vibrato)
    var globalExpression4OutputPitchBend: Bool = false {
        didSet {
            scheduleSettingsSave(.chordPad)
        }
    }
    
    /// Pitch bend direction: false = up from center, true = down from center
    var globalExpression4PitchBendDown: Bool = false {
        didSet {
            scheduleSettingsSave(.chordPad)
        }
    }
    
    /// Scale for axis 4 output (0.05 to 1.0, default 1.0 = full range)
    var globalExpression4Scale: Double = 1.0 {
        didSet {
            scheduleSettingsSave(.chordPad)
        }
    }
    
    // MARK: - Expression Ramp Settings
    
    /// Ramp time for axis 1 in seconds (0 = instant, up to 2 seconds)
    var globalExpressionRampTime: Double = 0.0 {
        didSet {
            axis1Control = nil
            scheduleSettingsSave(.chordPad)
        }
    }
    
    /// Ramp time for axis 2 in seconds
    var globalExpression2RampTime: Double = 0.0 {
        didSet {
            axis2Control = nil
            scheduleSettingsSave(.chordPad)
        }
    }
    
    /// Current smoothed values for ramping (updated by timer)
    @ObservationIgnored var axis1CurrentValue: Double = 0.0
    @ObservationIgnored var axis1TargetValue: Double = 0.0
    @ObservationIgnored var axis2CurrentValue: Double = 64.0  // Start at center for filter
    @ObservationIgnored var axis2TargetValue: Double = 64.0
    /// What each ramp holds a pedal down as, when its output is mapped to one. The ramp has a
    /// single value however many channels feed it, so it is a control of its own.
    @ObservationIgnored private var axis1Control: PedalControl? {
        didSet { releasePedals(heldBy: oldValue, replacedBy: axis1Control) }
    }
    @ObservationIgnored private var axis2Control: PedalControl? {
        didSet { releasePedals(heldBy: oldValue, replacedBy: axis2Control) }
    }

    private static func rampControl(axis: UInt8, sourceName: String?) -> PedalControl {
        PedalControl(sourceName: sourceName, channel: .max, inputCC: axis)
    }

    @ObservationIgnored private var rampTimer: Timer?

    /// Legacy property for backwards compatibility
    var chordPadChannel: Int {
        get { chordZoneChannel }
        set { chordZoneChannel = newValue }
    }

    // MARK: - Persistence Keys

    @ObservationIgnored private let chordZoneChannelKey = "chordZoneChannel"
    @ObservationIgnored private let singleNoteZoneChannelKey = "singleNoteZoneChannel"
    @ObservationIgnored private let chordPadSourceNameKey = "chordPadSourceName"
    @ObservationIgnored private let chordMappingKey = "chordMapping"
    @ObservationIgnored private let chordPadPerformanceModeKey = "chordPadPerformanceMode"
    @ObservationIgnored private let chordPadStrumIntervalMsKey = "chordPadStrumIntervalMs"
    @ObservationIgnored private let chordPadArpPatternKey = "chordPadArpPattern"
    @ObservationIgnored private let chordPadArpRateKey = "chordPadArpRate"
    @ObservationIgnored private let chordPadNoteCountKey = "chordPadNoteCount"
    // Expression axes (new dynamic system)
    @ObservationIgnored private let expressionSourceNameKey = "expressionSourceName"
    @ObservationIgnored private let expressionAxesKey = "expressionAxes"
    // Legacy key for migration
    @ObservationIgnored private let legacyChordPadChannelKey = "chordPadChannel"
    // Legacy Global expression keys (axis 1)
    @ObservationIgnored private let globalExpressionSourceNameKey = "globalExpressionSourceName"
    @ObservationIgnored private let globalExpressionInputCCKey = "globalExpressionInputCC"
    @ObservationIgnored private let globalExpressionInputChannelKey = "globalExpressionInputChannel"
    @ObservationIgnored private let globalExpressionOutputCCKey = "globalExpressionOutputCC"
    @ObservationIgnored private let globalExpressionEnabledKey = "globalExpressionEnabled"
    // Global expression keys (axis 2)
    @ObservationIgnored private let globalExpression2InputCCKey = "globalExpression2InputCC"
    @ObservationIgnored private let globalExpression2InputChannelKey = "globalExpression2InputChannel"
    @ObservationIgnored private let globalExpression2OutputCCKey = "globalExpression2OutputCC"
    @ObservationIgnored private let globalExpression2EnabledKey = "globalExpression2Enabled"
    @ObservationIgnored private let globalExpression2InvertKey = "globalExpression2Invert"
    // Global expression keys (axis 3)
    @ObservationIgnored private let globalExpression3InputCCKey = "globalExpression3InputCC"
    @ObservationIgnored private let globalExpression3InputChannelKey = "globalExpression3InputChannel"
    @ObservationIgnored private let globalExpression3OutputCCKey = "globalExpression3OutputCC"
    @ObservationIgnored private let globalExpression3EnabledKey = "globalExpression3Enabled"
    @ObservationIgnored private let globalExpression3OutputPitchBendKey = "globalExpression3OutputPitchBend"
    @ObservationIgnored private let globalExpression3PitchBendDownKey = "globalExpression3PitchBendDown"
    @ObservationIgnored private let globalExpression3ScaleKey = "globalExpression3Scale"
    // Global expression keys (axis 4)
    @ObservationIgnored private let globalExpression4InputCCKey = "globalExpression4InputCC"
    @ObservationIgnored private let globalExpression4InputChannelKey = "globalExpression4InputChannel"
    @ObservationIgnored private let globalExpression4OutputCCKey = "globalExpression4OutputCC"
    @ObservationIgnored private let globalExpression4EnabledKey = "globalExpression4Enabled"
    @ObservationIgnored private let globalExpression4OutputPitchBendKey = "globalExpression4OutputPitchBend"
    @ObservationIgnored private let globalExpression4PitchBendDownKey = "globalExpression4PitchBendDown"
    @ObservationIgnored private let globalExpression4ScaleKey = "globalExpression4Scale"
    // Ramp settings
    @ObservationIgnored private let globalExpressionRampTimeKey = "globalExpressionRampTime"
    @ObservationIgnored private let globalExpression2RampTimeKey = "globalExpression2RampTime"
    // Pitch bend routing
    @ObservationIgnored private let forcePitchBendToChannel1Key = "forcePitchBendToChannel1"
    // Expression chord target routing
    @ObservationIgnored private let legacyExpressionAffectChordTargetsKey = "legacyExpressionAffectChordTargets"

    // MARK: - MIDI Learn Mode

    var isLearningMode = false
    var isCCLearningMode = false
    @ObservationIgnored var onNoteLearn: ((Int, Int, String?) -> Void)?  // (note, channel, sourceName)
    @ObservationIgnored var onCCLearn: ((Int, Int, String?) -> Void)?    // (cc, channel, sourceName)

    // MARK: - Control Callbacks

    /// Returns true when a song matched, so the note can be consumed instead of sounding.
    @ObservationIgnored var onSongTrigger: ((Int, Int, String?) -> Bool)?       // (note, channel, sourceName) - for triggering songs
    /// Returns true when the program change was used.
    @ObservationIgnored var onProgramChange: ((Int, Int, String?) -> Bool)?     // (program, channel, sourceName)
    @ObservationIgnored var onVolumeNoteControl: ((Int, Int, Int, String?) -> Void)? // (note, velocity, channel, sourceName) - for fader control
    @ObservationIgnored var onFaderControl: ((Int, Int, Int, String?) -> Void)? // (cc, value, channel, sourceName) - for fader control

    // MARK: - Acoustic footswitches

    enum GuitarAction: String, CaseIterable {
        case next, previous, bloom
        var name: String {
            switch self {
            case .next: "Next section"
            case .previous: "Previous section"
            case .bloom: "Toggle Bloom"
            }
        }
    }

    @ObservationIgnored var onGuitarAction: ((GuitarAction) -> Void)?
    @ObservationIgnored private var heldGuitarActions: Set<GuitarAction> = []
    private(set) var guitarInputs: [String: ControlMIDIInput] = [:]

    func mapGuitarAction(_ action: GuitarAction, input: ControlMIDIInput?) -> String? {
        if let input {
            if input.messageType == .controlChange, panicCC == input.number,
               (panicCCChannel == 0 || panicCCChannel == input.channel),
               (panicCCSourceName == nil || panicCCSourceName == input.sourceName) {
                return "This switch is mapped to Panic."
            }
            if let other = guitarAction(for: input), other != action {
                return "This switch is mapped to \(other.name)."
            }
            if sessionStore.controlBindings.contains(where: { binding in
                binding.isEnabled && binding.input.number == input.number && binding.input.messageType == input.messageType
                    && (binding.input.sourceName == nil || binding.input.sourceName == input.sourceName)
                    && (binding.input.channel == nil || binding.input.channel == input.channel)
            }) {
                return "This switch is already mapped in MIDI controls."
            }
            if input.messageType == .noteOn, let song = sessionStore.currentSession.songs.first(where: {
                $0.triggerNote == input.number && ($0.triggerChannel == nil || $0.triggerChannel == input.channel)
                    && ($0.triggerSourceName == nil || $0.triggerSourceName == input.sourceName)
            }) {
                return "This note selects \(song.name)."
            }
        }
        heldGuitarActions.remove(action)
        guitarInputs[action.rawValue] = input
        defaults.set(try? JSONEncoder().encode(guitarInputs), forKey: "guitarInputs")
        return nil
    }

    private func guitarAction(for input: ControlMIDIInput) -> GuitarAction? {
        GuitarAction.allCases.first { guitarInputs[$0.rawValue] == input }
    }

    /// One step per press. A learned switch belongs to its port and channel,
    /// and remains available for ordinary keyboard work outside guitar sets.
    private func guitarSwitch(_ type: ControlMIDIMessageType, _ number: UInt8, _ value: UInt8,
                              _ channel: Int, _ source: String?) -> Bool {
        guard !guitarInputs.isEmpty else { return false }
        let input = ControlMIDIInput(messageType: type, number: Int(number), channel: channel, sourceName: source)
        guard let action = guitarAction(for: input) else { return false }
        let down = type == .noteOn ? value > 0 : value >= 64
        if !down { heldGuitarActions.remove(action) }
        guard !isLearningMode, !isCCLearningMode,
              let onGuitarAction, sessionStore.currentSession.activeSong?.bloom != nil else { return false }
        if down && heldGuitarActions.insert(action).inserted { onGuitarAction(action) }
        return true
    }

    // MARK: - Unified Control Binding Learn

    private enum ControlLearn {
        case binding((ControlMIDIInput) -> Void)
        case guitar(GuitarAction, (String?) -> Void)
    }

    private var controlLearn: ControlLearn?
    var isControlBindingLearning: Bool { controlLearn != nil }
    @ObservationIgnored var onPluginVisibilityRequested: ((UUID, UUID, Bool) -> Void)?
    @ObservationIgnored private var controlToggleStates: [UUID: Bool] = [:]
    @ObservationIgnored private var controlInputHighStates: [UUID: Bool] = [:]

    func startControlBindingLearn(_ completion: @escaping (ControlMIDIInput) -> Void) {
        controlLearn = .binding(completion)
    }

    func startGuitarActionLearn(_ action: GuitarAction, completion: @escaping (String?) -> Void) {
        controlLearn = .guitar(action, completion)
    }

    func cancelControlBindingLearn() {
        controlLearn = nil
    }

    private func learn(_ input: ControlMIDIInput, value: UInt8) {
        switch controlLearn {
        case .binding(let completion):
            controlLearn = nil
            completion(input)
        case .guitar(let action, let completion):
            // A stray release should neither assign a switch nor leave it held.
            if input.messageType == .controlChange && value < 64 {
                if let mapped = guitarAction(for: input) { heldGuitarActions.remove(mapped) }
                return
            }
            controlLearn = nil
            let issue = mapGuitarAction(action, input: input)
            // The entire press belongs to Learn. Some pedals repeat their high
            // value before release, even when this switch was already assigned.
            if let mapped = guitarAction(for: input) { heldGuitarActions.insert(mapped) }
            completion(issue)
        case nil:
            break
        }
    }

    // MARK: - CoreMIDI

    @ObservationIgnored private var midiClient: MIDIClientRef = 0
    @ObservationIgnored private var inputPort: MIDIPortRef = 0
    @ObservationIgnored private var outputPort: MIDIPortRef = 0

    // MARK: - MIDI Output Settings

    private(set) var availableDestinations: [MIDIDestinationInfo] = []
    var selectedDestinationEndpoint: MIDIEndpointRef? = nil {
        didSet {
            // While restoring, a missing device must not erase the saved name
            guard !isRestoringDestination else { return }
            savedDestinationName = availableDestinations.first { $0.endpoint == selectedDestinationEndpoint }?.name
            scheduleSettingsSave(.output)
        }
    }
    @ObservationIgnored private var isRestoringDestination = false
    private var savedDestinationName: String?
    /// A missing port and an explicit choice of None both have no endpoint.
    /// Expose the remembered name so the picker can distinguish them.
    var offlineDestinationName: String? {
        selectedDestinationEndpoint == nil ? savedDestinationName : nil
    }
    var externalMIDIChannel: Int = 1 {  // 1-16
        didSet { scheduleSettingsSave(.output) }
    }
    var isNetworkSessionEnabled: Bool = false {
        didSet {
            configureNetworkSession()
            scheduleSettingsSave(.output)
        }
    }

    /// The network session name (read-only, set by iOS based on device name)
    var networkSessionName: String {
        MIDINetworkSession.default().localName
    }

    // MARK: - External Tempo Sync

    var isExternalTempoSyncEnabled: Bool = false {
        didSet { scheduleSettingsSave(.output) }
    }
    var tapTempoCC: Int = 64 {  // Helix default tap tempo CC
        didSet { scheduleSettingsSave(.output) }
    }

    /// Current session BPM for display purposes (default 90, updated when presets with BPM are selected)
    var currentBPM: Int = 90
    
    // MARK: - Panic CC Mapping
    
    /// CC number that triggers panic (all notes off). nil = disabled
    var panicCC: Int? = nil {
        didSet {
            scheduleSettingsSave(.chordPad)
        }
    }
    
    /// MIDI channel for panic CC (0 = any, 1-16 = specific)
    var panicCCChannel: Int = 0 {
        didSet {
            scheduleSettingsSave(.chordPad)
        }
    }
    
    /// Source name for panic CC (nil = any source)
    var panicCCSourceName: String? = nil {
        didSet {
            scheduleSettingsSave(.chordPad)
        }
    }
    
    @ObservationIgnored private let panicCCKey = "panicCC"
    @ObservationIgnored private let panicCCChannelKey = "panicCCChannel"
    @ObservationIgnored private let panicCCSourceNameKey = "panicCCSourceName"

    @ObservationIgnored private var pendingChordStrums: [String: [DispatchWorkItem]] = [:]
    @ObservationIgnored private var chordArpTimers: [String: Timer] = [:]
    @ObservationIgnored private var chordArpStates: [String: ChordArpState] = [:]

    // Persistence keys for output settings
    private let selectedDestinationKey = "midiOutputDestination"
    private let externalMIDIChannelKey = "externalMIDIChannel"
    private let networkSessionEnabledKey = "midiNetworkSessionEnabled"
    private let externalTempoSyncEnabledKey = "externalTempoSyncEnabled"
    private let tapTempoCCKey = "tapTempoCC"
    
    // Track active notes for proper note-off handling
    // Key: "sourceName|channel|note", Value: Dictionary of channelStripId -> Stack of (processedNote, midiChannel) pairs
    // Using a stack allows proper handling of rapid note retriggers where NoteOn arrives before NoteOff
    private var activeNotes: [String: [UUID: [[(note: UInt8, channel: UInt8)]]]] = [:]
    
    /// Generate a stable key for note tracking (avoids hash collisions)
    private func noteTrackingKey(sourceName: String?, channel: UInt8, note: UInt8) -> String {
        "\(sourceName ?? "_")|\(channel)|\(note)"
    }
    
    // Reference count for output notes - allows multiple inputs to map to same output
    // Key: (channelStripId, outputNote, midiChannel), Value: count of inputs currently holding this note
    // Only sends Note-Off when count reaches 0
    private var outputNoteRefCount: [String: Int] = [:]
    
    private func outputNoteKey(channelId: UUID, note: UInt8, midiChannel: UInt8 = 0) -> String {
        "\(channelId.uuidString)-\(note)-\(midiChannel)"
    }

    /// Keys for the same source and note on any MIDI channel
    private func matchingSourceKeys(sourceName: String?, note: UInt8) -> [String] {
        activeNotes.keys.filter { key in
            key.hasPrefix("\(sourceName ?? "_")|") && key.hasSuffix("|\(note)")
        }
    }

    /// Drop one hold on an output note, and send Note-Off when nothing else holds it
    private func releaseOutputNote(_ pair: (note: UInt8, channel: UInt8), channelId: UUID) {
        let key = outputNoteKey(channelId: channelId, note: pair.note, midiChannel: pair.channel)
        if let currentCount = outputNoteRefCount[key], currentCount > 1 {
            outputNoteRefCount[key] = currentCount - 1
            return
        }

        outputNoteRefCount.removeValue(forKey: key)
        if let strip = channelStrips.first(where: { $0.id == channelId }) {
            sendNoteOff(pair.note, channel: pair.channel, to: strip)
        }
    }

    /// Release everything one input note is holding, including chord notes still to come
    private func releaseTrackedNotes(for sourceKey: String) {
        cancelPendingChordPlayback(for: sourceKey)

        guard let perChannel = activeNotes.removeValue(forKey: sourceKey) else { return }
        for (channelId, stacks) in perChannel {
            for pair in stacks.joined() {
                releaseOutputNote(pair, channelId: channelId)
            }
        }
    }

    /// Song-trigger notes that are still held. They never sounded, so their Note-Off is dropped.
    @ObservationIgnored private var consumedNotes: Set<String> = []

    private func movePedal(_ cc: UInt8, to value: UInt8, from control: PedalControl, on strip: ChannelStrip) {
        movedPedals.insert(MovedPedal(channelId: strip.id, cc: cc, control: control))
        if let output = strip.movePedal(cc, to: value, from: control) {
            sendCC(cc, value: output, to: strip)
        }
    }

    private struct MovedPedal: Hashable {
        let channelId: UUID
        let cc: UInt8
        let control: PedalControl
    }

    /// Pedals moved by the CC being processed
    @ObservationIgnored private var movedPedals: Set<MovedPedal> = []

    /// Expression can be mapped to a pedal, which must then be tracked like any other pedal
    private func sendExpression(_ cc: UInt8, value: UInt8, from control: PedalControl?, to strip: ChannelStrip) {
        guard Self.pedalCCs.contains(cc) else { return sendCC(cc, value: value, to: strip) }
        // A ramp has no control after its settings change, until it is next moved
        if let control {
            movePedal(cc, to: value, from: control, on: strip)
        }
    }

    private func releasePedals(heldBy control: PedalControl?, replacedBy newControl: PedalControl?) {
        guard let control, control != newControl else { return }
        for strip in channelStrips {
            for (cc, holder) in strip.heldPedals where holder == control {
                movePedal(cc, to: 0, from: control, on: strip)
            }
        }
    }

    /// Stop ramps that would press a pedal again after it was released for good
    private func stopPedalRamps(from sourceName: String? = nil) {
        func isStopped(_ control: PedalControl?, _ outputCC: Int) -> Bool {
            Self.pedalCCs.contains { Int($0) == outputCC } && (sourceName == nil || control?.sourceName == sourceName)
        }
        if isStopped(axis1Control, globalExpressionOutputCC) {
            axis1CurrentValue = 0
            axis1TargetValue = 0
        }
        if isStopped(axis2Control, globalExpression2OutputCC) {
            let up: Double = globalExpression2Invert ? 127 : 0
            axis2CurrentValue = up
            axis2TargetValue = up
        }
    }

    /// Release the notes and pedals of a source that can no longer release them itself
    private func releaseEverythingHeld(by sourceName: String) {
        // A disconnected footswitch cannot send its release.
        heldGuitarActions = heldGuitarActions.filter { guitarInputs[$0.rawValue]?.sourceName != sourceName }
        for sourceKey in activeNotes.keys where sourceKey.hasPrefix("\(sourceName)|") {
            releaseTrackedNotes(for: sourceKey)
        }
        consumedNotes = consumedNotes.filter { !$0.hasPrefix("\(sourceName)|") }

        stopPedalRamps(from: sourceName)
        for strip in channelStrips {
            for (cc, control) in strip.heldPedals where control.sourceName == sourceName {
                movePedal(cc, to: 0, from: control, on: strip)
            }
        }
    }

    // Source endpoint to name mapping
    private var sourceNameMap: [MIDIEndpointRef: String] = [:]
    
    // MARK: - Audio Engine Reference
    
    private weak var audioEngine: AudioEngine?

    /// Lets tests supply strips and record what they would receive, without hosting an instrument.
    struct TestOutput {
        let strips: [ChannelStrip]
        let send: (ChannelStrip, [UInt8]) -> Void
    }

    @ObservationIgnored var testOutput: TestOutput?

    private var channelStrips: [ChannelStrip] {
        testOutput?.strips ?? audioEngine?.channelStrips ?? []
    }

    private func isPlayable(_ strip: ChannelStrip) -> Bool {
        testOutput != nil || strip.isInstrumentLoaded
    }

    // MARK: - Instrument Output

    private func sendNoteOn(_ note: UInt8, velocity: UInt8, channel: UInt8, to strip: ChannelStrip) {
        if let testOutput { return testOutput.send(strip, [0x90 | channel, note, velocity]) }
        strip.sendMIDI(noteOn: note, velocity: velocity, channel: channel)
    }

    private func sendNoteOff(_ note: UInt8, channel: UInt8, to strip: ChannelStrip) {
        if let testOutput { return testOutput.send(strip, [0x80 | channel, note, 0]) }
        strip.sendMIDI(noteOff: note, channel: channel)
    }

    /// Always sent on channel 1. Synths in existing rigs listen there whatever channel the CC arrived on.
    private func sendCC(_ cc: UInt8, value: UInt8, to strip: ChannelStrip) {
        if let testOutput { return testOutput.send(strip, [0xB0, cc, value]) }
        strip.sendMIDI(controlChange: cc, value: value)
    }

    private func sendRaw(_ bytes: [UInt8], to strip: ChannelStrip) {
        if let testOutput { return testOutput.send(strip, bytes) }
        strip.sendMIDI(bytes: bytes)
    }

    // MARK: - Initialization

    private convenience init() {
        #if DEBUG && targetEnvironment(simulator)
        if Walkthrough.enabled {
            self.init(defaults: Walkthrough.preferences, sessionStore: .shared)
            if Walkthrough.scenario == "midi-unavailable" {
                startupFailure = .service(-304)
                return
            }
            if Walkthrough.keyboardProbe || ["settings", "controller", "thousand", "duo-guitar"].contains(Walkthrough.scenario) {
                connectedSources = [
                    MIDISourceInfo(endpoint: 1, name: "Stage keys", isConnected: true),
                    MIDISourceInfo(endpoint: 2, name: "Foot controller", isConnected: true)
                ]
                if Walkthrough.scenario != "settings" {
                    Walkthrough.useTestControllers(self)
                    if Walkthrough.keyboardProbe {
                        let sources = connectedSources
                        Walkthrough.onSignal("keys-unplug") { [weak self] in
                            self?.updateSourceNames([2: "Foot controller"])
                            self?.connectedSources = sources.filter { $0.endpoint != 1 }
                        }
                        Walkthrough.onSignal("keys-reconnect") { [weak self] in
                            self?.updateSourceNames([1: "Stage keys", 2: "Foot controller"])
                            self?.connectedSources = sources
                        }
                    }
                    return
                }
                availableDestinations = [MIDIDestinationInfo(endpoint: 3, name: "Stage rack")]
                selectedDestinationEndpoint = 3
                isExternalTempoSyncEnabled = true
                chordPadSourceName = "Stage keys"
                globalExpressionSourceName = "Foot controller"
            }
            return
        }
        #endif
        self.init(defaults: .standard, sessionStore: .shared)
        setupMIDI()
        startRampTimer()
    }

    /// Loads settings without connecting to CoreMIDI.
    init(defaults: UserDefaults, sessionStore: SessionStore) {
        self.defaults = defaults
        self.sessionStore = sessionStore
        if let data = defaults.data(forKey: "guitarInputs"),
           let inputs = try? JSONDecoder().decode([String: ControlMIDIInput].self, from: data) {
            guitarInputs = inputs
        }
        loadChordPadSettings()
        loadOutputSettings()

        for name in [UIApplication.didEnterBackgroundNotification, UIApplication.willTerminateNotification] {
            NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.flushPendingSettings() }
            }
        }
    }
    
    /// Start the expression ramp timer (runs at 60Hz for smooth updates)
    private func startRampTimer() {
        rampTimer = Timer.scheduledTimer(withTimeInterval: 1.0/60.0, repeats: true) { [weak self] _ in
            // scheduledTimer installs on the main run loop from this main-actor method.
            MainActor.assumeIsolated { self?.updateRampedValues() }
        }
    }
    
    /// Update ramped expression values and send CC if changed
    func updateRampedValues() {
        let dt = 1.0 / 60.0  // Timer interval
        let skipChordTargets = !legacyExpressionAffectChordTargets

        // Axis 1 ramping
        if globalExpressionEnabled && globalExpressionRampTime > 0 {
            let rampRate = dt / max(0.01, globalExpressionRampTime)
            let diff = axis1TargetValue - axis1CurrentValue
            if abs(diff) > 0.5 {
                axis1CurrentValue += diff * min(1.0, rampRate * 10)
                let outputValue = UInt8(max(0, min(127, Int(axis1CurrentValue))))
                let outputCC = UInt8(globalExpressionOutputCC)
                for strip in channelStrips where isPlayable(strip) && (!strip.isChordPadTarget || !skipChordTargets) {
                    sendExpression(outputCC, value: outputValue, from: axis1Control, to: strip)
                }
            }
        }

        // Axis 2 ramping (with invert)
        if globalExpression2Enabled && globalExpression2RampTime > 0 {
            let rampRate = dt / max(0.01, globalExpression2RampTime)
            let diff = axis2TargetValue - axis2CurrentValue
            if abs(diff) > 0.5 {
                axis2CurrentValue += diff * min(1.0, rampRate * 10)
                var outputValue = Int(axis2CurrentValue)
                if globalExpression2Invert {
                    outputValue = 127 - outputValue
                }
                let outputCC = UInt8(globalExpression2OutputCC)
                for strip in channelStrips where isPlayable(strip) && (!strip.isChordPadTarget || !skipChordTargets) {
                    sendExpression(outputCC, value: UInt8(max(0, min(127, outputValue))), from: axis2Control, to: strip)
                }
            }
        }
    }

    // MARK: - ChordPad Persistence
    
    private func loadChordPadSettings() {
        isLoadingSettings = true
        defer { isLoadingSettings = false }
        
        // Load chord zone channel (with migration from legacy key)
        if defaults.object(forKey: chordZoneChannelKey) != nil {
            chordZoneChannel = defaults.integer(forKey: chordZoneChannelKey)
        } else if defaults.object(forKey: legacyChordPadChannelKey) != nil {
            // Migrate from old single channel setting
            chordZoneChannel = defaults.integer(forKey: legacyChordPadChannelKey)
        }

        // Load single note zone channel (defaults to same as chord zone if not set)
        if defaults.object(forKey: singleNoteZoneChannelKey) != nil {
            singleNoteZoneChannel = defaults.integer(forKey: singleNoteZoneChannelKey)
        } else {
            singleNoteZoneChannel = chordZoneChannel
        }

        // Load source name
        chordPadSourceName = defaults.string(forKey: chordPadSourceNameKey)

        // Load chord mapping
        if let data = defaults.data(forKey: chordMappingKey),
           let mapping = try? JSONDecoder().decode(ChordMapping.self, from: data) {
            chordMapping = mapping
        }

        if let rawMode = defaults.string(forKey: chordPadPerformanceModeKey),
           let mode = ChordPadPerformanceMode(rawValue: rawMode) {
            chordPadPerformanceMode = mode
        }

        if defaults.object(forKey: chordPadStrumIntervalMsKey) != nil {
            chordPadStrumIntervalMs = defaults.double(forKey: chordPadStrumIntervalMsKey)
        }

        if let rawPattern = defaults.string(forKey: chordPadArpPatternKey),
           let pattern = ChordPadArpPattern(rawValue: rawPattern) {
            chordPadArpPattern = pattern
        }

        if let rawRate = defaults.string(forKey: chordPadArpRateKey),
           let rate = ChordPadArpRate(rawValue: rawRate) {
            chordPadArpRate = rate
        }

        let savedNoteCount = defaults.integer(forKey: chordPadNoteCountKey)
        if let noteCount = ChordPadNoteCount(rawValue: savedNoteCount) {
            chordPadNoteCount = noteCount
        }
        
        // Load expression axes (new dynamic system)
        expressionSourceName = defaults.string(forKey: expressionSourceNameKey)
        if let data = defaults.data(forKey: expressionAxesKey),
           let axes = try? JSONDecoder().decode([ExpressionAxisMapping].self, from: data) {
            expressionAxes = axes
        }
        
        // Load legacy global expression settings (axis 1)
        globalExpressionSourceName = defaults.string(forKey: globalExpressionSourceNameKey)
        if defaults.object(forKey: globalExpressionInputCCKey) != nil {
            globalExpressionInputCC = defaults.integer(forKey: globalExpressionInputCCKey)
        }
        globalExpressionInputChannel = defaults.integer(forKey: globalExpressionInputChannelKey)
        if defaults.object(forKey: globalExpressionOutputCCKey) != nil {
            globalExpressionOutputCC = defaults.integer(forKey: globalExpressionOutputCCKey)
        }
        globalExpressionEnabled = defaults.bool(forKey: globalExpressionEnabledKey)
        
        // Load global expression settings (axis 2)
        if defaults.object(forKey: globalExpression2InputCCKey) != nil {
            globalExpression2InputCC = defaults.integer(forKey: globalExpression2InputCCKey)
        }
        globalExpression2InputChannel = defaults.integer(forKey: globalExpression2InputChannelKey)
        if defaults.object(forKey: globalExpression2OutputCCKey) != nil {
            globalExpression2OutputCC = defaults.integer(forKey: globalExpression2OutputCCKey)
        }
        globalExpression2Enabled = defaults.bool(forKey: globalExpression2EnabledKey)
        globalExpression2Invert = defaults.bool(forKey: globalExpression2InvertKey)
        
        // Load global expression settings (axis 3)
        if defaults.object(forKey: globalExpression3InputCCKey) != nil {
            globalExpression3InputCC = defaults.integer(forKey: globalExpression3InputCCKey)
        }
        globalExpression3InputChannel = defaults.integer(forKey: globalExpression3InputChannelKey)
        if defaults.object(forKey: globalExpression3OutputCCKey) != nil {
            globalExpression3OutputCC = defaults.integer(forKey: globalExpression3OutputCCKey)
        }
        globalExpression3Enabled = defaults.bool(forKey: globalExpression3EnabledKey)
        globalExpression3OutputPitchBend = defaults.bool(forKey: globalExpression3OutputPitchBendKey)
        globalExpression3PitchBendDown = defaults.bool(forKey: globalExpression3PitchBendDownKey)
        if defaults.object(forKey: globalExpression3ScaleKey) != nil {
            globalExpression3Scale = defaults.double(forKey: globalExpression3ScaleKey)
        }
        
        // Load global expression settings (axis 4)
        if defaults.object(forKey: globalExpression4InputCCKey) != nil {
            globalExpression4InputCC = defaults.integer(forKey: globalExpression4InputCCKey)
        }
        globalExpression4InputChannel = defaults.integer(forKey: globalExpression4InputChannelKey)
        if defaults.object(forKey: globalExpression4OutputCCKey) != nil {
            globalExpression4OutputCC = defaults.integer(forKey: globalExpression4OutputCCKey)
        }
        globalExpression4Enabled = defaults.bool(forKey: globalExpression4EnabledKey)
        globalExpression4OutputPitchBend = defaults.bool(forKey: globalExpression4OutputPitchBendKey)
        globalExpression4PitchBendDown = defaults.bool(forKey: globalExpression4PitchBendDownKey)
        if defaults.object(forKey: globalExpression4ScaleKey) != nil {
            globalExpression4Scale = defaults.double(forKey: globalExpression4ScaleKey)
        }
        
        // Load ramp settings
        globalExpressionRampTime = defaults.double(forKey: globalExpressionRampTimeKey)
        globalExpression2RampTime = defaults.double(forKey: globalExpression2RampTimeKey)
        
        // Load pitch bend routing
        forcePitchBendToChannel1 = defaults.bool(forKey: forcePitchBendToChannel1Key)
        legacyExpressionAffectChordTargets = defaults.bool(forKey: legacyExpressionAffectChordTargetsKey)
        
        // Load panic CC mapping
        if defaults.object(forKey: panicCCKey) != nil {
            let savedValue = defaults.integer(forKey: panicCCKey)
            panicCC = savedValue == -1 ? nil : savedValue
        }
        panicCCChannel = defaults.integer(forKey: panicCCChannelKey)
        panicCCSourceName = defaults.string(forKey: panicCCSourceNameKey)
    }

    private func scheduleSettingsSave(_ group: SettingsGroup) {
        guard !isLoadingSettings else { return }

        let isAlreadyScheduled = !unsavedSettings.isEmpty
        unsavedSettings.insert(group)
        guard !isAlreadyScheduled else { return }

        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
            self?.flushPendingSettings()
        }
    }

    /// Writes any scheduled settings save now.
    func flushPendingSettings() {
        let groups = unsavedSettings
        unsavedSettings.removeAll()

        if groups.contains(.chordPad) { saveChordPadSettings() }
        if groups.contains(.output) { saveOutputSettings() }
    }

    private func saveChordPadSettings() {
        defaults.set(chordZoneChannel, forKey: chordZoneChannelKey)
        defaults.set(singleNoteZoneChannel, forKey: singleNoteZoneChannelKey)
        defaults.set(chordPadSourceName, forKey: chordPadSourceNameKey)

        if let data = try? JSONEncoder().encode(chordMapping) {
            defaults.set(data, forKey: chordMappingKey)
        }

        defaults.set(chordPadPerformanceMode.rawValue, forKey: chordPadPerformanceModeKey)
        defaults.set(chordPadStrumIntervalMs, forKey: chordPadStrumIntervalMsKey)
        defaults.set(chordPadArpPattern.rawValue, forKey: chordPadArpPatternKey)
        defaults.set(chordPadArpRate.rawValue, forKey: chordPadArpRateKey)
        defaults.set(chordPadNoteCount.rawValue, forKey: chordPadNoteCountKey)
        
        // Save expression axes (new dynamic system)
        defaults.set(expressionSourceName, forKey: expressionSourceNameKey)
        if let data = try? JSONEncoder().encode(expressionAxes) {
            defaults.set(data, forKey: expressionAxesKey)
        }
        
        // Save legacy global expression settings (axis 1)
        defaults.set(globalExpressionSourceName, forKey: globalExpressionSourceNameKey)
        defaults.set(globalExpressionInputCC, forKey: globalExpressionInputCCKey)
        defaults.set(globalExpressionInputChannel, forKey: globalExpressionInputChannelKey)
        defaults.set(globalExpressionOutputCC, forKey: globalExpressionOutputCCKey)
        defaults.set(globalExpressionEnabled, forKey: globalExpressionEnabledKey)
        
        // Save global expression settings (axis 2)
        defaults.set(globalExpression2InputCC, forKey: globalExpression2InputCCKey)
        defaults.set(globalExpression2InputChannel, forKey: globalExpression2InputChannelKey)
        defaults.set(globalExpression2OutputCC, forKey: globalExpression2OutputCCKey)
        defaults.set(globalExpression2Enabled, forKey: globalExpression2EnabledKey)
        defaults.set(globalExpression2Invert, forKey: globalExpression2InvertKey)
        
        // Save global expression settings (axis 3)
        defaults.set(globalExpression3InputCC, forKey: globalExpression3InputCCKey)
        defaults.set(globalExpression3InputChannel, forKey: globalExpression3InputChannelKey)
        defaults.set(globalExpression3OutputCC, forKey: globalExpression3OutputCCKey)
        defaults.set(globalExpression3Enabled, forKey: globalExpression3EnabledKey)
        defaults.set(globalExpression3OutputPitchBend, forKey: globalExpression3OutputPitchBendKey)
        defaults.set(globalExpression3PitchBendDown, forKey: globalExpression3PitchBendDownKey)
        defaults.set(globalExpression3Scale, forKey: globalExpression3ScaleKey)
        
        // Save global expression settings (axis 4)
        defaults.set(globalExpression4InputCC, forKey: globalExpression4InputCCKey)
        defaults.set(globalExpression4InputChannel, forKey: globalExpression4InputChannelKey)
        defaults.set(globalExpression4OutputCC, forKey: globalExpression4OutputCCKey)
        defaults.set(globalExpression4Enabled, forKey: globalExpression4EnabledKey)
        defaults.set(globalExpression4OutputPitchBend, forKey: globalExpression4OutputPitchBendKey)
        defaults.set(globalExpression4PitchBendDown, forKey: globalExpression4PitchBendDownKey)
        defaults.set(globalExpression4Scale, forKey: globalExpression4ScaleKey)
        
        // Save ramp settings
        defaults.set(globalExpressionRampTime, forKey: globalExpressionRampTimeKey)
        defaults.set(globalExpression2RampTime, forKey: globalExpression2RampTimeKey)
        
        // Save pitch bend routing
        defaults.set(forcePitchBendToChannel1, forKey: forcePitchBendToChannel1Key)
        defaults.set(legacyExpressionAffectChordTargets, forKey: legacyExpressionAffectChordTargetsKey)
        
        // Save panic CC mapping
        defaults.set(panicCC ?? -1, forKey: panicCCKey)
        defaults.set(panicCCChannel, forKey: panicCCChannelKey)
        defaults.set(panicCCSourceName, forKey: panicCCSourceNameKey)
    }

    // MARK: - Output Settings Persistence

    private func loadOutputSettings() {
        isLoadingSettings = true
        defer { isLoadingSettings = false }

        savedDestinationName = defaults.string(forKey: selectedDestinationKey)

        if defaults.object(forKey: externalMIDIChannelKey) != nil {
            externalMIDIChannel = defaults.integer(forKey: externalMIDIChannelKey)
        }

        isExternalTempoSyncEnabled = defaults.bool(forKey: externalTempoSyncEnabledKey)
        if defaults.object(forKey: tapTempoCCKey) != nil {
            tapTempoCC = defaults.integer(forKey: tapTempoCCKey)
        }

        // Assigning this also configures the network session
        if defaults.bool(forKey: networkSessionEnabledKey) {
            isNetworkSessionEnabled = true
        }
    }

    private func saveOutputSettings() {
        defaults.set(externalMIDIChannel, forKey: externalMIDIChannelKey)
        defaults.set(isNetworkSessionEnabled, forKey: networkSessionEnabledKey)
        defaults.set(isExternalTempoSyncEnabled, forKey: externalTempoSyncEnabledKey)
        defaults.set(tapTempoCC, forKey: tapTempoCCKey)

        // Save selected destination by name (endpoints can change between launches)
        defaults.set(savedDestinationName, forKey: selectedDestinationKey)
    }

    /// Matches the saved name against the devices present now. The name is kept while its device
    /// is offline (especially Bluetooth), so the destination comes back when the device does.
    private func restoreSelectedDestination() {
        let matches = availableDestinations.filter { $0.name == savedDestinationName }
        let isAlreadySelected = matches.contains { $0.endpoint == selectedDestinationEndpoint }
        let restored = isAlreadySelected ? selectedDestinationEndpoint : matches.first?.endpoint
        guard restored != selectedDestinationEndpoint else { return }

        isRestoringDestination = true
        selectedDestinationEndpoint = restored
        isRestoringDestination = false
    }

    deinit {
        // Note: teardownMIDI requires MainActor but deinit is nonisolated
        // CoreMIDI cleanup handled when the MIDIClientRef is deallocated
    }
    
    func setAudioEngine(_ engine: AudioEngine) {
        self.audioEngine = engine
    }
    
    // MARK: - MIDI Setup
    
    private func setupMIDI() {
        var status: OSStatus
        
        // Create MIDI client
        status = MIDIClientCreateWithBlock("Keyframe Performance" as CFString, &midiClient) { [weak self] notification in
            self?.handleMIDINotification(notification)
        }
        
        guard status == noErr else {
            startupFailure = .service(status)
            print("MIDIEngine: Failed to create client: \(status)")
            return
        }
        
        // Create input port
        status = MIDIInputPortCreateWithProtocol(
            midiClient,
            "Input" as CFString,
            ._1_0,
            &inputPort
        ) { [weak self] eventList, srcConnRefCon in
            let messages = Self.extractChannelVoiceMessages(from: eventList)
            guard !messages.isEmpty else { return }

            // srcConnRefCon is the endpoint ref we passed when connecting. Its name is looked up
            // on the main actor, because this block runs on a CoreMIDI thread.
            let endpoint = srcConnRefCon.map { MIDIEndpointRef(truncatingIfNeeded: UInt(bitPattern: $0)) }

            // The main queue keeps packets in order, which separate Tasks do not promise.
            DispatchQueue.main.async {
                self?.receive(messages, from: endpoint)
            }
        }
        
        guard status == noErr else {
            startupFailure = .input(status)
            print("MIDIEngine: Failed to create input port: \(status)")
            return
        }

        // Create output port for external MIDI
        status = MIDIOutputPortCreate(
            midiClient,
            "Output" as CFString,
            &outputPort
        )

        guard status == noErr else {
            startupFailure = .output(status)
            print("MIDIEngine: Failed to create output port: \(status)")
            return
        }

        isInitialized = true
        connectToAllSources()
        refreshDestinations()
    }
    
    private func teardownMIDI() {
        if inputPort != 0 {
            MIDIPortDispose(inputPort)
        }
        if outputPort != 0 {
            MIDIPortDispose(outputPort)
        }
        if midiClient != 0 {
            MIDIClientDispose(midiClient)
        }
    }
    
    // MARK: - MIDI Notifications
    
    private func handleMIDINotification(_ notification: UnsafePointer<MIDINotification>) {
        let messageID = notification.pointee.messageID
        
        if messageID == .msgSetupChanged {
            DispatchQueue.main.async { [weak self] in
                self?.connectToAllSources()
                self?.refreshDestinations()
            }
        }
    }
    
    // MARK: - Source Management
    
    /// Connect to all available MIDI sources
    func connectToAllSources() {
        guard isInitialized else { return }
        
        var names: [MIDIEndpointRef: String] = [:]
        var sources: [MIDISourceInfo] = []
        let sourceCount = MIDIGetNumberOfSources()
        
        for i in 0..<sourceCount {
            let source = MIDIGetSource(i)
            let name = getEndpointName(source) ?? "Unknown"
            
            names[source] = name
            
            // Connect to this source, passing the endpoint as the connection reference
            // This lets us identify which source sent each message
            let refCon = UnsafeMutableRawPointer(bitPattern: Int(source))
            let status = MIDIPortConnectSource(inputPort, source, refCon)
            
            if status == noErr {
                let info = MIDISourceInfo(
                    endpoint: source,
                    name: name,
                    isConnected: true
                )
                sources.append(info)
            }
        }
        
        updateSourceNames(names)

        DispatchQueue.main.async { [weak self] in
            self?.connectedSources = sources
        }
    }

    /// Replace the source names, releasing whatever a source that went away was still holding
    func updateSourceNames(_ names: [MIDIEndpointRef: String]) {
        let vanished = sourceNameMap.filter { names[$0.key] != $0.value }
        sourceNameMap = names

        for sourceName in Set(vanished.values) {
            releaseEverythingHeld(by: sourceName)
        }
    }
    
    private func getEndpointName(_ endpoint: MIDIEndpointRef) -> String? {
        var name: Unmanaged<CFString>?
        let status = MIDIObjectGetStringProperty(endpoint, kMIDIPropertyName, &name)

        if status == noErr, let name = name {
            return name.takeRetainedValue() as String
        }
        return nil
    }

    // MARK: - Destination Management

    /// Scan for available MIDI output destinations
    func refreshDestinations() {
        #if DEBUG && targetEnvironment(simulator)
        if Walkthrough.enabled {
            // A scan in the unplugged-rack exercise simulates plugging it back in.
            if Walkthrough.scenario == "offline" {
                availableDestinations = [MIDIDestinationInfo(endpoint: 7, name: "Tour rack")]
            }
            restoreSelectedDestination()
            return
        }
        #endif
        var destinations: [MIDIDestinationInfo] = []
        let destinationCount = MIDIGetNumberOfDestinations()

        for i in 0..<destinationCount {
            let destination = MIDIGetDestination(i)
            let name = getEndpointName(destination) ?? "Unknown"

            let info = MIDIDestinationInfo(
                endpoint: destination,
                name: name
            )
            destinations.append(info)
        }

        DispatchQueue.main.async { [weak self] in
            self?.availableDestinations = destinations
            self?.restoreSelectedDestination()
        }
    }

    /// Configure Network MIDI session
    private func configureNetworkSession() {
        #if DEBUG && targetEnvironment(simulator)
        if Walkthrough.enabled { return }
        #endif
        let networkSession = MIDINetworkSession.default()

        networkSession.isEnabled = isNetworkSessionEnabled
        networkSession.connectionPolicy = isNetworkSessionEnabled ? .anyone : .noOne

        // Refresh destinations to include/exclude network endpoints
        refreshDestinations()
    }

    // MARK: - External MIDI Output

    /// Send external MIDI messages to the configured destination
    /// These messages are output only and do not affect internal app state
    func sendExternalMIDIMessages(_ messages: [ExternalMIDIMessage]) {
        guard let destination = selectedDestinationEndpoint else { return }
        guard outputPort != 0 else { return }

        for message in messages {
            sendMIDIMessage(message, to: destination)
        }
    }

    private func sendMIDIMessage(_ message: ExternalMIDIMessage, to destination: MIDIEndpointRef) {
        let channel = UInt8(externalMIDIChannel - 1)  // Convert to 0-indexed

        let midiBytes: [UInt8]
        switch message.type {
        case .noteOn:
            midiBytes = [
                0x90 | channel,
                UInt8(message.data1),
                UInt8(message.data2)
            ]
        case .noteOff:
            midiBytes = [
                0x80 | channel,
                UInt8(message.data1),
                UInt8(message.data2)
            ]
        case .controlChange:
            midiBytes = [
                0xB0 | channel,
                UInt8(message.data1),
                UInt8(message.data2)
            ]
        case .programChange:
            midiBytes = [
                0xC0 | channel,
                UInt8(message.data1)
            ]
        }

        var packetList = MIDIPacketList()
        var packet = MIDIPacketListInit(&packetList)
        packet = MIDIPacketListAdd(&packetList, MemoryLayout<MIDIPacketList>.size, packet, 0, midiBytes.count, midiBytes)

        let status = MIDISend(outputPort, destination, &packetList)
        if status != noErr {
            print("MIDIEngine: Failed to send MIDI message: \(status)")
        }
    }

    /// Send tap tempo to external device (e.g., Helix) via CC messages
    /// Sends multiple taps at the correct interval for Helix to average
    func sendTapTempo(bpm: Int) {
        guard isExternalTempoSyncEnabled else { return }
        guard let destination = selectedDestinationEndpoint else { return }
        guard outputPort != 0 else { return }

        let channel = UInt8(externalMIDIChannel - 1)
        let ccNumber = UInt8(tapTempoCC)
        let midiBytes: [UInt8] = [0xB0 | channel, ccNumber, 127]

        // Calculate interval in host time units for precise scheduling
        let intervalSeconds = 60.0 / Double(bpm)
        let intervalHostTime = secondsToHostTime(intervalSeconds)
        let now = mach_absolute_time()

        // Schedule 8 taps for better averaging on Helix
        let numTaps = 8

        // Use heap buffer for packets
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
    }

    /// Convert seconds to host time units (mach_absolute_time)
    private func secondsToHostTime(_ seconds: Double) -> UInt64 {
        var timebaseInfo = mach_timebase_info_data_t()
        mach_timebase_info(&timebaseInfo)
        let nanoseconds = seconds * 1_000_000_000
        return UInt64(nanoseconds * Double(timebaseInfo.denom) / Double(timebaseInfo.numer))
    }

    // MARK: - MIDI Event Processing

    nonisolated static func extractChannelVoiceMessages(from eventList: UnsafePointer<MIDIEventList>) -> [MIDIChannelVoiceMessage] {
        var messages: [MIDIChannelVoiceMessage] = []
        for packet in eventList.unsafeSequence() {
            let words = UnsafeRawPointer(packet)
                .advanced(by: MemoryLayout<MIDIEventPacket>.offset(of: \.words)!)
                .assumingMemoryBound(to: UInt32.self)
            messages += channelVoiceMessages(in: UnsafeBufferPointer(start: words, count: Int(packet.pointee.wordCount)))
        }
        return messages
    }

    /// Length in words of a Universal MIDI Packet, by message type
    nonisolated private static let umpWordCounts = [1, 1, 1, 2, 2, 4, 1, 1, 2, 2, 2, 3, 3, 4, 4, 4]

    /// Decodes the MIDI 1.0 channel voice messages in a UMP stream. Everything else is stepped
    /// over whole, so SysEx and other payload words are never mistaken for notes.
    nonisolated static func channelVoiceMessages(in words: some RandomAccessCollection<UInt32>) -> [MIDIChannelVoiceMessage] {
        var messages: [MIDIChannelVoiceMessage] = []
        var index = words.startIndex

        while index < words.endIndex {
            let word = words[index]
            let messageType = Int(word >> 28)

            if messageType == 0x2 {
                messages.append(MIDIChannelVoiceMessage(
                    status: UInt8((word >> 16) & 0xFF),
                    data1: UInt8((word >> 8) & 0x7F),
                    data2: UInt8(word & 0x7F)
                ))
            }

            guard let next = words.index(index, offsetBy: umpWordCounts[messageType], limitedBy: words.endIndex) else { break }
            index = next
        }

        return messages
    }

    /// Handle messages from a CoreMIDI source (nil if CoreMIDI did not identify one)
    func receive(_ messages: [MIDIChannelVoiceMessage], from endpoint: MIDIEndpointRef?) {
        var sourceName: String?
        if let endpoint {
            // A source missing from the map was just disconnected and its notes were released.
            // Playing its last packets now would leave notes that nothing can release.
            guard let name = sourceNameMap[endpoint] else { return }
            sourceName = name
        }

        for message in messages {
            handleChannelVoiceMessage(status: message.status, data1: message.data1, data2: message.data2, sourceName: sourceName)
        }
    }

    private func handleChannelVoiceMessage(status: UInt8, data1: UInt8, data2: UInt8, sourceName: String?) {
        let messageType = status & 0xF0
        let channel = status & 0x0F

        scheduleActivityUpdate()

        switch messageType {
        case 0x90: // Note On
            if data2 > 0 {
                processNoteOn(note: data1, velocity: data2, channel: channel, sourceName: sourceName)
            } else {
                processNoteOff(note: data1, channel: channel, sourceName: sourceName)
            }

        case 0x80: // Note Off
            processNoteOff(note: data1, channel: channel, sourceName: sourceName)

        case 0xA0: // Poly Pressure
            processPolyPressure(note: data1, pressure: data2, channel: channel, sourceName: sourceName)

        case 0xB0: // Control Change
            processCC(cc: data1, value: data2, channel: channel, sourceName: sourceName)

        case 0xC0: // Program Change
            _ = onProgramChange?(Int(data1), Int(channel) + 1, sourceName)

        case 0xD0: // Channel Pressure
            processChannelPressure(data1, channel: channel, sourceName: sourceName)

        case 0xE0: // Pitch Bend
            processPitchBend(lsb: data1, msb: data2, channel: channel, sourceName: sourceName)

        default:
            break
        }
    }
    
    // MARK: - Note Processing
    
    /// Check if a channel strip should receive MIDI from the given source and channel
    private func channelAcceptsMIDI(_ strip: ChannelStrip, sourceName: String?, midiChannel: Int) -> Bool {
        // "__none__" means explicitly disabled - don't accept any MIDI
        if strip.midiSourceName == "__none__" {
            return false
        }

        // Check MIDI channel (0 = omni/all channels)
        let channelMatches = strip.midiChannel == 0 || strip.midiChannel == midiChannel

        // Check MIDI source (nil = any source)
        let sourceMatches = strip.midiSourceName == nil || strip.midiSourceName == sourceName

        return channelMatches && sourceMatches
    }
    
    private func processNoteOn(note: UInt8, velocity: UInt8, channel: UInt8, sourceName: String?) {
        let midiChannel = Int(channel) + 1  // Convert to 1-based

        if isControlBindingLearning {
            let input = ControlMIDIInput(messageType: .noteOn, number: Int(note), channel: midiChannel, sourceName: sourceName)
            learn(input, value: velocity)
            return
        }

        if applyControlBindings(
            messageType: .noteOn,
            number: Int(note),
            rawValue: Int(velocity),
            channel: midiChannel,
            sourceName: sourceName,
            isRelease: false
        ) {
            return
        }

        if guitarSwitch(.noteOn, note, velocity, midiChannel, sourceName) { return }

        // MIDI Learn mode - intercept note and call callback
        if isLearningMode {
            DispatchQueue.main.async { [weak self] in
                self?.onNoteLearn?(Int(note), midiChannel, sourceName)
            }
            return
        }

        // Note-driven fader control callback. The receiver decides whether the note is mapped.
        DispatchQueue.main.async { [weak self] in
            self?.onVolumeNoteControl?(Int(note), Int(velocity), midiChannel, sourceName)
        }

        // Song trigger (checked before instrument routing, so the trigger note does not sound)
        if onSongTrigger?(Int(note), midiChannel, sourceName) == true {
            consumedNotes.insert(noteTrackingKey(sourceName: sourceName, channel: channel, note: note))
            return
        }

        // Check if this is from the ChordPad controller
        // Requires a specific source (no "any" source allowed)
        guard let chordPadSource = chordPadSourceName else {
            // No ChordPad configured, route to normal channels
            routeToInstrumentChannels(note: note, velocity: velocity, channel: channel, sourceName: sourceName)
            return
        }

        if chordPadSource == sourceName {
            // This is from the ChordPad controller - check if it matches chord or single note channel

            // Check for single note zone (secondary zone) first
            let singleNoteChannelMatches = singleNoteZoneChannel == 0 || midiChannel == singleNoteZoneChannel
            if singleNoteChannelMatches && chordMapping.isSecondaryZoneNote(note) {
                processSecondaryZoneNote(note: note, velocity: velocity, channel: channel, sourceName: sourceName)
                return
            }

            // Check for chord zone
            let chordChannelMatches = chordZoneChannel == 0 || midiChannel == chordZoneChannel
            if chordChannelMatches && chordMapping.buttonMap[Int(note)] != nil {
                processChordTrigger(note: note, velocity: velocity, channel: channel, sourceName: sourceName)
                return
            }

            // Note is from ChordPad but not mapped - don't pass through
            return
        }

        // Not from ChordPad, route to normal instrument channels
        routeToInstrumentChannels(note: note, velocity: velocity, channel: channel, sourceName: sourceName)
    }

    /// Route a note to instrument channels based on MIDI source/channel filtering
    private func routeToInstrumentChannels(note: UInt8, velocity: UInt8, channel: UInt8, sourceName: String?) {
        let midiChannel = Int(channel) + 1

        // Find target channel(s) that accept this source + channel
        let targetChannels = channelStrips.filter { strip in
            channelAcceptsMIDI(strip, sourceName: sourceName, midiChannel: midiChannel)
        }

        // Create key for tracking this note (using stable string key, not hash)
        let sourceKey = noteTrackingKey(sourceName: sourceName, channel: channel, note: note)

        // Some controllers can emit duplicate Note-On events for a still-held key.
        // Flush whatever this exact input note already holds first, so ref-counting
        // cannot drift upward and leave the note hanging forever.
        releaseTrackedNotes(for: sourceKey)

        // Track the note even if nothing sounds, so its note-off matches this entry exactly
        activeNotes[sourceKey] = [:]

        for targetChannel in targetChannels {
            let processedNotes: [UInt8]

            if targetChannel.scaleFilterEnabled && isScaleFilterEnabled {
                processedNotes = applyScaleFilter(note: note)
            } else {
                processedNotes = [note]
            }

            // Reference counting allows multiple inputs to map to the same output note
            // (e.g., Bb and B both -> B). Note-On is always sent, for retriggers.
            // The MIDI channel is passed through for MPE support.
            for transposedNote in transposed(processedNotes, by: currentTransposeSemitones, for: targetChannel) {
                sendTrackedNoteOn(sourceKey: sourceKey, targetChannel: targetChannel, note: transposedNote, velocity: velocity, midiChannel: channel)
            }
        }

        let src = sourceName ?? "?"
        updateLastMessage("\(src): Note \(note) vel \(velocity) ch \(channel + 1)")
    }
    
    private func processNoteOff(note: UInt8, channel: UInt8, sourceName: String?) {
        let midiChannel = Int(channel) + 1
        if applyControlBindings(
            messageType: .noteOn,
            number: Int(note),
            rawValue: 0,
            channel: midiChannel,
            sourceName: sourceName,
            isRelease: true
        ) {
            return
        }

        if guitarSwitch(.noteOn, note, 0, midiChannel, sourceName) { return }
        let exactSourceKey = noteTrackingKey(sourceName: sourceName, channel: channel, note: note)
        let wasConsumed = consumedNotes.remove(exactSourceKey) != nil

        if activeNotes[exactSourceKey] != nil {
            releaseTrackedNotes(for: exactSourceKey)
            return
        }

        // A song trigger never sounded. ChordPad notes that weren't mapped were dropped in
        // processNoteOn, so there is nothing to look for either.
        let isChordPadSource = chordPadSourceName != nil && chordPadSourceName == sourceName
        guard !wasConsumed && !isChordPadSource else { return }

        // Some controllers send the note-off on another MIDI channel. Only ever match the same
        // source: another controller may be holding this note.
        let fallbackKeys = matchingSourceKeys(sourceName: sourceName, note: note)
        if fallbackKeys.count == 1, let matchedKey = fallbackKeys.first {
            releaseTrackedNotes(for: matchedKey)
        }
    }

    private func processCC(cc: UInt8, value: UInt8, channel: UInt8, sourceName: String?) {
        let midiChannel = Int(channel) + 1
        let isPedal = Self.pedalCCs.contains(cc)

        let control = PedalControl(sourceName: sourceName, channel: channel, inputCC: cc)

        // A pedal that was held before its routing or mapping changed must still come up
        movedPedals.removeAll(keepingCapacity: true)
        defer {
            if value == 0 {
                for strip in channelStrips {
                    for (cc, holder) in strip.heldPedals
                    where holder == control && !movedPedals.contains(MovedPedal(channelId: strip.id, cc: cc, control: control)) {
                        movePedal(cc, to: 0, from: control, on: strip)
                    }
                }
            }
        }

        if isControlBindingLearning {
            let input = ControlMIDIInput(messageType: .controlChange, number: Int(cc), channel: midiChannel, sourceName: sourceName)
            learn(input, value: value)
            return
        }

        if applyControlBindings(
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

        // CC Learn mode - intercept CC and call callback
        if isCCLearningMode {
            DispatchQueue.main.async { [weak self] in
                self?.onCCLearn?(Int(cc), midiChannel, sourceName)
            }
            return
        }
        
        // Check for panic CC trigger (value > 0 to trigger, like a button press)
        if let mappedPanicCC = panicCC,
           Int(cc) == mappedPanicCC,
           value > 0,
           (panicCCChannel == 0 || midiChannel == panicCCChannel),
           (panicCCSourceName == nil || panicCCSourceName == sourceName) {
            panicAllNotesOff()
            return
        }

        if guitarSwitch(.controlChange, cc, value, midiChannel, sourceName) { return }

        // Fader control callback (for mapped CC controls)
        DispatchQueue.main.async { [weak self] in
            self?.onFaderControl?(Int(cc), Int(value), midiChannel, sourceName)
        }

        // Helper to check if channel matches (0 = any)
        func channelMatches(_ requiredChannel: Int) -> Bool {
            requiredChannel == 0 || midiChannel == requiredChannel
        }
        
        // Check dynamic expression axes first
        for axis in expressionAxes where axis.enabled {
            // Determine source to match (axis-specific or global)
            let axisSource = axis.sourceName ?? expressionSourceName
            
            // Source matching: if axisSource is set, require exact match; otherwise accept any source
            let sourceMatches: Bool
            if let requiredSource = axisSource {
                sourceMatches = (sourceName == requiredSource)
            } else {
                sourceMatches = true  // No source filter = accept from any source
            }
            
            guard sourceMatches,
                  Int(cc) == axis.inputCC,
                  channelMatches(axis.inputChannel) else {
                continue
            }
            
            // Apply scale and invert
            var scaledValue = Int(Double(value) * axis.scale)
            if axis.invert {
                scaledValue = 127 - scaledValue
            }
            
            let skipChordTargets = !axis.affectChordTargets
            for strip in channelStrips where isPlayable(strip) && (!strip.isChordPadTarget || !skipChordTargets) {
                if axis.outputAsPitchBend {
                    // Convert to pitch bend from center
                    let maxBend = Int(8191.0 * axis.scale)
                    let pitchBendValue: Int
                    if axis.pitchBendDown {
                        pitchBendValue = 8192 - (scaledValue * maxBend / 127)
                    } else {
                        pitchBendValue = 8192 + (scaledValue * maxBend / 127)
                    }
                    let lsb = UInt8(max(0, min(16383, pitchBendValue)) & 0x7F)
                    let msb = UInt8((max(0, min(16383, pitchBendValue)) >> 7) & 0x7F)
                    sendRaw([0xE0, lsb, msb], to: strip)
                } else {
                    sendExpression(UInt8(axis.outputCC), value: UInt8(max(0, min(127, scaledValue))), from: control, to: strip)
                }
            }
            
            let src = sourceName ?? "?"
            updateLastMessage("\(src): \(axis.name) = \(scaledValue)")
            return
        }
        
        let legacySkipChords = !legacyExpressionAffectChordTargets

        // Check for legacy global expression routing (axis 1)
        if globalExpressionEnabled,
           let expressionSource = globalExpressionSourceName,
           sourceName == expressionSource,
           Int(cc) == globalExpressionInputCC,
           channelMatches(globalExpressionInputChannel) {
            let outputCC = UInt8(globalExpressionOutputCC)

            // If ramping is enabled, set target and let timer handle output
            if globalExpressionRampTime > 0 {
                axis1TargetValue = Double(value)
                axis1Control = Self.rampControl(axis: 1, sourceName: sourceName)
            } else {
                // Immediate output
                for strip in channelStrips where isPlayable(strip) && (!strip.isChordPadTarget || !legacySkipChords) {
                    sendExpression(outputCC, value: value, from: control, to: strip)
                }
            }
            let src = sourceName ?? "?"
            updateLastMessage("\(src): Global CC\(cc)→CC\(outputCC) = \(value)")
            return
        }

        // Check for global expression routing (axis 2)
        if globalExpression2Enabled,
           let expressionSource = globalExpressionSourceName,
           sourceName == expressionSource,
           Int(cc) == globalExpression2InputCC,
           channelMatches(globalExpression2InputChannel) {
            let outputCC = UInt8(globalExpression2OutputCC)

            // If ramping is enabled, set target and let timer handle output
            if globalExpression2RampTime > 0 {
                axis2TargetValue = Double(value)
                axis2Control = Self.rampControl(axis: 2, sourceName: sourceName)
            } else {
                // Immediate output
                let outputValue = globalExpression2Invert ? (127 - value) : value
                for strip in channelStrips where isPlayable(strip) && (!strip.isChordPadTarget || !legacySkipChords) {
                    sendExpression(outputCC, value: outputValue, from: control, to: strip)
                }
            }
            let src = sourceName ?? "?"
            let invertLabel = globalExpression2Invert ? "~" : ""
            updateLastMessage("\(src): Global CC\(cc)→\(invertLabel)CC\(outputCC) = \(value)")
            return
        }

        // Check for global expression routing (axis 3 - can output as pitch bend)
        if globalExpression3Enabled,
           let expressionSource = globalExpressionSourceName,
           sourceName == expressionSource,
           Int(cc) == globalExpression3InputCC,
           channelMatches(globalExpression3InputChannel) {
            // Apply scale to reduce range (for subtle vibrato)
            let scaledValue = Int(Double(value) * globalExpression3Scale)

            for strip in channelStrips where isPlayable(strip) && (!strip.isChordPadTarget || !legacySkipChords) {
                if globalExpression3OutputPitchBend {
                    // Convert CC value (0-127) to pitch bend from center
                    // Scale reduces the range: 1.0 = full ±8192, 0.1 = subtle ±819
                    let maxBend = Int(8191.0 * globalExpression3Scale)
                    let pitchBendValue: Int
                    if globalExpression3PitchBendDown {
                        // Down from center: value 0 = center (8192), value 127 = min
                        pitchBendValue = 8192 - (scaledValue * maxBend / 127)
                    } else {
                        // Up from center: value 0 = center (8192), value 127 = max
                        pitchBendValue = 8192 + (scaledValue * maxBend / 127)
                    }
                    let lsb = UInt8(max(0, min(16383, pitchBendValue)) & 0x7F)
                    let msb = UInt8((max(0, min(16383, pitchBendValue)) >> 7) & 0x7F)
                    sendRaw([0xE0, lsb, msb], to: strip)
                } else {
                    sendExpression(UInt8(globalExpression3OutputCC), value: UInt8(scaledValue), from: control, to: strip)
                }
            }
            let src = sourceName ?? "?"
            let scalePercent = Int(globalExpression3Scale * 100)
            let outputLabel = globalExpression3OutputPitchBend ? (globalExpression3PitchBendDown ? "PB↓" : "PB↑") : "CC\(globalExpression3OutputCC)"
            updateLastMessage("\(src): CC\(cc)→\(outputLabel)@\(scalePercent)% = \(scaledValue)")
            return
        }

        // Check for global expression routing (axis 4 - can output as pitch bend)
        if globalExpression4Enabled,
           let expressionSource = globalExpressionSourceName,
           sourceName == expressionSource,
           Int(cc) == globalExpression4InputCC,
           channelMatches(globalExpression4InputChannel) {
            // Apply scale to reduce range
            let scaledValue = Int(Double(value) * globalExpression4Scale)

            for strip in channelStrips where isPlayable(strip) && (!strip.isChordPadTarget || !legacySkipChords) {
                if globalExpression4OutputPitchBend {
                    // Convert CC value (0-127) to pitch bend from center
                    let maxBend = Int(8191.0 * globalExpression4Scale)
                    let pitchBendValue: Int
                    if globalExpression4PitchBendDown {
                        pitchBendValue = 8192 - (scaledValue * maxBend / 127)
                    } else {
                        pitchBendValue = 8192 + (scaledValue * maxBend / 127)
                    }
                    let lsb = UInt8(max(0, min(16383, pitchBendValue)) & 0x7F)
                    let msb = UInt8((max(0, min(16383, pitchBendValue)) >> 7) & 0x7F)
                    sendRaw([0xE0, lsb, msb], to: strip)
                } else {
                    sendExpression(UInt8(globalExpression4OutputCC), value: UInt8(scaledValue), from: control, to: strip)
                }
            }
            let src = sourceName ?? "?"
            let scalePercent = Int(globalExpression4Scale * 100)
            let outputLabel = globalExpression4OutputPitchBend ? (globalExpression4PitchBendDown ? "PB↓" : "PB↑") : "CC\(globalExpression4OutputCC)"
            updateLastMessage("\(src): CC\(cc)→\(outputLabel)@\(scalePercent)% = \(scaledValue)")
            return
        }

        // Don't forward CCs from the ChordPad source to normal instrument channels.
        // ChordPad notes are already intercepted by processNoteOn; forwarding CCs
        // (especially CC 120/123 All Notes/Sound Off) would kill notes on other channels.
        if let chordPadSource = chordPadSourceName, chordPadSource == sourceName {
            return
        }

        let targetChannels = channelStrips.filter { strip in
            channelAcceptsMIDI(strip, sourceName: sourceName, midiChannel: midiChannel)
                || (isPedal && strip.isPedalHeld(cc, by: control))
        }

        for targetChannel in targetChannels {
            if isPedal {
                movePedal(cc, to: value, from: control, on: targetChannel)
            } else {
                sendCC(cc, value: value, to: targetChannel)
            }
        }

        let src = sourceName ?? "?"
        updateLastMessage("\(src): CC \(cc) = \(value) ch \(channel + 1)")
    }

    // MARK: - Unified Control Binding Execution

    /// Executes every action in the matching binding. Returning true means the MIDI
    /// event is consumed and should not also be routed into an instrument.
    private func applyControlBindings(
        messageType: ControlMIDIMessageType,
        number: Int,
        rawValue: Int,
        channel: Int,
        sourceName: String?,
        isRelease: Bool
    ) -> Bool {
        let bindings = sessionStore.controlBindings.filter { binding in
            binding.isEnabled &&
            binding.input.messageType == messageType &&
            binding.input.number == number &&
            (binding.input.channel == nil || binding.input.channel == channel) &&
            (binding.input.sourceName == nil || binding.input.sourceName == sourceName)
        }

        guard !bindings.isEmpty else { return false }

        for binding in bindings {
            guard let value = controlValue(for: binding, rawValue: rawValue, isRelease: isRelease) else { continue }
            execute(binding.actions, normalizedValue: value)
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

        for action in actions {
            guard let channelIndex = sessionStore.currentSession.channels.firstIndex(where: { $0.id == action.channelId }),
                  let channel = channelStrips.first(where: { $0.id == action.channelId }) else { continue }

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
                guard let pluginId = action.pluginId,
                      let effectIndex = channel.effectIndex(id: pluginId) else { continue }
                _ = channel.setEffectParameter(
                    at: effectIndex,
                    keyPath: action.parameterKeyPath,
                    fallbackAddress: action.parameterAddress,
                    normalizedValue: value,
                    outputMinimum: action.outputMinimum,
                    outputMaximum: action.outputMaximum
                )

            case .pluginEnabled:
                guard let pluginId = action.pluginId,
                      let effectIndex = channel.effectIndex(id: pluginId),
                      let savedIndex = sessionStore.currentSession.channels[channelIndex].effects.firstIndex(where: { $0.id == pluginId }) else { continue }
                let enabled = value >= 0.5
                channel.setEffectBypassed(!enabled, at: effectIndex)
                sessionStore.currentSession.channels[channelIndex].effects[savedIndex].isBypassed = !enabled

            case .pluginVisibility:
                guard let pluginId = action.pluginId else { continue }
                onPluginVisibilityRequested?(action.channelId, pluginId, value >= 0.5)
            }
        }
    }

    private func processPitchBend(lsb: UInt8, msb: UInt8, channel: UInt8, sourceName: String?) {
        // Don't forward pitch bend from ChordPad source to instrument channels
        if let chordPadSource = chordPadSourceName, chordPadSource == sourceName {
            return
        }

        // MPE/Multi-channel sends notes on channels 2-16, with per-note pitch bend on those channels
        // The synth handles the per-channel routing internally, so we just need to forward
        // the message with the original channel intact
        let targetChannels = channelStrips.filter { strip in
            // Skip disabled channels
            if strip.midiSourceName == "__none__" {
                return false
            }
            // Must have an instrument loaded
            guard isPlayable(strip) else {
                return false
            }
            // Match by source (nil = any source)
            let stripSource = strip.midiSourceName
            let sourceMatches = stripSource == nil || stripSource == sourceName
            return sourceMatches
        }
        
        // Determine output channel: force to channel 1 (0-indexed = 0) for non-MPE synths
        let outputChannel: UInt8 = forcePitchBendToChannel1 ? 0 : channel
        
        for targetChannel in targetChannels {
            sendRaw([0xE0 | outputChannel, lsb, msb], to: targetChannel)
        }
    }
    
    // MARK: - Pressure

    private func processChannelPressure(_ pressure: UInt8, channel: UInt8, sourceName: String?) {
        // Like pitch bend, pressure from the ChordPad stays away from the instrument channels
        guard chordPadSourceName == nil || chordPadSourceName != sourceName else { return }

        for strip in channelStrips where channelAcceptsMIDI(strip, sourceName: sourceName, midiChannel: Int(channel) + 1) {
            sendRaw([0xD0 | channel, pressure], to: strip)
        }
    }

    private func processPolyPressure(note: UInt8, pressure: UInt8, channel: UInt8, sourceName: String?) {
        guard chordPadSourceName == nil || chordPadSourceName != sourceName else { return }

        // Address the notes that are sounding, which snap and transpose may have moved
        let sourceKey = noteTrackingKey(sourceName: sourceName, channel: channel, note: note)
        for (channelId, stacks) in activeNotes[sourceKey] ?? [:] {
            guard let strip = channelStrips.first(where: { $0.id == channelId }) else { continue }
            for pair in stacks.joined() {
                sendRaw([0xA0 | pair.channel, pair.note, pressure], to: strip)
            }
        }
    }

    // MARK: - Scale Filtering
    
    private func applyScaleFilter(note: UInt8) -> [UInt8] {
        switch filterMode {
        case .off:
            return [note]
        case .block:
            if ScaleEngine.isInScale(note: note, root: currentRootNote, scale: currentScaleType) {
                return [note]
            }
            return []
            
        case .snap:
            let snapped = ScaleEngine.snapToScale(note: note, root: currentRootNote, scale: currentScaleType)
            return [snapped]
        }
    }

    private func cancelPendingChordPlayback(for sourceKey: String) {
        pendingChordStrums[sourceKey]?.forEach { $0.cancel() }
        pendingChordStrums.removeValue(forKey: sourceKey)

        chordArpTimers[sourceKey]?.invalidate()
        chordArpTimers.removeValue(forKey: sourceKey)
        chordArpStates.removeValue(forKey: sourceKey)
    }

    private func ensureChordTrackingEntry(sourceKey: String, targetChannelId: UUID) {
        if activeNotes[sourceKey] == nil {
            activeNotes[sourceKey] = [:]
        }

        if activeNotes[sourceKey]?[targetChannelId] == nil {
            activeNotes[sourceKey]?[targetChannelId] = [[]]
        } else if activeNotes[sourceKey]?[targetChannelId]?.isEmpty == true {
            activeNotes[sourceKey]?[targetChannelId] = [[]]
        }
    }

    private func appendTrackedChordNote(sourceKey: String, channelId: UUID, note: UInt8, midiChannel: UInt8) {
        ensureChordTrackingEntry(sourceKey: sourceKey, targetChannelId: channelId)
        activeNotes[sourceKey]?[channelId]?[0].append((note: note, channel: midiChannel))
    }

    private func sendTrackedNoteOn(sourceKey: String, targetChannel: ChannelStrip, note: UInt8, velocity: UInt8, midiChannel: UInt8 = 0) {
        appendTrackedChordNote(sourceKey: sourceKey, channelId: targetChannel.id, note: note, midiChannel: midiChannel)

        let key = outputNoteKey(channelId: targetChannel.id, note: note, midiChannel: midiChannel)
        let holders = outputNoteRefCount[key, default: 0]
        outputNoteRefCount[key] = holders + 1
        if holders > 0 {
            // Many synths start another voice for each Note-On, and only one Note-Off will follow
            sendNoteOff(note, channel: midiChannel, to: targetChannel)
        }
        sendNoteOn(note, velocity: velocity, channel: midiChannel, to: targetChannel)
    }

    private func replaceTrackedChordNotes(sourceKey: String, targetChannel: ChannelStrip, notes: [UInt8], velocity: UInt8, midiChannel: UInt8 = 0) {
        ensureChordTrackingEntry(sourceKey: sourceKey, targetChannelId: targetChannel.id)

        let previousNotes = activeNotes[sourceKey]?[targetChannel.id]?[0] ?? []
        for pair in previousNotes {
            releaseOutputNote(pair, channelId: targetChannel.id)
        }

        activeNotes[sourceKey]?[targetChannel.id]?[0] = []

        for note in notes {
            sendTrackedNoteOn(sourceKey: sourceKey, targetChannel: targetChannel, note: note, velocity: velocity, midiChannel: midiChannel)
        }
    }

    /// Apply the song transpose and the strip's octave transpose together. A note that ends up
    /// outside the MIDI range is dropped: clamping or wrapping it would play a wrong note.
    private func transposed(_ notes: [UInt8], by semitones: Int = 0, for targetChannel: ChannelStrip) -> [UInt8] {
        let total = semitones + targetChannel.octaveTranspose * 12
        return notes.compactMap { Self.validNote(Int($0) + total) }
    }

    private static func validNote(_ note: Int) -> UInt8? {
        (0...127).contains(note) ? UInt8(note) : nil
    }

    private func chordArpIntervalSeconds() -> TimeInterval {
        let bpm = max(Double(currentBPM), 1)
        return (60.0 / bpm) * chordPadArpRate.quarterNoteMultiplier
    }

    private func nextArpNote(state: inout ChordArpState) -> UInt8? {
        let notes = state.notes
        guard !notes.isEmpty else { return nil }

        switch chordPadArpPattern {
        case .up:
            let note = notes[state.stepIndex % notes.count]
            state.stepIndex = (state.stepIndex + 1) % notes.count
            return note
        case .down:
            let descending = notes.sorted(by: >)
            let note = descending[state.stepIndex % descending.count]
            state.stepIndex = (state.stepIndex + 1) % descending.count
            return note
        case .random:
            return notes.randomElement()
        case .upDown:
            if notes.count == 1 { return notes[0] }
            let clampedIndex = min(max(state.stepIndex, 0), notes.count - 1)
            let note = notes[clampedIndex]
            if clampedIndex == notes.count - 1 {
                state.direction = -1
            } else if clampedIndex == 0 {
                state.direction = 1
            }
            state.stepIndex = clampedIndex + state.direction
            return note
        }
    }

    /// Play the next arp step. All targets share the step, so layered instruments stay together.
    func advanceArp(for sourceKey: String, velocity: UInt8) {
        guard var state = chordArpStates[sourceKey] else { return }
        let step = nextArpNote(state: &state).map { [$0] } ?? []
        chordArpStates[sourceKey] = state

        for targetChannel in channelStrips where activeNotes[sourceKey]?[targetChannel.id] != nil {
            replaceTrackedChordNotes(sourceKey: sourceKey, targetChannel: targetChannel, notes: transposed(step, for: targetChannel), velocity: velocity)
        }
    }

    // MARK: - Secondary Zone Processing (Split Controller)

    /// Process a note from the ChordPad's secondary zone
    /// These notes play scale degree notes on all Single Note Target channels
    private func processSecondaryZoneNote(note: UInt8, velocity: UInt8, channel: UInt8, sourceName: String?) {
        // Get the scale degree for this input note
        guard let degree = chordMapping.secondaryDegree(note) else { return }

        // Find all Single Note Target channels
        let targetChannels = channelStrips.filter { $0.isSingleNoteTarget }
        guard !targetChannels.isEmpty else { return }

        // Calculate the actual MIDI note from scale degree
        guard let outputNote = ScaleEngine.noteForDegree(
            degree,
            root: currentChordRootNote,
            scale: currentScaleType,
            octave: chordMapping.secondaryBaseOctave
        ) else { return }

        // Track notes and send to all targets
        let sourceKey = noteTrackingKey(sourceName: sourceName, channel: channel, note: note)

        releaseTrackedNotes(for: sourceKey)

        for targetChannel in targetChannels {
            // ChordPad routing uses channel 0 (non-MPE)
            if let transposedNote = Self.validNote(outputNote + targetChannel.octaveTranspose * 12) {
                sendTrackedNoteOn(sourceKey: sourceKey, targetChannel: targetChannel, note: transposedNote, velocity: velocity)
            }
        }

        let degreeNames = ["1", "2", "3", "4", "5", "6", "7"]
        updateLastMessage("Split: Deg \(degreeNames[degree - 1]) → Note \(outputNote)")
    }

    // MARK: - Chord Triggering

    private func processChordTrigger(note: UInt8, velocity: UInt8, channel: UInt8, sourceName: String?) {
        // Get chord notes from engine
        guard let chordNotes = ChordEngine.processChordTrigger(
            inputNote: note,
            mapping: chordMapping,
            rootNote: currentChordRootNote,
            scaleType: currentScaleType,
            baseOctave: chordMapping.baseOctave,
            noteCount: chordPadNoteCount.rawValue
        ) else {
            return
        }

        // Find the ChordPad target channels
        let targetChannels = channelStrips.filter { $0.isChordPadTarget }

        // Create key for tracking this note
        let sourceKey = noteTrackingKey(sourceName: sourceName, channel: channel, note: note)

        releaseTrackedNotes(for: sourceKey)

        switch chordPadPerformanceMode {
        case .hit:
            for targetChannel in targetChannels {
                for transposedNote in transposed(chordNotes, for: targetChannel) {
                    sendTrackedNoteOn(sourceKey: sourceKey, targetChannel: targetChannel, note: transposedNote, velocity: velocity)
                }
            }
        case .strum:
            for targetChannel in targetChannels {
                let transposedNotes = transposed(chordNotes, for: targetChannel)
                ensureChordTrackingEntry(sourceKey: sourceKey, targetChannelId: targetChannel.id)

                var workItems: [DispatchWorkItem] = []
                for (index, transposedNote) in transposedNotes.enumerated() {
                    let workItem = DispatchWorkItem { [weak self, weak targetChannel] in
                        guard let self, let targetChannel else { return }
                        self.sendTrackedNoteOn(sourceKey: sourceKey, targetChannel: targetChannel, note: transposedNote, velocity: velocity)
                    }
                    workItems.append(workItem)

                    let delay = Double(index) * chordPadStrumIntervalMs / 1000.0
                    DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: workItem)
                }

                pendingChordStrums[sourceKey, default: []].append(contentsOf: workItems)
            }
        case .arp:
            for targetChannel in targetChannels {
                ensureChordTrackingEntry(sourceKey: sourceKey, targetChannelId: targetChannel.id)
            }
            chordArpStates[sourceKey] = ChordArpState(notes: chordNotes)
            advanceArp(for: sourceKey, velocity: velocity)

            // The timer fires on the main run loop. Hopping through a Task here could play one
            // more step after the chord was released and triggered again.
            let timer = Timer.scheduledTimer(withTimeInterval: chordArpIntervalSeconds(), repeats: true) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.advanceArp(for: sourceKey, velocity: velocity)
                }
            }
            chordArpTimers[sourceKey] = timer
        }

        updateLastMessage("Chord: \(chordNotes.map { String($0) }.joined(separator: ","))")
    }
    
    // MARK: - Song/Preset Changes
    
    /// Update scale settings when song changes
    func applySongSettings(_ song: Song) {
        currentRootNote = song.playedRootNote
        currentChordRootNote = song.rootNote
        currentScaleType = song.scaleType
        filterMode = song.filterMode
        currentTransposeSemitones = song.transposeSemitones
    }
    
    // MARK: - Panic / All Notes Off
    
    private static let pedalCCs: [UInt8] = [64, 66]  // Sustain, sostenuto
    private static let allSoundOffCC: UInt8 = 120
    private static let allNotesOffCC: UInt8 = 123

    var hasActiveNoteState: Bool {
        !activeNotes.isEmpty || outputNoteRefCount.contains(where: { $0.value > 0 })
    }

    /// Silence every instrument. Never skipped: a synth can be stuck on a note, or on a
    /// sustain pedal that was unplugged, while nothing is tracked here.
    func panicAllNotesOff() {
        audioEngine?.bloom.panic()
        heldGuitarActions.removeAll()
        releaseAllNotes()
        consumedNotes.removeAll()
        channelStrips.forEach { $0.forgetPedals() }
        stopPedalRamps()

        // Sent raw, so that a plugin parameter mapped to one of these CCs keeps its value
        for strip in channelStrips where isPlayable(strip) {
            for channel: UInt8 in 0..<16 {
                for cc in Self.pedalCCs + [Self.allNotesOffCC, Self.allSoundOffCC] {
                    sendRaw([0xB0 | channel, cc, 0], to: strip)
                }
            }
        }

        updateLastMessage("PANIC: All Notes Off")
    }

    /// Let go of every held note but let tails and pedals ring. For musical changes, such as
    /// a new key in Free Mode, where a panic would cut the sound dead.
    func releaseAllNotes() {
        for sourceKey in Set(pendingChordStrums.keys).union(chordArpTimers.keys) {
            cancelPendingChordPlayback(for: sourceKey)
        }

        for sourceKey in activeNotes.keys {
            releaseTrackedNotes(for: sourceKey)
        }
        outputNoteRefCount.removeAll()
    }

    // MARK: - Helpers

    @ObservationIgnored private var pendingLastMessage: (() -> String)?
    @ObservationIgnored private var isActivityUpdateScheduled = false

    private func updateLastMessage(_ message: @autoclosure @escaping () -> String) {
        pendingLastMessage = message
        scheduleActivityUpdate()
    }

    /// Publishes activity at most ten times a second. Every publish redraws the views that show it.
    private func scheduleActivityUpdate() {
        guard !isActivityUpdateScheduled else { return }
        isActivityUpdateScheduled = true

        DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { [weak self] in
            guard let self else { return }
            isActivityUpdateScheduled = false
            lastActivity = Date()
            if let message = pendingLastMessage {
                pendingLastMessage = nil
                lastReceivedMessage = message()
            }
        }
    }
}

// MARK: - Raw MIDI

private extension ChannelStrip {
    func sendMIDI(bytes: [UInt8]) {
        guard let midiBlock = instrument?.auAudioUnit.scheduleMIDIEventBlock else { return }
        bytes.withUnsafeBufferPointer { buffer in
            midiBlock(AUEventSampleTimeImmediate, 0, buffer.count, buffer.baseAddress!)
        }
    }
}

// MARK: - MIDI Source Info

struct MIDISourceInfo: Identifiable {
    let id = UUID()
    let endpoint: MIDIEndpointRef
    let name: String
    var isConnected: Bool
}

// MARK: - MIDI Destination Info

struct MIDIDestinationInfo: Identifiable, Equatable {
    let id = UUID()
    let endpoint: MIDIEndpointRef
    let name: String

    static func == (lhs: MIDIDestinationInfo, rhs: MIDIDestinationInfo) -> Bool {
        lhs.endpoint == rhs.endpoint
    }
}
