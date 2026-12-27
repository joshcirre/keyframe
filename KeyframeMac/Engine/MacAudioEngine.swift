import AVFoundation
import AudioToolbox
import CoreAudio
import QuartzCore

/// Core audio engine for macOS - manages the entire audio graph
/// Adapted from iOS AudioEngine, removing AVAudioSession (not needed on macOS)
final class MacAudioEngine: ObservableObject {

    // MARK: - Singleton

    #if DEBUG && KEYFRAME_REHEARSAL
    static let shared = MacRehearsal.makeEngine()
    #else
    static let shared = MacAudioEngine()
    #endif

    // MARK: - Published Properties

    @Published private(set) var isRunning = false
    @Published private(set) var startFailure: String?
    var studioIsLive = false
    @Published private(set) var cpuUsage: Float = 0.0
    @Published private(set) var peakLevel: Float = -60.0
    @Published private(set) var isRestoringPlugins = false
    @Published private(set) var restorationProgress: String = ""

    /// Set restoration state (for external progress tracking)
    func setRestorationState(_ isRestoring: Bool, progress: String) {
        DispatchQueue.main.async {
            self.isRestoringPlugins = isRestoring
            self.restorationProgress = progress
        }
    }

    // Audio Device Selection
    @Published private(set) var outputs: MacAudioOutputs

    func selectOutput(_ choice: MacAudioOutputs.Choice) {
        outputs.select(choice)
    }

    /// Callback when master volume changes (for iOS sync)
    var onMasterVolumeChanged: ((Float) -> Void)?
    var onChannelStateChanged: (() -> Void)?

    /// Called on the main thread when channels or their MIDI settings change
    var onRoutingChanged: (() -> Void)?

    /// Called by panic so note tracking can be cleared along with the sound
    var onPanic: (() -> Void)?

    @Published var masterVolume: Float = 1.0 {
        didSet {
            masterMixer.outputVolume = masterVolume
            if oldValue != masterVolume {
                onMasterVolumeChanged?(masterVolume)
            }
        }
    }

    // MARK: - Host Transport / Tempo

    @Published private(set) var currentTempo: Double = 120.0
    @Published private(set) var isTransportPlaying: Bool = true

    private var currentBeatPosition: Double = 0.0
    private var lastRenderTime: Double = 0

    // MARK: - Audio Engine

    private let engine: AVAudioEngine
    private let loadAudioUnit: MacAudioUnitLoader
    private let masterMixer = AVAudioMixerNode()

    var currentInputName: String {
        guard let deviceID = Self.defaultDeviceID(kAudioHardwarePropertyDefaultInputDevice), let name = getDeviceName(deviceID) else {
            return "System Input"
        }
        return name
    }

    var inputChannelCount: Int {
        Int(engine.inputNode.outputFormat(forBus: 0).channelCount)
    }

    // MARK: - Channel Strips

    private(set) var channelStrips: [MacChannelStrip] = [] {
        didSet { onRoutingChanged?() }
    }

    /// Changes whenever a restoration in progress should no longer take effect
    private var restorationToken = UUID()
    private var finishRestoration: (() -> Void)?

    // MARK: - Backing Track Player

    private var trackPlayerNode: AVAudioPlayerNode?
    private var trackAudioFile: AVAudioFile?
    private var trackLoopBuffer: AVAudioPCMBuffer?
    private var trackMixerNode: AVAudioMixerNode?
    private(set) var currentBackingTrack: BackingTrack?

    /// Identifies the scheduled playback. Stopping a player also calls its completion
    /// handler, so a handler only counts while its schedule is still the current one.
    private var trackSchedule: UUID?
    private var trackStartOffset: Double = 0

    @Published private(set) var isBackingTrackPlaying = false
    @Published private(set) var backingTrackPosition: Double = 0
    @Published private(set) var backingTrackDuration: Double = 0

    private var backingTrackTimer: Timer?

    // MARK: - Metering

    private var meteringTimer: Timer?
    private let meter = SignalMeter()
    private var smoothedCPUUsage: Float = 0

    // MARK: - Initialization

