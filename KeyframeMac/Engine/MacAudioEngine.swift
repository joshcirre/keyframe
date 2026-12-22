import AVFoundation
import AudioToolbox
import CoreAudio
import QuartzCore

/// Core audio engine for macOS - manages the entire audio graph
/// Adapted from iOS AudioEngine, removing AVAudioSession (not needed on macOS)
final class MacAudioEngine: ObservableObject {

    // MARK: - Singleton

    static let shared = MacAudioEngine()

    // MARK: - Published Properties

    @Published private(set) var isRunning = false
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
    @Published private(set) var availableOutputDevices: [AudioDeviceInfo] = []
    @Published var selectedOutputDeviceID: AudioDeviceID? {
        didSet {
            if let deviceID = selectedOutputDeviceID {
                setOutputDevice(deviceID)
                saveOutputDeviceSelection()
            }
        }
    }

    private let defaults: UserDefaults
    private let outputDeviceKey = "mac.selectedOutputDevice"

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
        guard let deviceID = defaultInputDeviceID(), let name = getDeviceName(deviceID) else {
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

    // MARK: - Backing Track Player

    private var trackPlayerNode: AVAudioPlayerNode?
    private var trackAudioFile: AVAudioFile?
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
    private var pendingPeakLevel: Float = -60.0

    // MARK: - Initialization

    init(
        defaults: UserDefaults = .standard,
        engine: AVAudioEngine = AVAudioEngine(),
        loader: @escaping MacAudioUnitLoader = MacChannelStrip.systemLoader
    ) {
        self.defaults = defaults
        self.engine = engine
        self.loadAudioUnit = loader
        setupAudioGraph()
        refreshOutputDevices()
        restoreOutputDeviceSelection()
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
        masterMixer.installTap(onBus: 0, bufferSize: 1024, format: nil) { [weak self] buffer, time in
            self?.processMeterData(buffer: buffer)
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
        guard !isRunning else { return }

        do {
            // Log audio graph state before starting
            print("MacAudioEngine: Starting engine...")
            print("MacAudioEngine: Master mixer attached: \(engine.attachedNodes.contains(masterMixer))")
            print("MacAudioEngine: Output node format: \(engine.outputNode.inputFormat(forBus: 0))")
            print("MacAudioEngine: Channel count: \(channelStrips.count)")

            try engine.start()
            isRunning = true
            startMetering()
            print("MacAudioEngine: Started successfully")
        } catch {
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
    func cancelRestoration() {
        restorationToken = UUID()
        setRestorationState(false, progress: "")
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

        setRestorationState(true, progress: "Loading plugins...")
        var loadedPlugins = 0
        var remainingChannels = configs.count

        for (channel, config) in zip(channelStrips, configs) {
            channel.restorePlugins(
                instrument: config.kind == .instrument ? config.instrument : nil,
                effects: config.effects,
                onPluginFinished: { [weak self] plugin, success in
                    guard let self, self.restorationToken == token else { return }
                    loadedPlugins += 1
                    let result = success ? "Loaded" : "Could not load"
                    self.setRestorationState(true, progress: "\(loadedPlugins)/\(totalPlugins): \(result) \(plugin.name)")
                },
                completion: { [weak self] in
                    guard let self, self.restorationToken == token else { return }
                    remainingChannels -= 1
                    guard remainingChannels == 0 else { return }
                    self.setRestorationState(false, progress: "")
                    print("MacAudioEngine: All plugins restored")
                    completion()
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
            self.updateDSPLoad()

            let pending = self.pendingPeakLevel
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
    }

    private func processMeterData(buffer: AVAudioPCMBuffer) {
        guard let channelData = buffer.floatChannelData else { return }

        let channelCount = Int(buffer.format.channelCount)
        let frameCount = Int(buffer.frameLength)

        var maxSample: Float = 0
        let stride = max(1, frameCount / 64)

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

        let db = maxSample > 0 ? 20 * log10(maxSample) : -60
        pendingPeakLevel = db
    }

    private func updateDSPLoad() {
        let load = getProcessCPUUsage()
        let smoothed = self.cpuUsage * 0.7 + load * 0.3
        let newCPU = min(100, max(0, smoothed))
        // Only update if changed by >2% to reduce SwiftUI updates
        if abs(self.cpuUsage - newCPU) > 2.0 {
            self.cpuUsage = newCPU
        }
    }

    private func getProcessCPUUsage() -> Float {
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

        let size = vm_size_t(Int(threadsCount) * MemoryLayout<thread_t>.stride)
        vm_deallocate(task, vm_address_t(bitPattern: threads), size)

        // Divide by number of CPU cores to get percentage of total system capacity
        // This matches what Activity Monitor displays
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

    func refreshOutputDevices() {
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

        DispatchQueue.main.async {
            self.availableOutputDevices = outputDevices
            print("MacAudioEngine: Found \(outputDevices.count) output devices")
        }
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
        var propertyAddress = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyDeviceNameCFString,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )

        var name: CFString?
        var dataSize = UInt32(MemoryLayout<CFString?>.size)

        let status = AudioObjectGetPropertyData(deviceID, &propertyAddress, 0, nil, &dataSize, &name)

        if status == noErr, let name = name {
            return name as String
        }
        return nil
    }

    private func defaultInputDeviceID() -> AudioDeviceID? {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultInputDevice,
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
        var propertyAddress = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyDeviceUID,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )

        var uid: CFString?
        var dataSize = UInt32(MemoryLayout<CFString?>.size)

        let status = AudioObjectGetPropertyData(deviceID, &propertyAddress, 0, nil, &dataSize, &uid)

        if status == noErr, let uid = uid {
            return uid as String
        }
        return nil
    }

    private func setOutputDevice(_ deviceID: AudioDeviceID) {
        // Note: On macOS, we can change output device while engine is running
        // Stopping/restarting causes audio glitches and overload issues during startup
        let audioUnit = engine.outputNode.audioUnit!

        var deviceIDVar = deviceID
        let status = AudioUnitSetProperty(
            audioUnit,
            kAudioOutputUnitProperty_CurrentDevice,
            kAudioUnitScope_Global,
            0,
            &deviceIDVar,
            UInt32(MemoryLayout<AudioDeviceID>.size)
        )

        if status == noErr {
            print("MacAudioEngine: Output device set to ID \(deviceID)")
        } else {
            print("MacAudioEngine: Failed to set output device: \(status)")
        }
    }

    private func saveOutputDeviceSelection() {
        guard let deviceID = selectedOutputDeviceID,
              let device = availableOutputDevices.first(where: { $0.id == deviceID }) else { return }

        defaults.set(device.uid, forKey: outputDeviceKey)
    }

    private func restoreOutputDeviceSelection() {
        guard let savedUID = defaults.string(forKey: outputDeviceKey) else { return }

        // Delay slightly to allow device list to populate
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
            guard let self = self else { return }

            if let device = self.availableOutputDevices.first(where: { $0.uid == savedUID }) {
                self.selectedOutputDeviceID = device.id
                print("MacAudioEngine: Restored output device '\(device.name)'")
            }
        }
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

            print("MacAudioEngine: Loaded backing track '\(track.name)' (\(String(format: "%.1f", backingTrackDuration))s)")
            return true

        } catch {
            print("MacAudioEngine: Failed to load backing track: \(error)")
            return false
        }
    }

    /// Stop playback and forget the current track
    func unloadBackingTrack() {
        stopBackingTrack()
        trackAudioFile = nil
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
        trackSchedule = nil
        trackPlayerNode?.stop()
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
              let audioFile = trackAudioFile, audioFile.length > 0 else { return false }

        let sampleRate = audioFile.processingFormat.sampleRate
        let startFrame = min(max(0, AVAudioFramePosition(seconds * sampleRate)), audioFile.length - 1)

        let schedule = UUID()
        trackSchedule = schedule
        trackStartOffset = Double(startFrame) / sampleRate

        playerNode.stop()
        playerNode.scheduleSegment(
            audioFile,
            startingFrame: startFrame,
            frameCount: AVAudioFrameCount(audioFile.length - startFrame),
            at: nil,
            completionCallbackType: .dataPlayedBack
        ) { [weak self] _ in
            DispatchQueue.main.async {
                self?.handleTrackPlaybackComplete(of: schedule)
            }
        }
        return true
    }

    private func handleTrackPlaybackComplete(of schedule: UUID) {
        guard trackSchedule == schedule else { return }

        // Check if looping is enabled
        if let track = currentBackingTrack, track.loopEnabled, engine.isRunning {
            seekBackingTrack(to: 0)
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

        backingTrackPosition = trackStartOffset + Double(playerTime.sampleTime) / playerTime.sampleRate
    }

    /// Update backing track volume
    func setBackingTrackVolume(_ volume: Float) {
        trackMixerNode?.outputVolume = volume
        currentBackingTrack?.volume = volume
    }
}

// MARK: - Audio Device Info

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
