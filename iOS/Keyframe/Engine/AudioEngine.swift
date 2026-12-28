import AVFoundation
import AudioToolbox
import QuartzCore

struct AudioRoutePort: Identifiable, Equatable {
    let id: String
    let name: String
    let channelCount: Int
}

struct AudioOutputPair: Identifiable, Equatable {
    let id: Int
    let name: String
    let isAvailable: Bool
}

/// The running route can negotiate a different buffer than the one we requested.
/// This is one I/O buffer, not the round-trip delay through the guitar rig.
struct AudioIOFormat: Equatable {
    let sampleRate: Double
    let bufferDuration: TimeInterval
    let frames: Int

    init?(sampleRate: Double, bufferDuration: TimeInterval) {
        guard sampleRate.isFinite, sampleRate > 0, bufferDuration.isFinite, bufferDuration > 0,
              let frames = Int(exactly: (sampleRate * bufferDuration).rounded()), frames > 0 else { return nil }
        self.sampleRate = sampleRate
        self.bufferDuration = bufferDuration
        self.frames = frames
    }
}

/// A local soundcheck preference. Playback-only sessions keep the original
/// request, regardless of the input monitoring setting.
enum InputBuffer: Int {
    case standard = 10
    case short = 5

    static let preferenceKey = "audio.inputBufferMilliseconds"

    func duration(allowsInput: Bool) -> TimeInterval {
        Double((allowsInput ? self : .standard).rawValue) / 1_000
    }
}

/// Where sound is coming out, reduced to what recovery needs to know.
struct AudioOutputRoute: Equatable {
    let id: String
    let name: String
    let isBuiltIn: Bool

    /// True when sound was going to an external device that is no longer there. Audio must
    /// then stay stopped rather than jump to the built-in speaker.
    static func wasLost(active: AudioOutputRoute?, current: AudioOutputRoute?, deviceRemoved: Bool) -> Bool {
        guard let active, !active.isBuiltIn else { return false }
        guard let current else { return true }
        guard current.id != active.id else { return false }
        return current.isBuiltIn || deviceRemoved
    }

    /// True when the built-in microphone would hear itself through the built-in speaker.
    static func wouldFeedBack(inputs: [AVAudioSession.Port], outputs: [AVAudioSession.Port]) -> Bool {
        inputs.contains(.builtInMic) && outputs.contains(.builtInSpeaker)
    }
}

enum EngineStatus: Equatable {
    case stopped
    case running
    /// Stopped for a moment while the graph or route changes.
    case restarting
    case interrupted
    /// The named output was unplugged.
    case outputLost(String)
    case failed(String)
}

/// Core audio engine that manages the entire audio graph
/// This is the heart of the Keyframe Performance Engine
@Observable
@MainActor
final class AudioEngine {

    // MARK: - Singleton

    #if DEBUG && targetEnvironment(simulator)
    static let shared = Walkthrough.enabled ? Walkthrough.audioEngine() : AudioEngine()
    #else
    static let shared = AudioEngine()
    #endif

    let bloom = BloomRouter()

    // MARK: - Observable Properties

    /// An activated output is prepared before restoring the first session.
    private(set) var isPreparedForPlay = false
    @ObservationIgnored private var preparingForPlay = false
    @ObservationIgnored private var wantsToEnterPlay = false
    @ObservationIgnored private var initialActivation = false

    /// What the engine is actually doing. `shouldBePlaying` is what the performer asked for.
    private(set) var status: EngineStatus = .stopped
    var isRunning: Bool { status == .running }

    /// True from `start()` until `stop()`. Recovery only ever restarts audio while this is true.
    private(set) var shouldBePlaying = false

    private(set) var cpuUsage: Float = 0.0      // App CPU, capped at the capacity of one core
    private(set) var ioFormat: AudioIOFormat?
    private(set) var inputBuffer: InputBuffer
    @ObservationIgnored private let bufferDefaults: UserDefaults?
    @ObservationIgnored private var bufferRequestPending = false
    var canChangeInputSetup: Bool { status == .stopped && !shouldBePlaying && !isRestoringPlugins }
    private(set) var isRestoringPlugins = false
    private(set) var restorationProgress: String = ""
    private(set) var currentInput: AudioRoutePort?
    var currentInputName: String { currentInput?.name ?? "No Input" }
    private(set) var currentOutputName = "Main Output"
    var inputChannelCount: Int { currentInput?.channelCount ?? 0 }
    private(set) var outputChannelCount = 2
    private(set) var availableAudioInputs: [AudioRoutePort] = []
    private(set) var availableOutputPairs: [AudioOutputPair] = [
        AudioOutputPair(id: 0, name: "MAIN 1/2", isAvailable: true)
    ]

    // A denied microphone should never prevent the rest of a set from playing.
    // A manual graph starts with permission to use its own test signal.
    private(set) var inputPermission: AVAudioApplication.recordPermission = .granted
    @ObservationIgnored private var requestingInput = false
    @ObservationIgnored private var deferredInputUID: String?

    private var isFeedbackRoute = false
    /// True while audio channels are kept silent because they would feed back.
    var isInputSilenced: Bool { isFeedbackRoute && channelStrips.contains { $0.kind == .audioInput } }

    var hasLiveInput: Bool { inputChannelCount > 0 && connectedInputFormat != nil }

    /// A running output alone cannot drive Bloom. The button, pedal and
    /// plug-in editor must agree, even when iOS keeps the keys playing.
    var canArmBloom: Bool {
        guard let scene = bloom.scene, let guitar = channel(id: scene.inputID) else { return false }
        return isRunning && inputPermission == .granted && !isInputSilenced &&
            hasLiveInput && !guitar.jackUnavailable && bloom.issue == nil
    }

    /// Goes up with every restore, so results from an older one can be ignored.
    @ObservationIgnored private var restoreGeneration = 0
    @ObservationIgnored private var restoreCompletion: (() -> Void)?