    init(
        defaults: UserDefaults = .standard,
        engine: AVAudioEngine = AVAudioEngine(),
        loader: @escaping MacAudioUnitLoader = MacChannelStrip.systemLoader
    ) {
        self.engine = engine
        outputs = MacAudioOutputs(defaults: defaults) { requested in
            // The system preference belongs to macOS. Only change this graph.
            guard !engine.isInManualRenderingMode,
                  let id = requested ?? Self.defaultDeviceID(kAudioHardwarePropertyDefaultOutputDevice)
            else { return false }
            return Self.setOutputDevice(id, on: engine)
        }
        self.loadAudioUnit = loader
        setupAudioGraph()
        refreshOutputDevices(restoring: true)
    }

    deinit {
        stop()
        meteringTimer?.invalidate()
    }

    // MARK: - Audio Graph Setup

    private func setupAudioGraph() {
        // Attach master mixer to engine
        engine.attach(masterMixer)

        // Connect master mixer to output
        let outputFormat = engine.outputNode.inputFormat(forBus: 0)
        engine.connect(masterMixer, to: engine.outputNode, format: outputFormat)

        // Enable metering on master mixer
        masterMixer.installTap(onBus: 0, bufferSize: 1024, format: nil) { [meter] buffer, _ in
            meter.observe(buffer)
        }

        print("MacAudioEngine: Audio graph configured")
    }

    private func connectChannelToMaster(_ channel: MacChannelStrip) {
        let format = engine.outputNode.inputFormat(forBus: 0)
        engine.connect(channel.outputNode, to: masterMixer, format: format)
        print("MacAudioEngine: Connected channel \(channel.index) to master (format: \(format.sampleRate)Hz, \(format.channelCount)ch)")
    }

    /// Verify and fix channel connections to master mixer (call after modifying channel chains)
    func ensureChannelConnections() {
        for (index, channel) in channelStrips.enumerated() {
            let connections = engine.outputConnectionPoints(for: channel.outputNode, outputBus: 0)
            if connections.isEmpty {
                print("🔌 MacAudioEngine: Channel \(index) disconnected from master - reconnecting...")
                connectChannelToMaster(channel)
            }
        }
    }

    // MARK: - Engine Control

    func start() {
        attemptStart { try engine.start() }
    }

    func attemptStart(_ startEngine: () throws -> Void) {
        guard !isRunning else { return }
        guard !studioIsLive else {
            startFailure = "Stop Live in Keyframe Studio before starting the mixer."
            return
        }

        do {
            // Log audio graph state before starting
            print("MacAudioEngine: Starting engine...")
            print("MacAudioEngine: Master mixer attached: \(engine.attachedNodes.contains(masterMixer))")
            print("MacAudioEngine: Output node format: \(engine.outputNode.inputFormat(forBus: 0))")
            print("MacAudioEngine: Channel count: \(channelStrips.count)")

            try startEngine()
            startFailure = nil
            isRunning = true
            startMetering()
            print("MacAudioEngine: Started successfully")
        } catch {
            startFailure = error.localizedDescription
            print("MacAudioEngine: Failed to start: \(error)")
        }
    }

    func stop() {
        guard isRunning else { return }

        engine.stop()
        isRunning = false
        stopMetering()
        print("MacAudioEngine: Stopped")
    }

    func restart() {
        stop()
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { [weak self] in
            self?.start()
        }
    }

    /// Send all notes off to all channels (panic button)
    func panicAllNotesOff() {
        onPanic?()
        for channel in channelStrips {
            channel.sendAllNotesOff()
        }
        print("MacAudioEngine: Panic - all notes off")
    }

    // MARK: - Channel Management

    /// - Parameter id: The id of the channel's configuration
    @discardableResult
    func addChannel(kind: MacChannelKind = .instrument, id: UUID = UUID()) -> MacChannelStrip {
        let wasRunning = isRunning
        if kind == .audioInput && wasRunning { stop() }

        let channel = MacChannelStrip(engine: engine, index: channelStrips.count, id: id, kind: kind, loader: loadAudioUnit)
        channel.onMixerStateChanged = { [weak self] in
            self?.onChannelStateChanged?()
        }
        channel.onSoloChanged = { [weak self] in
            self?.updateSolo()
        }
        channel.onRoutingChanged = { [weak self] in
            self?.onRoutingChanged?()
        }
        channel.onChainRebuilt = { [weak self] in
            self?.ensureChannelConnections()
        }
        channelStrips.append(channel)
        connectChannelToMaster(channel)
        updateSolo()
        if kind == .audioInput {
            useAudioInput(for: channel)
        }

        if kind == .audioInput && wasRunning { start() }
        return channel
    }

