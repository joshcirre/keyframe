import AVFoundation
import AudioToolbox
import QuartzCore
import Synchronization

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

    static let shared = AudioEngine()

    // MARK: - Observable Properties

    /// What the engine is actually doing. `shouldBePlaying` is what the performer asked for.
    private(set) var status: EngineStatus = .stopped
    var isRunning: Bool { status == .running }

    /// True from `start()` until `stop()`. Recovery only ever restarts audio while this is true.
    private(set) var shouldBePlaying = false

    private(set) var cpuUsage: Float = 0.0      // DSP load (0-100%)
    private(set) var peakLevel: Float = -60.0
    private(set) var isRestoringPlugins = false
    private(set) var restorationProgress: String = ""
    private(set) var currentInputName = "No Input"
    private(set) var currentOutputName = "Main Output"
    private(set) var inputChannelCount = 0
    private(set) var outputChannelCount = 2
    private(set) var availableAudioInputs: [AudioRoutePort] = []
    private(set) var availableOutputPairs: [AudioOutputPair] = [
        AudioOutputPair(id: 0, name: "MAIN 1/2", isAvailable: true)
    ]

    private var isFeedbackRoute = false
    /// True while audio channels are kept silent because they would feed back.
    var isInputSilenced: Bool { isFeedbackRoute && channelStrips.contains { $0.kind == .audioInput } }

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

    // Recovery
    @ObservationIgnored private var activeOutput: AudioOutputRoute?
    @ObservationIgnored private var lostOutput: AudioOutputRoute?
    @ObservationIgnored private var isInterrupted = false
    @ObservationIgnored private var pendingReconcile: DispatchWorkItem?

    // MARK: - Channel Strips

    private(set) var channelStrips: [ChannelStrip] = []
    
    // MARK: - Metering

    private var meteringTimer: Timer?
    private var cpuTimer: Timer?
    @ObservationIgnored private let pendingPeakLevel = Atomic<UInt32>((-60 as Float).bitPattern)  // Written by audio thread
    
    // MARK: - Initialization
    
    /// Tests pass a manually rendered engine and a fake loader. The app uses `shared`.
    init(
        engine: AVAudioEngine = AVAudioEngine(),
        usesAudioSession: Bool = true,
        pluginLoadTimeout: TimeInterval = 10,
        pluginLoader: @escaping PluginLoader = { description, completion in
            AVAudioUnit.instantiate(with: description, options: [], completionHandler: completion)
        }
    ) {
        self.engine = engine
        self.usesAudioSession = usesAudioSession
        self.pluginLoadTimeout = pluginLoadTimeout
        self.pluginLoader = pluginLoader

        setupAudioSession(allowsInput: false)
        setupAudioGraph()
        if usesAudioSession {
            setupNotifications()
        }
    }
    
    deinit {
        // Note: Can't call stop() from deinit due to MainActor isolation
        // Timer cleanup handled by ARC
    }
    
    // MARK: - Audio Session Setup
    
    private func setupAudioSession(allowsInput: Bool) {
        guard usesAudioSession else {
            audioInputEnabled = allowsInput
            return
        }
        let session = AVAudioSession.sharedInstance()

        do {

            if allowsInput {
                // iOS requires the playAndRecord category for live hardware input.
                // This is monitoring/processing, not a recording workflow.
                try session.setCategory(.playAndRecord, mode: .default, options: [.defaultToSpeaker])
            } else {
                // Configure for background audio playback
                // Using .playback category without .mixWithOthers ensures iOS keeps
                // the app running in background as the primary audio source
                try session.setCategory(.playback, mode: .default, options: [])
            }

            // Use 10ms buffer - iPhone 16 Pro Max can handle this easily
            // Provides good latency while leaving headroom for AUv3 plugins
            try session.setPreferredIOBufferDuration(0.010)

            // Don't force sample rate - let iOS negotiate with connected hardware
            // (e.g., Zoom AMS-22 supports 44.1/48/88.2/96 kHz via USB Audio Class 2.0)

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

    func setAudioInputEnabled(_ enabled: Bool) {
        guard enabled != audioInputEnabled else { return }

        withEngineStopped {
            setupAudioSession(allowsInput: enabled)
        }

        // The new route can take a moment to report its real format
        if enabled {
            scheduleReconcile(after: 0.2)
        }
    }

    func refreshAudioRouteInfo() {
        guard usesAudioSession else { return }
        let session = AVAudioSession.sharedInstance()
        let route = session.currentRoute
        silenceInputIfNeeded(inputs: route.inputs.map(\.portType), outputs: route.outputs.map(\.portType))

        let input = route.inputs.first
        let output = route.outputs.first
        currentInputName = input?.portName ?? "No Input"
        currentOutputName = output?.portName ?? "Main Output"
        inputChannelCount = input?.channels?.count ?? (audioInputEnabled ? max(1, Int(session.inputNumberOfChannels)) : 0)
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

    /// Instruments keep playing. Only live input goes silent, until the route is safe.
    func silenceInputIfNeeded(inputs: [AVAudioSession.Port], outputs: [AVAudioSession.Port]) {
        isFeedbackRoute = AudioOutputRoute.wouldFeedBack(inputs: inputs, outputs: outputs)
        channelStrips.forEach { $0.isInputSilenced = isFeedbackRoute }
    }

    func setPreferredAudioInput(portUID: String?) {
        guard usesAudioSession else { return }
        let session = AVAudioSession.sharedInstance()

        let selectInput = {
            do {
                if let portUID,
                   let input = session.availableInputs?.first(where: { $0.uid == portUID }) {
                    try session.setPreferredInput(input)
                } else {
                    try session.setPreferredInput(nil)
                }
                self.refreshAudioRouteInfo()
            } catch {
                print("AudioEngine: Failed to set preferred input: \(error)")
            }
        }

        if audioInputEnabled {
            withEngineStopped(selectInput)
            scheduleReconcile(after: 0.2)
        } else {
            selectInput()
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

        // A tap keeps the format it was installed with, so it has to follow the connection
        masterMixer.removeTap(onBus: 0)
        engine.connect(masterMixer, to: engine.outputNode, format: outputFormat)
        // Enable metering on master mixer (smaller buffer for lower latency)
        masterMixer.installTap(onBus: 0, bufferSize: 1024, format: nil) { [weak self] buffer, _ in
            self?.processMeterData(buffer: buffer)
        }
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
        let mixers = channelStrips.compactMap(\.inputMixer)
        guard !mixers.isEmpty else {
            if connectedInputFormat != nil {
                engine.disconnectNodeOutput(engine.inputNode)
                connectedInputFormat = nil
            }
            return
        }

        let format = engine.inputNode.inputFormat(forBus: 0)
        guard format.sampleRate > 0, format.channelCount > 0 else {
            print("AudioEngine: Input format not ready")
            connectedInputFormat = nil
            return
        }

        engine.connect(
            engine.inputNode,
            to: mixers.map { AVAudioConnectionPoint(node: $0, bus: 0) },
            fromBus: 0,
            format: format
        )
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

        let inputFormatChanged = channelStrips.contains { $0.kind == .audioInput }
            && engine.inputNode.inputFormat(forBus: 0) != connectedInputFormat
        guard !engine.isRunning || !isRunning || inputFormatChanged
                || engine.hardwareOutputFormat != connectedOutputFormat else { return }

        pauseEngine()
        if !startEngine(), attempt < 3 {
            scheduleReconcile(after: Double(attempt + 1) * 0.5, attempt: attempt + 1)
        }
    }

    /// The app is in front again. An interruption is not guaranteed to report its end.
    func recoverIfNeeded() {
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
    private func startEngine() -> Bool {
        guard !isRestoringPlugins else { return false }
        guard !isRunning || !engine.isRunning else { return true }

        do {
            try startGraph()
        } catch {
            print("AudioEngine: Failed to start: \(error)")
            print("AudioEngine: Retrying start after graph reset")
            engine.reset()
            connectedOutputFormat = nil
            do {
                try startGraph()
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

    private func startGraph() throws {
        // Ensure audio session is active for background audio
        if usesAudioSession {
            try AVAudioSession.sharedInstance().setActive(true, options: .notifyOthersOnDeactivation)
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
            startEngine()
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
            setupAudioSession(allowsInput: true)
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
        }
        channel.onMixerStateChanged = { [weak self, weak channel] in
            guard let self, let channel, !self.isBatchingMixerChanges else { return }
            self.onChannelMixerChanged?(channel)
        }
        channel.isInputSilenced = isFeedbackRoute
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

    private func startMetering() {
        stopMetering()
        // Consolidated timer for all metering (master + channels)
        // 50ms interval for smooth channel meter animation
        meteringTimer = Timer.scheduledTimer(withTimeInterval: 0.05, repeats: true) { [weak self] _ in
            Task { @MainActor in
                guard let self = self else { return }

                // Update master level (with slower decay for 50ms interval)
                let pending = Float(bitPattern: self.pendingPeakLevel.load(ordering: .relaxed))
                self.peakLevel = max(pending, self.peakLevel - 1.0)

                // Update all channel strip meters
                for channel in self.channelStrips {
                    channel.updateMeterFromEngine()
                }
            }
        }

        // Separate slower timer for CPU load (expensive to compute)
        cpuTimer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in
            Task { @MainActor in
                self?.updateDSPLoad()
            }
        }
    }
    
    private func stopMetering() {
        meteringTimer?.invalidate()
        meteringTimer = nil
        cpuTimer?.invalidate()
        cpuTimer = nil
    }
    
    nonisolated private func processMeterData(buffer: AVAudioPCMBuffer) {
        guard let channelData = buffer.floatChannelData else { return }

        let channelCount = Int(buffer.format.channelCount)
        let frameCount = Int(buffer.frameLength)

        var maxSample: Float = 0

        // Use stride for better performance with large buffers
        let stride = max(1, frameCount / 64)  // Sample ~64 points per buffer

        for channel in 0..<channelCount {
            var frame = 0
            while frame < frameCount {
                let sample = abs(channelData[channel][frame])
                if sample > maxSample {
                    maxSample = sample
                }
                frame += stride
            }
        }

        // Convert to dB and store for timer to read (no main thread dispatch!)
        let db = maxSample > 0 ? 20 * log10(maxSample) : -60
        pendingPeakLevel.store(db.bitPattern, ordering: .relaxed)
    }

    private func updateDSPLoad() {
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
    
    /// Apply a song's channel states directly (no MIDI CC needed!)
    func applyChannelStates(_ states: [ChannelPresetState]) {
        for state in states {
            if let channel = channel(id: state.channelId) {
                applyStateToChannel(state, channel: channel)
            }
        }
    }
    
    private func applyStateToChannel(_ state: ChannelPresetState, channel: ChannelStrip) {
        if let volume = state.volume {
            channel.volume = volume
        }
        if let pan = state.pan {
            channel.pan = pan
        }
        if let muted = state.muted {
            channel.isMuted = muted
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