    /// Called when a strip's volume, pan or mute changes outside `performMixerBatch`.
    @ObservationIgnored var onChannelMixerChanged: ((ChannelStrip) -> Void)?
    /// The system destroyed every audio object. The owner must restore the session.
    @ObservationIgnored var onMediaServicesReset: (() -> Void)?
    @ObservationIgnored private var isBatchingMixerChanges = false

    @ObservationIgnored var onMasterVolumeChanged: ((Float) -> Void)?
    var masterVolume: Float = 1.0 {
        didSet {
            masterMixer.outputVolume = masterVolume
            if oldValue != masterVolume && !isBatchingMixerChanges {
                onMasterVolumeChanged?(masterVolume)
            }
        }
    }

    // MARK: - Host Transport / Tempo

    /// Current tempo in BPM (used by hosted plugins for sync)
    private(set) var currentTempo: Double = 120.0

    /// Whether transport is "playing" (for plugin sync)
    private(set) var isTransportPlaying: Bool = true

    @ObservationIgnored private let clock = HostTransportClock()

    // MARK: - Audio Engine

    @ObservationIgnored private var engine: AVAudioEngine
    @ObservationIgnored private var masterMixer = AVAudioMixerNode()
    @ObservationIgnored private var audioInputEnabled = false
    @ObservationIgnored private let usesAudioSession: Bool
    @ObservationIgnored private let pluginLoader: PluginLoader
    @ObservationIgnored private let pluginLoadTimeout: TimeInterval

    // Formats the graph was last connected with
    @ObservationIgnored private var connectedOutputFormat: AVAudioFormat?
    @ObservationIgnored private var connectedInputFormat: AVAudioFormat?
    @ObservationIgnored private var connectedInputPort: AudioRoutePort?

    // Recovery
    @ObservationIgnored private var activeOutput: AudioOutputRoute?
    @ObservationIgnored private var lostOutput: AudioOutputRoute?
    @ObservationIgnored private var isInterrupted = false
    @ObservationIgnored private var pendingReconcile: DispatchWorkItem?

    // MARK: - Channel Strips

    private(set) var channelStrips: [ChannelStrip] = []
    
    // MARK: - Metering

    @ObservationIgnored private var meteringTimer: Timer?
    @ObservationIgnored private var statusTimer: Timer?
    @ObservationIgnored private var showingLevels = false
    @ObservationIgnored private var showingStatus = false
    @ObservationIgnored private var invalidationObserver: NSObjectProtocol?
    var isMetering: Bool { meteringTimer?.isValid == true }
    
    // MARK: - Initialization
    
    /// Tests pass a manually rendered engine and a fake loader. The app uses `shared`.
    init(
        engine: AVAudioEngine = AVAudioEngine(),
        usesAudioSession: Bool = true,
        bufferDefaults: UserDefaults? = nil,
        pluginLoadTimeout: TimeInterval = 10,
        pluginLoader: @escaping PluginLoader = { description, completion in
            AVAudioUnit.instantiate(with: description, options: [], completionHandler: completion)
        }
    ) {
        self.engine = engine
        self.usesAudioSession = usesAudioSession
        let defaults = bufferDefaults ?? (usesAudioSession ? UserDefaults.standard : nil)
        self.bufferDefaults = defaults
        self.inputBuffer = InputBuffer(rawValue: defaults?.integer(forKey: InputBuffer.preferenceKey) ?? 0) ?? .standard
        self.pluginLoadTimeout = pluginLoadTimeout
        self.pluginLoader = pluginLoader

        // Extension invalidations also occur when hosting an AU offline. A
        // notification can arrive on a Core Audio thread, or more than once.
        invalidationObserver = NotificationCenter.default.addObserver(
            forName: Notification.Name(kAudioComponentInstanceInvalidationNotification as String),
            object: nil, queue: nil
        ) { [weak self] notification in
            DispatchQueue.main.async { [weak self] in
                self?.handleUnitInvalidation(notification)
            }
        }

        if usesAudioSession {
            inputPermission = AVAudioApplication.shared.recordPermission
        } else {
            setupAudioGraph()
            isPreparedForPlay = true
        }
        #if DEBUG && targetEnvironment(simulator)
        if !usesAudioSession && Walkthrough.scenario == "slow-start" {
            isPreparedForPlay = false
            Walkthrough.onSignal("output-ready") { [weak self] in
                self?.finishPreparingForPlay(activated: false)
            }
        }
        // Exercise the recovery UI on a stopped manual graph. Real hardware
        // notifications and automatic reconnection still require the device.
        if !usesAudioSession && Walkthrough.scenario == "routes" {
            Walkthrough.onSignal("no-mic") { [weak self] in self?.inputPermissionChanged(.denied) }
            Walkthrough.onSignal("allow-mic") { [weak self] in self?.inputPermissionChanged(.granted) }
            Walkthrough.onSignal("interrupt") { [weak self] in
                self?.handleInterruption(Notification(name: AVAudioSession.interruptionNotification, userInfo: [
                    AVAudioSessionInterruptionTypeKey: AVAudioSession.InterruptionType.began.rawValue
                ]))
            }
            Walkthrough.onSignal("unplug") { [weak self] in
                self?.pauseEngine(.outputLost("Stage interface"))
            }
            Walkthrough.onSignal("failed") { [weak self] in
                self?.pauseEngine(.failed("No audio output available"))
            }
        }
        #endif
    }
    
    deinit {
        if let invalidationObserver { NotificationCenter.default.removeObserver(invalidationObserver) }
    }

    // MARK: - Audio Session Setup
    