    func removeChannel(at index: Int) {
        guard index < channelStrips.count else { return }

        let channel = channelStrips.remove(at: index)
        channel.cleanup()
        if channel.kind == .audioInput {
            connectAudioInputs()
        }

        // Re-index remaining channels
        for (i, ch) in channelStrips.enumerated() {
            ch.index = i
        }
        updateSolo()

        print("MacAudioEngine: Removed channel at index \(index), \(channelStrips.count) remaining")
    }

    func removeAllChannels() {
        cancelRestoration()
        let removed = channelStrips
        channelStrips.removeAll()
        for channel in removed {
            channel.cleanup()
        }
        connectAudioInputs()
        print("MacAudioEngine: Removed all channels")
    }

    // MARK: - Audio Input

    /// Route the Mac's current hardware input through a channel
    func useAudioInput(for channel: MacChannelStrip) {
        channel.useAudioInput()
        connectAudioInputs()
    }

    func useInstrumentSource(for channel: MacChannelStrip) {
        channel.useInstrumentSource()
        connectAudioInputs()
    }

    /// The single owner of the hardware input's connections. The node has one output bus, so
    /// every channel that listens to it has to be connected in the same call.
    private func connectAudioInputs() {
        let destinations = channelStrips.compactMap(\.audioInputDestination)

        // Touching the input node asks for the microphone, so leave it alone until needed
        guard !destinations.isEmpty || isAudioInputConnected else { return }

        engine.disconnectNodeOutput(engine.inputNode)
        isAudioInputConnected = false

        let format = engine.inputNode.outputFormat(forBus: 0)
        guard !destinations.isEmpty else { return }
        guard format.sampleRate > 0, format.channelCount > 0 else {
            print("MacAudioEngine: Audio input format is not ready")
            return
        }
        engine.connect(
            engine.inputNode,
            to: destinations.map { AVAudioConnectionPoint(node: $0, bus: 0) },
            fromBus: 0,
            format: format
        )
        isAudioInputConnected = true
    }

    private var isAudioInputConnected = false

    // MARK: - Solo

    private var isSoloUpdateSuspended = false

    /// While any channel is soloed, the others are silent. Their own mute is not changed.
    private func updateSolo() {
        guard !isSoloUpdateSuspended else { return }
        let isAnySoloed = channelStrips.contains(where: \.isSoloed)
        for channel in channelStrips {
            channel.isSilencedBySolo = isAnySoloed && !channel.isSoloed
        }
    }

    func channel(at index: Int) -> MacChannelStrip? {
        guard index < channelStrips.count else { return nil }
        return channelStrips[index]
    }

    // MARK: - Plugin Restoration

    /// Abandon a restoration in progress. Its late plugin loads no longer have any effect.
    private func cancelRestoration() {
        restorationToken = UUID()
        finishRestoration = nil
        setRestorationState(false, progress: "")
    }

    /// Opening another show cancels the old completion. Explicitly continuing
    /// must instead run that completion once so the loaded channels can play.
    func continueWithLoadedPlugins() {
        guard let finish = finishRestoration else { return }
        cancelRestoration()
        channelStrips.forEach { $0.abandonPendingRestore() }
        finish()
    }

    /// Replace every channel with the configured ones and load their plugins.
    /// Channels load side by side; within a channel, plugins load in order.
    /// The completion is not called if another show replaces this one first.
    func restoreChannels(from configs: [MacChannelConfiguration], completion: @escaping () -> Void) {
        removeAllChannels()
        let token = restorationToken

        for config in configs {
            let channel = addChannel(kind: config.kind, id: config.id)
            channel.name = config.name
            channel.volume = config.volume
            channel.pan = config.pan
            channel.isMuted = config.isMuted
            if config.kind == .instrument {
                channel.midiChannel = config.midiChannel
                channel.midiSourceName = config.midiSourceName
                channel.scaleFilterEnabled = config.scaleFilterEnabled
                channel.isChordPadTarget = config.isChordPadTarget
            }
        }

        let totalPlugins = configs.reduce(0) { total, config in
            total + config.effects.count + (config.kind == .instrument && config.instrument != nil ? 1 : 0)
        }
        guard totalPlugins > 0 else {
            print("MacAudioEngine: No plugins to restore")
            completion()
            return
        }

        finishRestoration = completion
        setRestorationState(true, progress: "Loading 0 of \(totalPlugins) plugins")
        var loadedPlugins = 0
        var remainingChannels = configs.count

        for (channel, config) in zip(channelStrips, configs) {
            channel.restorePlugins(
                instrument: config.kind == .instrument ? config.instrument : nil,
                effects: config.effects,
                onPluginFinished: { [weak self] plugin, success in
                    guard let self, self.restorationToken == token else { return }
                    loadedPlugins += 1
                    let result = success ? "Loaded" : "Couldn’t load"
                    self.setRestorationState(true, progress: "\(loadedPlugins) of \(totalPlugins) · \(result) \(plugin.name)")
                },
                completion: { [weak self] in
                    guard let self, self.restorationToken == token else { return }
                    remainingChannels -= 1
                    guard remainingChannels == 0 else { return }
                    let finish = self.finishRestoration
                    self.finishRestoration = nil
                    self.setRestorationState(false, progress: "")
                    print("MacAudioEngine: All plugins restored")
                    finish?()
                }
            )
        }
    }

    // MARK: - Tempo / Host Transport

    func setTempo(_ bpm: Double) {
        currentTempo = bpm
        print("MacAudioEngine: Tempo set to \(bpm) BPM")

        for strip in channelStrips {
            strip.updateMusicalContext(tempo: bpm, isPlaying: isTransportPlaying)
        }
    }

    func setTransportPlaying(_ playing: Bool) {
        isTransportPlaying = playing
        if playing {
            currentBeatPosition = 0
        }

        for strip in channelStrips {
            strip.updateMusicalContext(tempo: currentTempo, isPlaying: playing)
        }
    }

    func createMusicalContextBlock() -> AUHostMusicalContextBlock {
        return { [weak self] (
            currentTempo: UnsafeMutablePointer<Double>?,
            timeSignatureNumerator: UnsafeMutablePointer<Double>?,
            timeSignatureDenominator: UnsafeMutablePointer<Int>?,
            currentBeatPosition: UnsafeMutablePointer<Double>?,
            sampleOffsetToNextBeat: UnsafeMutablePointer<Int>?,
            currentMeasureDownbeatPosition: UnsafeMutablePointer<Double>?
        ) -> Bool in
            guard let self = self else { return false }

            currentTempo?.pointee = self.currentTempo
            timeSignatureNumerator?.pointee = 4.0
            timeSignatureDenominator?.pointee = 4
            currentBeatPosition?.pointee = self.currentBeatPosition
            sampleOffsetToNextBeat?.pointee = 0
            currentMeasureDownbeatPosition?.pointee = floor(self.currentBeatPosition / 4.0) * 4.0

            return true
        }
    }

    // MARK: - Metering

    private func startMetering() {
        meteringTimer = Timer.scheduledTimer(withTimeInterval: 0.25, repeats: true) { [weak self] _ in
            guard let self = self else { return }
            self.updateCPUUsage(self.getProcessCPUUsage())

            let pending = self.meter.takeDecibels()
            let newLevel = max(pending, self.peakLevel - 6.0)
            // Only update if changed significantly to reduce SwiftUI updates
            if abs(self.peakLevel - newLevel) > 1.5 {
                self.peakLevel = newLevel
            }
        }
    }

    private func stopMetering() {
        meteringTimer?.invalidate()
        meteringTimer = nil
        smoothedCPUUsage = 0
        cpuUsage = 0
        _ = meter.takeDecibels()
        peakLevel = SignalMeter.floor
        channelStrips.forEach { $0.resetMeter() }
    }

    /// Smooth every sample, including small changes. Skipping samples that
    /// move the display less than two points could leave it stuck at zero.
    func updateCPUUsage(_ measured: Float) {
        smoothedCPUUsage = min(100, max(0, smoothedCPUUsage * 0.7 + measured * 0.3))
        let displayed = smoothedCPUUsage.rounded()
        if cpuUsage != displayed { cpuUsage = displayed }
    }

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

        // task_threads returns a send right for each thread as well as the list.
        for i in 0..<Int(threadsCount) {
            mach_port_deallocate(task, threads[i])
        }
        let size = vm_size_t(Int(threadsCount) * MemoryLayout<thread_t>.stride)
        vm_deallocate(task, vm_address_t(bitPattern: threads), size)