    /// The first activation may wait on an interface. Keep the home screen
    /// responsive, and share the same request if the player goes back and
    /// opens Play again. Completing this step never starts playback on its own.
    func prepareForPlay() {
        guard !isPreparedForPlay else { return }
        wantsToEnterPlay = true
        guard !preparingForPlay else { return }
        preparingForPlay = true
        guard usesAudioSession else { return }
        Task { @MainActor [weak self] in
            guard let self else { return }
            let activated: Bool
            do {
                activated = try await Task.detached(priority: .userInitiated) {
                    try Self.configureSession(allowsInput: false, buffer: .standard)
                    let session = AVAudioSession.sharedInstance()
                    #if compiler(>=6.4)
                    if #available(iOS 27, *) {
                        return try await session.activate(options: [])
                    }
                    #endif
                    try session.setActive(true, options: .notifyOthersOnDeactivation)
                    return true
                }.value
            } catch {
                // The normal graph start can retry. Keep session editing available.
                print("AudioEngine: Initial audio activation failed: \(error)")
                activated = false
            }
            finishPreparingForPlay(activated: activated)
        }
    }

    func cancelPreparingForPlay() {
        wantsToEnterPlay = false
    }

    private func finishPreparingForPlay(activated: Bool) {
        guard preparingForPlay else { return }
        guard wantsToEnterPlay else {
            // Back was tapped while the driver was starting. Give the audio
            // session back to other apps before accepting another request.
            guard activated else { preparingForPlay = false; return }
            Task {
                await Task.detached(priority: .userInitiated) {
                    try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
                }.value
                preparingForPlay = false
                if wantsToEnterPlay { prepareForPlay() }
            }
            return
        }

        if usesAudioSession {
            initialActivation = activated
            refreshAudioRouteInfo()
            setupAudioGraph()
            setupNotifications()
        }
        preparingForPlay = false
        isPreparedForPlay = true
    }

    func setInputBuffer(_ buffer: InputBuffer) {
        guard canChangeInputSetup, buffer != inputBuffer else { return }
        inputBuffer = buffer
        bufferDefaults?.set(buffer.rawValue, forKey: InputBuffer.preferenceKey)
        bufferRequestPending = true
    }

    nonisolated private static func configureSession(allowsInput: Bool, buffer: InputBuffer) throws {
        let session = AVAudioSession.sharedInstance()
        if allowsInput {
            try session.setCategory(.playAndRecord, mode: .default, options: [.defaultToSpeaker])
        } else {
            try session.setCategory(.playback, mode: .default, options: [])
        }
        requestBuffer(buffer, allowsInput: allowsInput)
    }

    nonisolated private static func requestBuffer(_ buffer: InputBuffer, allowsInput: Bool) {
        // A preference rejected by the route must never prevent activation.
        // Show the negotiated format only after activating the session.
        let session = AVAudioSession.sharedInstance()
        do {
            try session.setPreferredIOBufferDuration(buffer.duration(allowsInput: allowsInput))
        } catch {
            print("AudioEngine: Buffer request declined: \(error)")
        }
    }

    private func setupAudioSession(allowsInput: Bool) {
        guard usesAudioSession else {
            audioInputEnabled = allowsInput
            return
        }
        initialActivation = false
        let session = AVAudioSession.sharedInstance()
        do {
            try Self.configureSession(allowsInput: allowsInput, buffer: inputBuffer)
            bufferRequestPending = false
            try session.setActive(true, options: .notifyOthersOnDeactivation)
            audioInputEnabled = allowsInput

            print("AudioEngine: Audio session configured for \(allowsInput ? "audio input + playback" : "background audio")")
            print("  Sample Rate: \(session.sampleRate)")
            print("  Buffer Duration: \(session.ioBufferDuration * 1000)ms")
            refreshAudioRouteInfo()

        } catch {
            print("AudioEngine: Failed to configure audio session: \(error)")
            refreshAudioRouteInfo()
        }
    }

    /// Only an actual live channel can ask for input. Until iOS grants access,
    /// stay in playback mode and leave the channel's mix and effects editable.
    private func canUseInput() -> Bool {
        if usesAudioSession, inputPermission == .undetermined, !requestingInput {
            requestingInput = true
            Task { @MainActor [weak self] in
                guard let self else { return }
                defer { requestingInput = false }
                guard channelStrips.contains(where: { $0.kind == .audioInput }) else { return }
                _ = await AVAudioApplication.requestRecordPermission()
                refreshInputPermission()
            }
        }
        return inputPermission == .granted
    }

    private func refreshInputPermission() {
        guard usesAudioSession else { return }
        inputPermissionChanged(AVAudioApplication.shared.recordPermission)
    }

    func inputPermissionChanged(_ permission: AVAudioApplication.recordPermission) {
        guard inputPermission != permission else { return }
        inputPermission = permission
        if permission != .granted { bloom.setEnabled(false) }
        // A permission sheet can outlive a session or its last input.
        guard channelStrips.contains(where: { $0.kind == .audioInput }) else { return }
        setAudioInputEnabled(true)
    }

    func setAudioInputEnabled(_ requested: Bool) {
        if !requested { deferredInputUID = nil }
        let enabled = requested && canUseInput()
        guard enabled != audioInputEnabled else { return }

        withEngineStopped {
            setupAudioSession(allowsInput: enabled)
            // On approval, select the saved port before the first input frame.
            if enabled, let deferredInputUID { selectAudioInput(portUID: deferredInputUID) }
        }

        // The new route can take a moment to report its real format
        if enabled {
            scheduleReconcile(after: 0.2)
        }
    }

    func refreshAudioRouteInfo() {
        guard usesAudioSession else { return }
        let session = AVAudioSession.sharedInstance()
        ioFormat = AudioIOFormat(sampleRate: session.sampleRate, bufferDuration: session.ioBufferDuration)
        let route = session.currentRoute
        silenceInputIfNeeded(inputs: route.inputs.map(\.portType), outputs: route.outputs.map(\.portType))

        let input = route.inputs.first
        let output = route.outputs.first
        updateInputPort(input.map {
            AudioRoutePort(id: $0.uid, name: $0.portName,
                           channelCount: max($0.channels?.count ?? 0, Int(session.inputNumberOfChannels)))
        })
        currentOutputName = output?.portName ?? "Main Output"
        outputChannelCount = output?.channels?.count ?? max(2, Int(session.outputNumberOfChannels))

        let inputs = session.availableInputs ?? []
        availableAudioInputs = inputs.map { port in
            AudioRoutePort(
                id: port.uid,
                name: port.portName,
                channelCount: port.channels?.count ?? 0
            )
        }

        let pairCount = max(1, outputChannelCount / 2)
        availableOutputPairs = (0..<pairCount).map { index in
            let first = (index * 2) + 1
            let second = first + 1
            let name = index == 0 ? "MAIN \(first)/\(second)" : "OUT \(first)/\(second)"
            return AudioOutputPair(id: index, name: name, isAvailable: true)
        }
    }

    /// A port change need not change the sample rate or channel count.
    /// Protect pinned inputs immediately, ahead of the graph reconciliation.
    func updateInputPort(_ port: AudioRoutePort?) {
        guard currentInput != port else { return }
        // The output can stay live while iOS drops the input or falls back
        // to a different microphone. Never arm the new source for the player.
        if bloom.isEnabled && (currentInput?.id != port?.id || (port?.channelCount ?? 0) < 1) {
            bloom.setEnabled(false)
        }
        currentInput = port
        for strip in channelStrips where strip.kind == .audioInput && strip.inputJack != nil {
            strip.checkInputPort(port)
            if strip.jackUnavailable {
                connectedInputPort = nil
                if strip.id == bloom.scene?.inputID { bloom.setEnabled(false) }
            }
        }
    }

    /// Reject a stale picker after a replug, a restored session or a restart.
    func selectInputJack(_ jack: AudioInputJack?, on strip: ChannelStrip) -> Bool {
        guard canChangeInputSetup, channel(id: strip.id) === strip, strip.kind == .audioInput,
              jack?.isAvailable(on: currentInput) != false else { return false }
        strip.selectInputJack(jack)
        return true
    }

    /// Instruments keep playing. Only live input goes silent, until the route is safe.
    func silenceInputIfNeeded(inputs: [AVAudioSession.Port], outputs: [AVAudioSession.Port]) {
        isFeedbackRoute = AudioOutputRoute.wouldFeedBack(inputs: inputs, outputs: outputs)
        if isFeedbackRoute { bloom.setEnabled(false) }
        channelStrips.forEach { $0.isInputSilenced = isFeedbackRoute }
    }

    func setPreferredAudioInput(portUID: String?) {
        guard usesAudioSession else { return }
        deferredInputUID = portUID
        guard inputPermission == .granted else { return }
        if audioInputEnabled {
            withEngineStopped { selectAudioInput(portUID: portUID) }
            scheduleReconcile(after: 0.2)
        } else {
            selectAudioInput(portUID: portUID)
        }
    }

    private func selectAudioInput(portUID: String?) {
        let session = AVAudioSession.sharedInstance()
        let input = session.availableInputs?.first { $0.uid == portUID }
        do {
            try session.setPreferredInput(input)
            refreshAudioRouteInfo()
        } catch {
            print("AudioEngine: Failed to set preferred input: \(error)")
        }
    }

    // MARK: - Audio Graph Setup
    
    /// Inaudible noise source that keeps the audio pipeline active during silence.
    /// Prevents iOS from throttling the audio thread when no instruments are playing.
    private var keepAliveSource: AVAudioSourceNode?
    
    private func setupAudioGraph() {
        // Attach master mixer to engine
        engine.attach(masterMixer)

        connectMasterToOutput()

        // No default channels - they are created dynamically when added or restored from session

        print("AudioEngine: Audio graph configured (no default channels)")
    }
    
    /// Connect the master mixer and keep-alive source using the device's current format.
    /// A launch-time format goes stale when an interface with another sample rate appears,
    /// and AVAudioEngine then runs silent or refuses to start.
    @discardableResult
    private func connectMasterToOutput() -> Bool {
        let outputFormat = engine.hardwareOutputFormat
        guard outputFormat.sampleRate > 0, outputFormat.channelCount > 0 else {
            print("AudioEngine: Output format not ready")
            connectedOutputFormat = nil
            return false
        }
        guard outputFormat != connectedOutputFormat else { return true }

        engine.connect(masterMixer, to: engine.outputNode, format: outputFormat)
        connectKeepAliveSource(sampleRate: outputFormat.sampleRate)
        clock.setSampleRate(outputFormat.sampleRate)
        connectedOutputFormat = outputFormat
        return true
    }

    private func connectKeepAliveSource(sampleRate: Double) {
        if let keepAliveSource {
            engine.detach(keepAliveSource)
        }

        guard let format = AVAudioFormat(standardFormatWithSampleRate: sampleRate, channels: 2) else {
            print("AudioEngine: Failed to create keep-alive format")
            return
        }

        let source = AVAudioSourceNode(format: format, renderBlock: Self.makeKeepAliveBlock(clock: clock))
        engine.attach(source)
        // Bus 0 renders before the channels, so plugins see this cycle's clock position
        engine.connect(source, to: masterMixer, fromBus: 0, toBus: 0, format: format)
        keepAliveSource = source
        print("AudioEngine: Keep-alive source attached at \(sampleRate)Hz")
    }

    /// Outputs imperceptible noise (~-120dB) and advances the host clock once per cycle.
    nonisolated private static func makeKeepAliveBlock(clock: HostTransportClock) -> AVAudioSourceNodeRenderBlock {
        { _, _, frameCount, audioBufferList -> OSStatus in
            clock.beginCycle(frameCount: frameCount)

            let noiseLevel: Float = 0.000001  // -120dB - completely inaudible
            for buffer in UnsafeMutableAudioBufferListPointer(audioBufferList) {
                guard let data = buffer.mData?.assumingMemoryBound(to: Float.self) else { continue }
                for frame in 0..<Int(frameCount) {
                    // Simple triangle wave dither - more CPU-friendly than random
                    data[frame] = noiseLevel * Float((frame % 2) * 2 - 1)
                }
            }
            return noErr
        }
    }
    
    private func connectChannelToMaster(_ channel: ChannelStrip) {
        // Use nil format to let AVAudioEngine negotiate - more robust for varied plugin chains
        engine.connect(channel.outputNode, to: masterMixer, format: nil)
    }

    /// Verify and fix channel connections to master mixer (call after modifying channel chains)
    func ensureChannelConnections() {
        for (index, channel) in channelStrips.enumerated() {
            if !channel.hasCompleteAudioChain() {
                print("🔧 Channel \(index) chain incomplete - rebuilding...")
                channel.rebuildAudioChain()
            }

            let connections = engine.outputConnectionPoints(for: channel.outputNode, outputBus: 0)
            if connections.isEmpty {
                print("🔌 Channel \(index) disconnected from master - reconnecting...")
                engine.connect(channel.outputNode, to: masterMixer, format: nil)
            }
        }
        
        // Log final state for debugging
        print("📊 Channel connection status:")
        for (index, channel) in channelStrips.enumerated() {
            let toMaster = !engine.outputConnectionPoints(for: channel.outputNode, outputBus: 0).isEmpty
            let hasInstrument = channel.isInstrumentLoaded
            let muted = channel.isMuted
            print("  [\(index)] \(channel.name): instr=\(hasInstrument), master=\(toMaster), muted=\(muted)")
        }
    }

    /// Reconnect ALL channels to master (used after stop/start to restore connections)
    private func reconnectAllChannelsToMaster() {
        for (index, channel) in channelStrips.enumerated() {
            // Rebuild internal chain (Instrument → Effects → Mixer)
            channel.rebuildAudioChain()
            // Connect channel mixer to master using channel's format
            connectChannelToMaster(channel)
            print("🔌 Reconnected channel \(index) to master (rebuilt internal chain)")
        }
    }

    /// Connect the hardware input to every audio channel at once.
    ///
    /// The input node has one output bus, and each new connection replaces the last, so
    /// channels that connected themselves cut each other off. Only call this while stopped:
    /// rewiring the input node during rendering can crash AVAudioEngine.
    private func rebuildInputFanOut() {
        let inputs = channelStrips.filter { $0.inputMixer != nil }
        if connectedInputFormat != nil {
            engine.disconnectNodeOutput(engine.inputNode)
            connectedInputFormat = nil
            connectedInputPort = nil
        }
        guard inputPermission == .granted, !inputs.isEmpty else { return }

        let format = engine.inputNode.inputFormat(forBus: 0)
        guard format.sampleRate > 0, format.channelCount > 0 else {
            print("AudioEngine: Input format not ready")
            inputs.forEach { $0.checkInputPort(nil) }
            return
        }
        if !usesAudioSession {
            updateInputPort(AudioRoutePort(id: "manual", name: "Test input", channelCount: Int(format.channelCount)))
        }
        let destinations = inputs.compactMap { $0.prepareInput(port: currentInput, format: format) }
        if !destinations.isEmpty {
            engine.connect(engine.inputNode, to: destinations.map { AVAudioConnectionPoint(node: $0, bus: 0) },
                           fromBus: 0, format: format)
            inputs.forEach { $0.finishInputConnection() }
        }
        connectedInputPort = currentInput
        connectedInputFormat = format
    }

    /// Switch a channel between live input and an instrument.
    func setKind(_ kind: ChannelKind, for strip: ChannelStrip) {
        guard strip.kind != kind || (kind == .audioInput) != (strip.inputMixer != nil) else { return }
        withEngineStopped {
            if kind == .audioInput {
                strip.useAudioInput()
            } else {
                strip.useInstrumentSource()
            }
            rebuildInputFanOut()
        }
    }
    
    // MARK: - Notifications

    /// Match the live AU instance, never the component type or slot ID.
    /// A duplicate notification for an earlier load must not take out its retry.
    private func handleUnitInvalidation(_ notification: Notification) {
        let instance = notification.object as? AUAudioUnit
        let pointer = (notification.userInfo?["audioUnit"] as? NSValue)?.pointerValue
        guard instance != nil || pointer != nil else { return }
        for strip in channelStrips {
            let units = [strip.instrument].compactMap { $0 } + strip.effects
            guard let unit = units.first(where: {
                if let instance { return $0.auAudioUnit === instance }
                return UnsafeMutableRawPointer($0.audioUnit) == pointer
            }) else { continue }
            bloom.unitDisconnected(unit, in: strip.id)
            strip.removeInvalidatedUnit(unit)
            if isRunning && !engine.isRunning { scheduleReconcile(after: 0) }
            return
        }
    }

    /// These arrive on Core Audio threads. Read what is needed there, then hop to the main
    /// queue. Never touch the engine from the posting thread, which can deadlock it.
    private func setupNotifications() {
        let center = NotificationCenter.default
        func observe(_ name: Notification.Name, _ handler: @escaping @MainActor (AudioEngine, Notification) -> Void) {
            center.addObserver(forName: name, object: nil, queue: nil) { [weak self] notification in
                DispatchQueue.main.async {
                    guard let self else { return }
                    handler(self, notification)
                }
            }
        }

        observe(AVAudioSession.routeChangeNotification) { $0.handleRouteChange($1) }
        observe(AVAudioSession.interruptionNotification) { $0.handleInterruption($1) }
        observe(.AVAudioEngineConfigurationChange) { $0.handleConfigurationChange($1) }
        observe(AVAudioSession.mediaServicesWereResetNotification) { engine, _ in engine.handleMediaServicesReset() }
    }

    private func handleRouteChange(_ notification: Notification) {
        guard let reasonValue = notification.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt,
              let reason = AVAudioSession.RouteChangeReason(rawValue: reasonValue) else {
            return
        }

        print("AudioEngine: Route change - \(reason.rawValue)")
        refreshAudioRouteInfo()
        stopIfOutputWasLost(deviceRemoved: reason == .oldDeviceUnavailable)
        scheduleReconcile(after: 0.2)
    }

    /// The hardware format changed and the system stopped the engine underneath us.
    private func handleConfigurationChange(_ notification: Notification) {
        guard notification.object as? AVAudioEngine === engine else { return }

        print("AudioEngine: Configuration change")
        refreshAudioRouteInfo()
        stopIfOutputWasLost(deviceRemoved: false)
        if isRunning && !engine.isRunning {
            pauseEngine()
        }
        scheduleReconcile(after: 0.2)
    }

    private func handleInterruption(_ notification: Notification) {
        guard let typeValue = notification.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt,
              let type = AVAudioSession.InterruptionType(rawValue: typeValue) else {
            return
        }

        switch type {
        case .began:
            print("AudioEngine: Interruption began")
            initialActivation = false
            isInterrupted = true
            if isRunning || status == .restarting {
                pauseEngine(.interrupted)
            }
        case .ended:
            print("AudioEngine: Interruption ended")
            isInterrupted = false
            scheduleReconcile(after: 0.5)
        @unknown default:
            break
        }
    }

    /// Every audio object is dead after this. Start again with a new engine and let the
    /// session owner restore the channels.
    private func handleMediaServicesReset() {
        print("AudioEngine: Media services were reset")
        stopMetering()
        bloom.discard()
        channelStrips.forEach { $0.discard() }
        channelStrips.removeAll()
        if status == .running {
            status = .restarting
        }

        engine = AVAudioEngine()
        masterMixer = AVAudioMixerNode()
        masterMixer.outputVolume = masterVolume
        keepAliveSource = nil
        connectedOutputFormat = nil
        connectedInputFormat = nil
        connectedInputPort = nil
        isInterrupted = false

        setupAudioSession(allowsInput: audioInputEnabled)
        setupAudioGraph()
        onMediaServicesReset?()
    }

    // MARK: - Recovery

    private var currentOutput: AudioOutputRoute? {
        guard usesAudioSession, let port = AVAudioSession.sharedInstance().currentRoute.outputs.first else { return nil }
        return AudioOutputRoute(
            id: port.uid,
            name: port.portName,
            isBuiltIn: port.portType == .builtInSpeaker || port.portType == .builtInReceiver
        )
    }

    /// Stop at once if the interface in use has gone, before anything reaches the speaker.
    @discardableResult
    private func stopIfOutputWasLost(deviceRemoved: Bool) -> Bool {
        guard usesAudioSession, let active = activeOutput,
              AudioOutputRoute.wasLost(active: active, current: currentOutput, deviceRemoved: deviceRemoved) else {
            return false
        }

        print("AudioEngine: Output '\(active.name)' was lost")
        lostOutput = active
        activeOutput = nil
        pauseEngine(.outputLost(active.name))
        return true
    }

    /// Route and configuration changes arrive in bursts, so wait for them to settle.
    private func scheduleReconcile(after delay: TimeInterval, attempt: Int = 0) {
        guard usesAudioSession else { return }
        pendingReconcile?.cancel()
        let work = DispatchWorkItem { [weak self] in
            self?.reconcile(attempt: attempt)
        }
        pendingReconcile = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    /// Bring the engine back in line with what the performer asked for.
    private func reconcile(attempt: Int) {
        refreshAudioRouteInfo()
        guard !isRestoringPlugins, shouldBePlaying, !isInterrupted else { return }
        guard !stopIfOutputWasLost(deviceRemoved: false) else { return }

        if let lost = lostOutput {
            // A replugged interface can come back with a new id
            guard let output = currentOutput, output.id == lost.id || output.name == lost.name else { return }
            print("AudioEngine: Output '\(lost.name)' returned")
            lostOutput = nil
        }

        let inputFormatChanged = inputPermission == .granted && channelStrips.contains { $0.kind == .audioInput }
            && engine.inputNode.inputFormat(forBus: 0) != connectedInputFormat
        let jackRouteChanged = inputPermission == .granted && currentInput != connectedInputPort &&
            channelStrips.contains { $0.kind == .audioInput && $0.inputJack != nil }
        guard !engine.isRunning || !isRunning || inputFormatChanged || jackRouteChanged
                || engine.hardwareOutputFormat != connectedOutputFormat else { return }

        pauseEngine()
        if !startEngine(), attempt < 3 {
            scheduleReconcile(after: Double(attempt + 1) * 0.5, attempt: attempt + 1)
        }
    }

    /// The app is in front again. An interruption is not guaranteed to report its end.
    func recoverIfNeeded() {
        refreshInputPermission()
        guard shouldBePlaying, !isRunning else { return }
        isInterrupted = false
        scheduleReconcile(after: 0)
    }

    // MARK: - Engine Control

    /// The performer wants sound. Also accepts the current output after one was unplugged.
    func start() {
        shouldBePlaying = true
        lostOutput = nil
        isInterrupted = false
        startEngine()
    }

    /// The performer wants silence. Nothing restarts audio until `start()`.
    func stop() {
        shouldBePlaying = false
        lostOutput = nil
        activeOutput = nil
        pauseEngine(.stopped)
        print("AudioEngine: Stopped")
    }

    /// Waits while plugins are restoring, because the restore starts the engine when it ends.
    @discardableResult
    private func startEngine(resumingEdit: Bool = false) -> Bool {
        guard !isRestoringPlugins else { return false }
        guard !isRunning || !engine.isRunning else { return true }

        let needsActivation = !initialActivation && !resumingEdit
        initialActivation = false
        do {
            try startGraph(activateSession: needsActivation)
        } catch {
            print("AudioEngine: Failed to start: \(error)")
            print("AudioEngine: Retrying start after graph reset")
            engine.reset()
            connectedOutputFormat = nil
            do {
                try startGraph(activateSession: true)
            } catch {
                print("AudioEngine: Retry failed: \(error)")
                status = .failed(error.localizedDescription)
                return false
            }
        }

        activeOutput = currentOutput
        status = .running
        startMetering()
        print("AudioEngine: Started")
        return true
    }

    private func startGraph(activateSession: Bool) throws {
        if usesAudioSession {
            if bufferRequestPending {
                Self.requestBuffer(inputBuffer, allowsInput: audioInputEnabled)
                bufferRequestPending = false
            }
            if activateSession {
                try AVAudioSession.sharedInstance().setActive(true, options: .notifyOthersOnDeactivation)
            }
            // Activating can change the route, and the input must be silent before it is heard
            refreshAudioRouteInfo()
        }
        guard connectMasterToOutput() else {
            throw NSError(domain: "AudioEngine", code: 1, userInfo: [NSLocalizedDescriptionKey: "No audio output available"])
        }
        reconnectAllChannelsToMaster()
        rebuildInputFanOut()
        ensureChannelConnections()
        engine.prepare()
        try engine.start()
    }

    /// Stop rendering without changing what the performer asked for.
    private func pauseEngine(_ newStatus: EngineStatus = .restarting) {
        bloom.setEnabled(false)
        engine.stop()
        status = newStatus
        stopMetering()
    }

    /// Change the graph with rendering stopped, then carry on if it was running.
    private func withEngineStopped(_ change: () -> Void) {
        let wasRunning = isRunning
        if wasRunning { pauseEngine() }
        change()
        if wasRunning && !stopIfOutputWasLost(deviceRemoved: false) {
            // A synchronous edit only stops the graph. The session is still
            // active. A failed start will retry with an explicit activation.
            startEngine(resumingEdit: true)
        }
    }
    
    // MARK: - Channel Management
    
    func addChannel(kind: ChannelKind = .instrument) -> ChannelStrip? {
        guard kind == .audioInput else {
            return makeChannel(id: UUID(), kind: kind)
        }

        // Audio input channels are configured while stopped because rewiring the
        // hardware input node while rendering can crash AVAudioEngine.
        var channel: ChannelStrip?
        withEngineStopped {
            if canUseInput() { setupAudioSession(allowsInput: true) }
            channel = makeChannel(id: UUID(), kind: kind)
            rebuildInputFanOut()
        }
        scheduleReconcile(after: 0.2)
        return channel
    }

    private func makeChannel(id: UUID, kind: ChannelKind) -> ChannelStrip {
        let channel = ChannelStrip(
            engine: engine,
            index: channelStrips.count,
            id: id,
            clock: clock,
            pluginLoadTimeout: pluginLoadTimeout,
            pluginLoader: pluginLoader
        )
        channel.onChainRebuilt = { [weak self] in
            self?.ensureChannelConnections()
            if let self { self.bloom.graphChanged(self.channelStrips) }
        }
        channel.onMixerStateChanged = { [weak self, weak channel] in
            guard let self, let channel, !self.isBatchingMixerChanges else { return }
            self.onChannelMixerChanged?(channel)
        }
        channel.isInputSilenced = isFeedbackRoute
        channel.setMetering(isMetering)
        channelStrips.append(channel)
        connectChannelToMaster(channel)
        if kind == .audioInput {
            channel.useAudioInput()
        }
        print("🎛️ AudioEngine: \(channelStrips.count) strips exist")
        return channel
    }
    
    func removeChannel(at index: Int) {
        guard index < channelStrips.count else { return }

        withEngineStopped {
            let channel = channelStrips.remove(at: index)
            bloom.graphChanged(channelStrips)
            channel.cleanup()

            // Re-index remaining channels
            for (i, ch) in channelStrips.enumerated() {
                ch.index = i
            }
        }
        print("AudioEngine: Removed channel at index \(index), \(channelStrips.count) remaining")
    }

    /// Remove all channels (for session reset)
    func removeAllChannels() {
        bloom.disconnect()
        deferredInputUID = nil
        withEngineStopped {
            for channel in channelStrips {
                channel.cleanup()
            }
            channelStrips.removeAll()
        }
        print("AudioEngine: Removed all channels")
    }

    /// Run several mixer changes without reporting each one. The caller saves once afterwards.
    func performMixerBatch(_ changes: () -> Void) {
        let wasBatching = isBatchingMixerChanges
        isBatchingMixerChanges = true
        changes()
        isBatchingMixerChanges = wasBatching
    }

    func channel(at index: Int) -> ChannelStrip? {
        guard index < channelStrips.count else { return nil }
        return channelStrips[index]
    }

    func channel(id: UUID) -> ChannelStrip? {
        channelStrips.first { $0.id == id }
    }

    /// Replace every channel with the saved ones and load their plugins.
    ///
    /// The engine stays stopped until each channel has its gain, mute and routing and the
    /// completion has run, so a muted microphone is never live. Completion runs exactly
    /// once, even when a newer restore takes over.
    func restorePlugins(from configs: [ChannelConfiguration], completion: (() -> Void)? = nil) {
        print("AudioEngine: Restoring plugins from \(configs.count) channel configs")

        restoreGeneration += 1
        let generation = restoreGeneration
        let supersededCompletion = restoreCompletion
        restoreCompletion = completion
        isRestoringPlugins = true
        restorationProgress = "Loading plugins..."

        if isRunning || engine.isRunning {
            pauseEngine()
        }
        removeAllChannels()
        supersededCompletion?()

        setAudioInputEnabled(configs.contains { $0.kind == .audioInput })
        performMixerBatch {
            for config in configs {
                let strip = makeChannel(id: config.id, kind: config.kind)
                strip.prepareSlots(from: config)
                strip.apply(config)
                if config.kind == .audioInput {
                    setPreferredAudioInput(portUID: config.audioInputPortUID)
                }
            }
        }

        let strips = channelStrips.filter { $0.instrumentSlot != nil || !$0.effectSlots.isEmpty }
        let totalPlugins = strips.reduce(0) { $0 + ($1.instrumentSlot == nil ? 0 : 1) + $1.effectSlots.count }
        guard totalPlugins > 0 else {
            finishRestore()
            return
        }

        var startedCount = 0
        var remainingStrips = strips.count
        for strip in strips {
            Task {
                await strip.loadWaitingPlugins { slot in
                    guard generation == self.restoreGeneration else { return }
                    startedCount += 1
                    self.restorationProgress = "Loading \(startedCount)/\(totalPlugins): \(slot.name)"
                }
                guard generation == self.restoreGeneration else { return }
                remainingStrips -= 1
                if remainingStrips == 0 {
                    self.finishRestore()
                }
            }
        }
    }

    /// Stop waiting for plugins and carry on with the ones that loaded.
    func skipRemainingPlugins() {
        guard isRestoringPlugins else { return }
        restoreGeneration += 1
        channelStrips.forEach { $0.abandonPendingLoads() }
        finishRestore()
    }

    private func finishRestore() {
        isRestoringPlugins = false
        restorationProgress = ""
        let completion = restoreCompletion
        restoreCompletion = nil
        completion?()

        let failed = channelStrips.flatMap(\.failedSlots).map(\.name)
        print("AudioEngine: Restore finished, failed plugins: \(failed)")

        // An unplugged output still needs the performer, so leave it to `start()`
        if shouldBePlaying, lostOutput == nil, !isInterrupted, !stopIfOutputWasLost(deviceRemoved: false) {
            startEngine()
        }
    }

    // MARK: - Tempo / Host Transport

    /// Set the host tempo (BPM) for all hosted plugins
    func setTempo(_ bpm: Double) {
        currentTempo = bpm
        clock.setTempo(bpm)
        print("AudioEngine: Tempo set to \(bpm) BPM")
    }

    /// Set transport state (playing/stopped)
    func setTransportPlaying(_ playing: Bool) {
        isTransportPlaying = playing
        clock.setPlaying(playing)
    }

    // MARK: - Metering

    /// Changing the visible controls must never stop the graph or touch its connections.
    func setMeterVisibility(levels: Bool, status: Bool) {
        showingStatus = status
        guard showingLevels != levels else { return }
        showingLevels = levels
        updateLevelTimer()
    }

    private func updateLevelTimer() {
        meteringTimer?.invalidate()
        meteringTimer = nil
        // Discard peaks held while the mixer was hidden.
        let enabled = isRunning && showingLevels
        channelStrips.forEach { $0.setMetering(enabled) }
        guard enabled else { return }
        meteringTimer = Timer.scheduledTimer(withTimeInterval: 0.05, repeats: true) { [weak self] timer in
            MainActor.assumeIsolated {
                guard let self else { timer.invalidate(); return }
                for strip in self.channelStrips { strip.updateMeterFromEngine() }
            }
        }
    }

    private func startMetering() {
        updateLevelTimer()
        statusTimer?.invalidate()
        // Bloom must follow its AU even with the screen off. Only the visible
        // CPU readout needs to enumerate the process's threads.
        statusTimer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] timer in
            MainActor.assumeIsolated {
                guard let self else { timer.invalidate(); return }
                self.bloom.reconcile(canArm: self.canArmBloom)
                if self.showingStatus { self.updateCPUUsage() }
            }
        }
    }

    private func stopMetering() {
        meteringTimer?.invalidate()
        meteringTimer = nil
        statusTimer?.invalidate()
        statusTimer = nil
        channelStrips.forEach { $0.setMetering(false) }
    }

    private func updateCPUUsage() {
        // Get actual CPU usage for this process (reflects audio rendering work)
        let load = getProcessCPUUsage()

        // Smoothing for stable readings
        let smoothed = self.cpuUsage * 0.7 + load * 0.3

        self.cpuUsage = min(100, max(0, smoothed))
    }

    /// Get CPU usage for the current process
    func getProcessCPUUsage() -> Float {
        var threadsList: thread_act_array_t?
        var threadsCount = mach_msg_type_number_t()

        let task = mach_task_self_

        guard task_threads(task, &threadsList, &threadsCount) == KERN_SUCCESS,
              let threads = threadsList else {
            return 0
        }

        var totalCPU: Float = 0

        for i in 0..<Int(threadsCount) {
            var threadInfo = thread_basic_info()
            var threadInfoCount = mach_msg_type_number_t(THREAD_INFO_MAX)

            let result = withUnsafeMutablePointer(to: &threadInfo) { ptr in
                ptr.withMemoryRebound(to: integer_t.self, capacity: Int(threadInfoCount)) { intPtr in
                    thread_info(threads[i], thread_flavor_t(THREAD_BASIC_INFO), intPtr, &threadInfoCount)
                }
            }

            if result == KERN_SUCCESS && threadInfo.flags != TH_FLAGS_IDLE {
                totalCPU += Float(threadInfo.cpu_usage) / Float(TH_USAGE_SCALE) * 100.0
            }
        }

        // task_threads hands us a reference to every thread's port, and to the list itself
        for i in 0..<Int(threadsCount) {
            mach_port_deallocate(task, threads[i])
        }
        let size = vm_size_t(Int(threadsCount) * MemoryLayout<thread_t>.stride)
        vm_deallocate(task, vm_address_t(bitPattern: threads), size)

        return totalCPU
    }
    
    // MARK: - Preset Application
    
    func recall(_ song: PerformanceSong) {
        performMixerBatch {
            let fade = isRunning && bloom.scene != nil ? (song.bloom?.fadeSeconds ?? 0) : 0
            applyChannelStates(song.channelStates, fade: fade)
            bloom.recall(song, strips: channelStrips)
        }
    }

    /// Apply a song's channel states directly (no MIDI CC needed!)
    func applyChannelStates(_ states: [ChannelPresetState], fade: Double = 0) {
        for state in states {
            if let channel = channel(id: state.channelId) {
                applyStateToChannel(state, channel: channel, fade: channel.bloomSlot == nil ? 0 : fade)
            }
        }
    }
    
    private func applyStateToChannel(_ state: ChannelPresetState, channel: ChannelStrip, fade: Double = 0) {
        if state.volume != nil || state.muted != nil {
            channel.transition(volume: state.volume, mute: state.muted, seconds: fade)
        }
        if let pan = state.pan {
            channel.pan = pan
        }
        if let bypasses = state.effectBypasses {
            channel.applyEffectBypasses(bypasses)
        }
    }
}

// MARK: - Channel Preset State

/// Represents the state of a channel for a preset/song
struct ChannelPresetState: Codable, Equatable {
    var channelId: UUID
    var volume: Float?       // nil = don't change
    var pan: Float?
    var muted: Bool?
    var effectBypasses: [Bool]?
    
    init(channelId: UUID, volume: Float? = nil, pan: Float? = nil, muted: Bool? = nil, effectBypasses: [Bool]? = nil) {
        self.channelId = channelId
        self.volume = volume
        self.pan = pan
        self.muted = muted
        self.effectBypasses = effectBypasses
    }
}