        // Divide by number of CPU cores to get percentage of total system capacity
        let coreCount = Float(ProcessInfo.processInfo.activeProcessorCount)
        return totalCPU / max(1, coreCount)
    }

    // MARK: - Preset Application

    /// Recall captured channel states. States are matched by channel id only: a state whose
    /// channel is gone must not land on whichever channel now has its position.
    func applyChannelStates(_ states: [MacChannelState], spilloverEnabled: Bool = false) {
        isSoloUpdateSuspended = true
        for state in states {
            guard let channel = channelStrips.first(where: { $0.id == state.channelId }) else { continue }
            channel.applyStateWithSpillover(
                volume: state.volume,
                pan: state.pan,
                mute: state.isMuted,
                spilloverEnabled: spilloverEnabled
            )
            channel.isSoloed = state.isSoloed
        }
        isSoloUpdateSuspended = false
        updateSolo()
    }

    func applyChannelStates(_ states: [MacChannelPresetState]) {
        for state in states {
            if let channel = channelStrips.first(where: { $0.id == state.channelId }) {
                applyStateToChannel(state, channel: channel)
            }
        }
    }

    /// The current mixer as channel states, for capturing into a section
    func captureChannelStates() -> [MacChannelState] {
        channelStrips.enumerated().map { index, channel in
            MacChannelState(
                channelId: channel.id,
                channelIndex: index,
                volume: channel.volume,
                pan: channel.pan,
                isMuted: channel.isMuted,
                isSoloed: channel.isSoloed
            )
        }
    }

    private func applyStateToChannel(_ state: MacChannelPresetState, channel: MacChannelStrip) {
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

    // MARK: - Audio Output Device Selection

    func refreshOutputDevices(restoring: Bool = false) {
        var propertyAddress = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDevices,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )

        var dataSize: UInt32 = 0
        var status = AudioObjectGetPropertyDataSize(
            AudioObjectID(kAudioObjectSystemObject),
            &propertyAddress,
            0,
            nil,
            &dataSize
        )

        guard status == noErr else {
            outputs.scanFailed()
            print("MacAudioEngine: Failed to get device list size: \(status)")
            return
        }

        let deviceCount = Int(dataSize) / MemoryLayout<AudioDeviceID>.size
        var deviceIDs = [AudioDeviceID](repeating: 0, count: deviceCount)

        status = AudioObjectGetPropertyData(
            AudioObjectID(kAudioObjectSystemObject),
            &propertyAddress,
            0,
            nil,
            &dataSize,
            &deviceIDs
        )

        guard status == noErr else {
            outputs.scanFailed()
            print("MacAudioEngine: Failed to get device list: \(status)")
            return
        }

        var outputDevices: [AudioDeviceInfo] = []

        for deviceID in deviceIDs {
            // Check if device has output channels
            var outputAddress = AudioObjectPropertyAddress(
                mSelector: kAudioDevicePropertyStreamConfiguration,
                mScope: kAudioDevicePropertyScopeOutput,
                mElement: kAudioObjectPropertyElementMain
            )

            var outputSize: UInt32 = 0
            status = AudioObjectGetPropertyDataSize(deviceID, &outputAddress, 0, nil, &outputSize)

            if status == noErr && outputSize > 0 {
                let channelCount = Self.channelCount(byteSize: outputSize) { size, buffer in
                    AudioObjectGetPropertyData(deviceID, &outputAddress, 0, nil, &size, buffer)
                }

                if channelCount > 0, let name = getDeviceName(deviceID) {
                    let uid = getDeviceUID(deviceID)
                    outputDevices.append(AudioDeviceInfo(
                        id: deviceID,
                        name: name,
                        uid: uid,
                        isOutput: true
                    ))
                }
            }
        }

        // This scan already runs synchronously. Restore once the list is
        // known, before the first note, without a delayed change mid-song.
        outputs.refresh(outputDevices, restoring: restoring)
    }

    /// Read an AudioBufferList and add up its channels. A device reports one buffer per
    /// stream, so the list is usually larger than the AudioBufferList struct itself.
    static func channelCount(
        byteSize: UInt32,
        read: (inout UInt32, UnsafeMutableRawPointer) -> OSStatus
    ) -> Int {
        let capacity = max(Int(byteSize), MemoryLayout<AudioBufferList>.size)
        let storage = UnsafeMutableRawPointer.allocate(
            byteCount: capacity,
            alignment: MemoryLayout<AudioBufferList>.alignment
        )
        defer { storage.deallocate() }
        storage.initializeMemory(as: UInt8.self, repeating: 0, count: capacity)

        var size = byteSize
        guard read(&size, storage) == noErr else { return 0 }
        let buffers = UnsafeMutableAudioBufferListPointer(storage.assumingMemoryBound(to: AudioBufferList.self))
        return buffers.reduce(0) { $0 + Int($1.mNumberChannels) }
    }

    private func getDeviceName(_ deviceID: AudioDeviceID) -> String? {
        deviceString(deviceID, selector: kAudioObjectPropertyName)
    }

    /// Core Audio returns a retained CFString for a device name or UID. Keep the
    /// output slot unmanaged until the call succeeds, then transfer ownership to ARC.
    private func deviceString(_ deviceID: AudioDeviceID, selector: AudioObjectPropertySelector) -> String? {
        var address = AudioObjectPropertyAddress(
            mSelector: selector,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var value: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout.size(ofValue: value))
        let status = AudioObjectGetPropertyData(deviceID, &address, 0, nil, &size, &value)
        guard status == noErr, let value else { return nil }
        return value.takeRetainedValue() as String
    }

    private static func defaultDeviceID(_ selector: AudioObjectPropertySelector) -> AudioDeviceID? {
        var address = AudioObjectPropertyAddress(
            mSelector: selector,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var deviceID = AudioDeviceID(0)
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        let status = AudioObjectGetPropertyData(
            AudioObjectID(kAudioObjectSystemObject),
            &address,
            0,
            nil,
            &size,
            &deviceID
        )
        return status == noErr && deviceID != 0 ? deviceID : nil
    }

    private func getDeviceUID(_ deviceID: AudioDeviceID) -> String? {
        deviceString(deviceID, selector: kAudioDevicePropertyDeviceUID)
    }

    private static func setOutputDevice(_ deviceID: AudioDeviceID, on engine: AVAudioEngine) -> Bool {
        guard let audioUnit = engine.outputNode.audioUnit else { return false }
        var id = deviceID
        return AudioUnitSetProperty(
            audioUnit, kAudioOutputUnitProperty_CurrentDevice,
            kAudioUnitScope_Global, 0, &id, UInt32(MemoryLayout<AudioDeviceID>.size)
        ) == noErr
    }

    // MARK: - Backing Track Player

    /// Load a backing track for playback. If it cannot be loaded, no track is loaded: the
    /// previous song's track must never play in its place.
    @discardableResult
    func loadBackingTrack(_ track: BackingTrack) -> Bool {
        unloadBackingTrack()

        guard let url = track.resolveBookmark() else {
            print("MacAudioEngine: Failed to resolve backing track bookmark")
            return false
        }

        _ = url.startAccessingSecurityScopedResource()
        defer { url.stopAccessingSecurityScopedResource() }

        do {
            let audioFile = try AVAudioFile(forReading: url)
            guard audioFile.length > 0, AVAudioFrameCount(exactly: audioFile.length) != nil else {
                print("MacAudioEngine: Invalid backing track length")
                return false
            }
            trackAudioFile = audioFile
            currentBackingTrack = track

            // Calculate duration
            let sampleRate = audioFile.processingFormat.sampleRate
            let frameCount = Double(audioFile.length)
            backingTrackDuration = frameCount / sampleRate

            // Setup player node if needed
            if trackPlayerNode == nil {
                setupTrackPlayer()
            }

            if track.loopEnabled {
                trackLoopBuffer = shortLoopBuffer(for: audioFile)
            }

            print("MacAudioEngine: Loaded backing track '\(track.name)' (\(String(format: "%.1f", backingTrackDuration))s)")
            return true

        } catch {
            print("MacAudioEngine: Failed to load backing track: \(error)")
            return false
        }
    }

    /// Tiny loops can run out faster than the file reader can refill them.
    /// Cache at most 1 MiB on load. Let the streaming player convert other formats.
    private func shortLoopBuffer(for file: AVAudioFile) -> AVAudioPCMBuffer? {
        let format = file.processingFormat
        guard let output = trackPlayerNode?.outputFormat(forBus: 0),
              format.sampleRate == output.sampleRate, format.channelCount == output.channelCount,
              format.commonFormat == .pcmFormatFloat32, !format.isInterleaved,
              file.length > 0, file.length <= 262_144 / max(1, Int64(format.channelCount)),
              let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(file.length))
        else { return nil }

        defer { file.framePosition = 0 }
        do {
            try file.read(into: buffer)
            return buffer.frameLength == file.length ? buffer : nil
        } catch {
            return nil
        }
    }

    /// Stop playback and forget the current track
    func unloadBackingTrack() {
        stopBackingTrack()
        trackAudioFile = nil
        trackLoopBuffer = nil
        currentBackingTrack = nil
        backingTrackDuration = 0
    }

    /// Load and immediately start playing a backing track
    func loadAndPlayBackingTrack(_ track: BackingTrack) {
        if loadBackingTrack(track) {
            startBackingTrack()
        }
    }

    private func setupTrackPlayer() {
        let playerNode = AVAudioPlayerNode()
        let mixerNode = AVAudioMixerNode()

        engine.attach(playerNode)
        engine.attach(mixerNode)

        // Connect player -> track mixer -> master mixer
        let format = engine.outputNode.inputFormat(forBus: 0)
        engine.connect(playerNode, to: mixerNode, format: format)
        engine.connect(mixerNode, to: masterMixer, format: format)

        trackPlayerNode = playerNode
        trackMixerNode = mixerNode
    }

    /// Play or pause the backing track (for the transport button)
    func toggleBackingTrackPlayback() {
        if isBackingTrackPlaying {
            pauseBackingTrack()
        } else {
            startBackingTrack()
        }
    }

    /// Start or resume backing track playback
    func startBackingTrack() {
        guard !isBackingTrackPlaying, let playerNode = trackPlayerNode, trackAudioFile != nil else { return }

        // A player raises an exception when its engine is stopped
        guard engine.isRunning else {
            print("MacAudioEngine: Cannot play backing track, engine is stopped")
            return
        }

        // After a pause the rest of the track is still scheduled
        if trackSchedule == nil {
            guard scheduleBackingTrack(from: 0) else { return }
        }
        playerNode.play()

        isBackingTrackPlaying = true
        startBackingTrackTimer()

        // Apply volume from track settings
        if let track = currentBackingTrack {
            trackMixerNode?.outputVolume = track.volume
        }
    }

    func pauseBackingTrack() {
        trackPlayerNode?.pause()
        isBackingTrackPlaying = false
        stopBackingTrackTimer()
    }

    /// Stop backing track playback
    func stopBackingTrack() {
        if trackSchedule != nil {
            trackSchedule = nil
            trackPlayerNode?.stop()
        }
        isBackingTrackPlaying = false
        backingTrackPosition = 0
        stopBackingTrackTimer()
    }

    /// Seek to a position in the backing track
    func seekBackingTrack(to seconds: Double) {
        guard scheduleBackingTrack(from: seconds) else { return }
        backingTrackPosition = trackStartOffset

        if isBackingTrackPlaying && engine.isRunning {
            trackPlayerNode?.play()
        }
    }

    /// Replace whatever is scheduled with the track from `seconds` to its end
    private func scheduleBackingTrack(from seconds: Double) -> Bool {
        guard let playerNode = trackPlayerNode,
              let audioFile = trackAudioFile, seconds.isFinite else { return false }

        let sampleRate = audioFile.processingFormat.sampleRate
        let position = min(max(0, seconds), backingTrackDuration)
        let startFrame = min(AVAudioFramePosition(position * sampleRate), audioFile.length - 1)

        let schedule = UUID()
        let replacingPlayback = trackSchedule != nil
        trackSchedule = schedule
        trackStartOffset = Double(startFrame) / sampleRate
        if replacingPlayback { playerNode.stop() }

        if let loop = trackLoopBuffer {
            if startFrame > 0 {
                playerNode.scheduleSegment(audioFile, startingFrame: startFrame,
                                           frameCount: AVAudioFrameCount(audioFile.length - startFrame), at: nil)
            }
            playerNode.scheduleBuffer(loop, at: nil, options: .loops)
        } else {
            enqueueTrackSegment(audioFile, from: startFrame, schedule: schedule)
            if currentBackingTrack?.loopEnabled == true {
                // Queue the next pass so the seam doesn't wait for the UI thread.
                enqueueTrackSegment(audioFile, from: 0, schedule: schedule)
            }
        }
        return true
    }

    private func enqueueTrackSegment(_ audioFile: AVAudioFile, from startFrame: AVAudioFramePosition, schedule: UUID) {
        trackPlayerNode?.scheduleSegment(
            audioFile,
            startingFrame: startFrame,
            frameCount: AVAudioFrameCount(audioFile.length - startFrame),
            at: nil,
            completionCallbackType: engine.isInManualRenderingMode ? .dataRendered : .dataPlayedBack
        ) { [weak self] _ in
            DispatchQueue.main.async {
                self?.handleTrackPlaybackComplete(of: schedule)
            }
        }
    }

    private func handleTrackPlaybackComplete(of schedule: UUID) {
        guard trackSchedule == schedule else { return }

        if currentBackingTrack?.loopEnabled == true, let audioFile = trackAudioFile, engine.isRunning {
            enqueueTrackSegment(audioFile, from: 0, schedule: schedule)
        } else {
            stopBackingTrack()
        }
    }

    private func startBackingTrackTimer() {
        stopBackingTrackTimer()
        backingTrackTimer = Timer.scheduledTimer(withTimeInterval: 0.1, repeats: true) { [weak self] _ in
            self?.updateBackingTrackPosition()
        }
    }

    private func stopBackingTrackTimer() {
        backingTrackTimer?.invalidate()
        backingTrackTimer = nil
    }

    private func updateBackingTrackPosition() {
        guard let playerNode = trackPlayerNode,
              let nodeTime = playerNode.lastRenderTime,
              let playerTime = playerNode.playerTime(forNodeTime: nodeTime) else { return }

        let elapsed = trackStartOffset + Double(playerTime.sampleTime) / playerTime.sampleRate
        if currentBackingTrack?.loopEnabled == true, backingTrackDuration > 0 {
            backingTrackPosition = elapsed.truncatingRemainder(dividingBy: backingTrackDuration)
        } else {
            backingTrackPosition = min(elapsed, backingTrackDuration)
        }
    }

    /// Update backing track volume
    func setBackingTrackVolume(_ volume: Float) {
        trackMixerNode?.outputVolume = volume
        currentBackingTrack?.volume = volume
    }
}

// MARK: - Audio Device Info

/// A menu checkmark means the output unit accepted the selection. A hardware
/// ID can be reused, so only a UID can identify the same interface on relaunch.
struct MacAudioOutputs {
    enum Choice: Hashable {
        case system
        case device(AudioDeviceID)
        case unavailable
    }

    private let defaults: UserDefaults
    private let key = "mac.selectedOutputDevice"
    private let change: (AudioDeviceID?) -> Bool
    private(set) var devices: [AudioDeviceInfo] = []
    private(set) var selection: Choice
    private(set) var problem: String?

    var selectedDevice: AudioDeviceInfo? {
        guard case .device(let id) = selection else { return nil }
        return devices.first { $0.id == id }
    }

    init(defaults: UserDefaults, change: @escaping (AudioDeviceID?) -> Bool) {
        self.defaults = defaults
        self.change = change
        selection = defaults.string(forKey: key) == nil ? .system : .unavailable
    }

    mutating func scanFailed() {
        problem = "Couldn’t read the audio outputs. Check the connection and refresh."
    }

    mutating func refresh(_ devices: [AudioDeviceInfo], restoring: Bool = false) {
        let current = selectedDevice
        self.devices = devices
        problem = nil
        if restoring, let uid = defaults.string(forKey: key),
           let device = devices.first(where: { $0.uid == uid }) {
            select(.device(device.id))
        } else if let current, !devices.contains(where: { $0.id == current.id && $0.uid == current.uid }) {
            // A refresh never reroutes the show. Let the player decide when
            // to return to an interface that has been reconnected.
            selection = .unavailable
        }
    }

    mutating func select(_ choice: Choice) {
        let requested: AudioDeviceInfo?
        switch choice {
        case .system: requested = nil
        case .device(let id):
            guard let device = devices.first(where: { $0.id == id }) else {
                problem = "This output is no longer available. Refresh the list and try again."
                return
            }
            requested = device
        case .unavailable: return
        }
        guard change(requested?.id) else {
            problem = "Couldn’t switch to \(requested?.name ?? "the system output"). Check the connection and try again."
            return
        }
        selection = choice
        if let uid = requested?.uid {
            defaults.set(uid, forKey: key)
        } else {
            defaults.removeObject(forKey: key)
        }
        problem = nil
    }
}

struct AudioDeviceInfo: Identifiable, Equatable {
    let id: AudioDeviceID
    let name: String
    let uid: String?
    let isOutput: Bool

    static func == (lhs: AudioDeviceInfo, rhs: AudioDeviceInfo) -> Bool {
        lhs.id == rhs.id
    }
}

// MARK: - Channel Preset State

struct MacChannelPresetState: Codable, Equatable {
    var channelId: UUID
    var volume: Float?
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
