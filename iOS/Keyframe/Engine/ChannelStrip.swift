import AVFoundation
import AudioToolbox
import KeyframeKit
import UIKit

// MARK: - Plugin Slots

/// Creates an Audio Unit. Tests replace this to control completion order and failures.
typealias PluginLoader = (AudioComponentDescription, @escaping @Sendable (AVAudioUnit?, Error?) -> Void) -> Void

enum PluginLoadError: LocalizedError {
    case timedOut
    case missingUnit
    case channelUnavailable
    case maximumEffects

    var errorDescription: String? {
        switch self {
        case .timedOut: return "Plugin did not respond"
        case .missingUnit: return "Plugin returned no audio unit"
        case .channelUnavailable: return "Channel is no longer available"
        case .maximumEffects: return "Maximum effects reached"
        }
    }
}

enum PluginSlotStatus: Equatable {
    case waiting
    case loading
    case loaded
    case failed(PluginLoadMessage)
}

/// One plugin position in a channel. The slot exists whether or not the plugin loaded, so
/// a missing plugin keeps its place in the chain and its saved state.
struct PluginSlot: Identifiable {
    /// Matches `PluginConfiguration.id`.
    let id: UUID
    let name: String
    let componentDescription: AudioComponentDescription
    fileprivate(set) var status: PluginSlotStatus = .waiting
    fileprivate(set) var isBypassed = false
    fileprivate(set) var audioUnit: AVAudioUnit?

    /// Keep the last known preset for retry. An invalidated AU can no longer supply it.
    fileprivate var savedState: Data?
    fileprivate(set) var patch: SoundPatch?
    /// The saved preset could not be read, so it must not be replaced by the live state.
    fileprivate(set) var keepsSavedState = false
    /// Identifies the newest load attempt so older results can be ignored.
    fileprivate var attempt = 0

    var isFailed: Bool {
        if case .failed = status { return true }
        return false
    }

    fileprivate init(_ config: PluginConfiguration) {
        id = config.id
        name = config.name
        componentDescription = config.audioComponentDescription
        isBypassed = config.isBypassed
        savedState = config.presetData
        patch = config.patch
    }

    fileprivate init(id: UUID, name: String, componentDescription: AudioComponentDescription) {
        self.id = id
        self.name = name
        self.componentDescription = componentDescription
    }
}

/// The physical control holding a pedal down. One controller can have a pedal on each channel,
/// and any of its CCs can be mapped to a pedal.
struct PedalControl: Hashable {
    let sourceName: String?
    let channel: UInt8
    let inputCC: UInt8
}

/// Represents a single channel strip with instrument, effects, and mixing controls
@Observable
@MainActor
final class ChannelStrip: Identifiable {

    // MARK: - Properties

    /// Same as the channel's `ChannelConfiguration.id`.
    let id: UUID
    var index: Int
    var name: String
    var kind: ChannelKind = .instrument

    // MARK: - Audio Nodes

    private weak var engine: AVAudioEngine?
    private let mixer = AVAudioMixerNode()

    private(set) var instrumentSlot: PluginSlot? {
        didSet {
            // A new instrument starts with its pedals up
            if oldValue?.audioUnit !== instrumentSlot?.audioUnit {
                pedals.removeAll()
            }
        }
    }

    /// Insert effects (up to 4) in configured order, including any that failed to load.
    /// Effect indices everywhere refer to this list, which lines up with the saved configuration.
    private(set) var effectSlots: [PluginSlot] = []

    /// The instrument AUv3 (synthesizer/sampler)
    var instrument: AVAudioUnit? { instrumentSlot?.audioUnit }
    var instrumentInfo: AUv3Info?

    /// Loaded effects only. Use `effectSlots` when an index has to match the configuration.
    var effects: [AVAudioUnit] { effectSlots.compactMap(\.audioUnit) }
    var effectInfos: [AUv3Info] = []
    let maxEffects = 4
    @ObservationIgnored private var effectParameterCache: [String: AUParameter] = [:]

    var effectBypasses: [Bool] { effectSlots.map(\.isBypassed) }

    var failedSlots: [PluginSlot] {
        ([instrumentSlot].compactMap { $0 } + effectSlots).filter(\.isFailed)
    }

    /// Plugins playing their default sound because their saved one could not be read.
    var unreadableSlots: [PluginSlot] {
        ([instrumentSlot].compactMap { $0 } + effectSlots).filter(\.keepsSavedState)
    }

    /// AudioEngine connects the hardware to each strip in a single fan-out.
    @ObservationIgnored private(set) var inputMixer: AVAudioMixerNode?
    @ObservationIgnored private var inputConverter: AVAudioUnitTimeEffect?
    private(set) var inputJack: AudioInputJack?
    private(set) var jackUnavailable = false {
        didSet { updateInputGain() }
    }

    /// Set by AudioEngine while live input would feed back. Kept apart from volume and mute,
    /// which belong to the performer and are saved.
    @ObservationIgnored var isInputSilenced = false {
        didSet { updateInputGain() }
    }

    private func updateInputGain() {
        inputMixer?.outputVolume = isInputSilenced || jackUnavailable ? 0 : 1
    }

    @ObservationIgnored private let pluginLoader: PluginLoader
    @ObservationIgnored private let pluginLoadTimeout: TimeInterval
    @ObservationIgnored private let clock: HostTransportClock

    /// Asks AudioEngine to check this channel's connections after its chain changes.
    @ObservationIgnored var onChainRebuilt: (() -> Void)?

    /// Output node for connecting to master
    var outputNode: AVAudioMixerNode { mixer }

    // MARK: - Channel Controls

    @ObservationIgnored var onMixerStateChanged: (() -> Void)?

    @ObservationIgnored private var levelRamp: Task<Void, Never>?
    @ObservationIgnored private var recallingLevel = false
    var audibleGain: Float { mixer.outputVolume }

    /// A section writes its final state once, so saving during the fade never
    /// captures a half-faded patch. A fader touch or new recall takes over at once.
    func transition(volume next: Float?, mute: Bool?, seconds: Double) {
        levelRamp?.cancel()
        let from = audibleGain
        recallingLevel = true
        if let next { volume = next }
        if let mute { isMuted = mute }
        recallingLevel = false
        let to: Float = isMuted ? 0 : pow(volume, 2.2)
        guard seconds.isFinite, seconds > 0, from != to else {
            mixer.outputVolume = to
            return
        }
        let start = CACurrentMediaTime()
        levelRamp = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                do { try await Task.sleep(for: .milliseconds(12)) } catch { return }
                guard let self, !Task.isCancelled else { return }
                let x = Float(min(1, (CACurrentMediaTime() - start) / min(seconds, 120)))
                self.mixer.outputVolume = x == 1 ? to : from + (to - from) * x * x * (3 - 2 * x)
                if x == 1 { return }
            }
        }
    }

    private func setMixerLevel() {
        guard !recallingLevel else { return }
        levelRamp?.cancel()
        mixer.outputVolume = isMuted ? 0 : pow(volume, 2.2)
    }

    var volume: Float = 1.0 {
        didSet {
            setMixerLevel()
            if oldValue != volume {
                onMixerStateChanged?()
            }
        }
    }

    var pan: Float = 0.0 {
        didSet {
            mixer.pan = pan
            if oldValue != pan {
                onMixerStateChanged?()
            }
        }
    }

    var isMuted: Bool = false {
        didSet {
            setMixerLevel()
            if oldValue != isMuted {
                onMixerStateChanged?()
            }
        }
    }

    var isSoloed: Bool = false

    /// Intended hardware output pair for this channel. 0 = main output pair.
    var audioOutputPairIndex: Int = 0

    // MARK: - MIDI Settings

    /// MIDI channel this strip responds to (1-16, 0 = omni)
    var midiChannel: Int = 0

    /// MIDI source name this strip responds to (nil = any source, "__none__" = disabled)
    var midiSourceName: String? = "__none__"
    private(set) var bloomSlot: Int?

    /// Whether scale filtering is applied to incoming MIDI
    var scaleFilterEnabled: Bool = true

    /// Whether this channel handles ChordPad chord triggers
    var isChordPadTarget: Bool = false

    /// Whether this channel handles Single Note (secondary zone) triggers
    var isSingleNoteTarget: Bool = false

    /// Octave transpose (-3 to +3 octaves, each octave = 12 semitones)
    var octaveTranspose: Int = 0

    // MARK: - CC to Parameter Mappings

    /// Maps MIDI CC numbers to AUParameter addresses for direct parameter control.
    /// When a CC has a mapping, we set the parameter value directly instead of
    /// (or in addition to) sending raw MIDI CC which most synths ignore.
    var ccParameterMappings: [CCParameterMapping] = []

    /// Cached parameter references for fast lookup during CC processing
    @ObservationIgnored private var ccParamCache: [UInt8: (param: AUParameter, minValue: Float, range: Float)] = [:]

    // MARK: - Metering

    var peakLevel: Float = -60.0
    @ObservationIgnored private var meterTap: Bool = false
    @ObservationIgnored private let meter = SignalMeter()

    // MARK: - State

    var isInstrumentLoaded: Bool { instrument != nil }
    private var pendingInstrument: (id: UUID, name: String)?
    var loadingInstrumentName: String? {
        if let pendingInstrument { return pendingInstrument.name }
        return instrumentSlot?.status == .loading ? instrumentSlot?.name : nil
    }

    var isLoading: Bool {
        loadingInstrumentName != nil || effectSlots.contains { $0.status == .loading }
    }

    // MARK: - Initialization
    
    init(
        engine: AVAudioEngine,
        index: Int,
        id: UUID = UUID(),
        clock: HostTransportClock = HostTransportClock(),
        pluginLoadTimeout: TimeInterval = 10,
        pluginLoader: @escaping PluginLoader
    ) {
        self.engine = engine
        self.id = id
        self.clock = clock
        self.pluginLoadTimeout = pluginLoadTimeout
        self.pluginLoader = pluginLoader
        self.index = index
        self.name = "Channel \(index + 1)"
        
        setupMixer()
    }
    
    private func setupMixer() {
        guard let engine = engine else { return }

        engine.attach(mixer)
        mixer.outputVolume = volume
        mixer.pan = pan

        // Install metering tap with nil format - let AVAudioEngine negotiate
        // Using smaller buffer (1024) for lower latency metering
        mixer.installTap(onBus: 0, bufferSize: 1024, format: nil) { [meter] buffer, _ in
            meter.observe(buffer)
        }
        meterTap = true
        // Note: Meter updates are driven by AudioEngine's consolidated timer
    }

    /// Called by AudioEngine's consolidated metering timer
    func updateMeterFromEngine() {
        let pending = meter.takeDecibels()
        peakLevel = max(isMuted ? SignalMeter.floor : pending, peakLevel - 2.0)
    }

    func setMetering(_ enabled: Bool) {
        meter.setObserving(enabled)
        _ = meter.takeDecibels()
        peakLevel = SignalMeter.floor
    }

    // MARK: - Configuration

    /// Apply everything saved for this channel except its plugins.
    func apply(_ config: ChannelConfiguration) {
        applyRouting(config)
        inputJack = config.inputJack
        volume = config.volume
        pan = config.pan
        isMuted = config.isMuted
    }

    /// Apply MIDI routing and mappings. Mixer values are left alone because the live strip
    /// is the source of truth for them while playing.
    func applyRouting(_ config: ChannelConfiguration) {
        name = config.name
        audioOutputPairIndex = config.audioOutputPairIndex
        midiChannel = config.midiChannel
        midiSourceName = config.midiSourceName
        bloomSlot = config.bloomSlot
        scaleFilterEnabled = config.scaleFilterEnabled
        isChordPadTarget = config.isChordPadTarget
        isSingleNoteTarget = config.isSingleNoteTarget
        octaveTranspose = config.octaveTranspose
        ccParameterMappings = config.ccParameterMappings
        rebuildCCParamCache()
    }

    // MARK: - Plugin Restore

    /// Reserve a slot for every configured plugin. Nothing loads until `loadWaitingPlugins`.
    func prepareSlots(from config: ChannelConfiguration) {
        instrumentSlot = config.instrument.map { PluginSlot($0) }
        effectSlots = config.effects.map { PluginSlot($0) }
    }

    /// Load every waiting slot, one at a time and in chain order.
    func loadWaitingPlugins(onProgress: (PluginSlot) -> Void = { _ in }) async {
        for id in ([instrumentSlot?.id].compactMap { $0 } + effectSlots.map(\.id)) {
            guard let slot = slot(id), slot.status == .waiting else { continue }
            onProgress(slot)
            await load(slotID: id)
        }
        rebuildAudioChain()
        rebuildCCParamCache()
    }

    /// Give up on plugins that have not finished. Whatever arrives later is dropped.
    func abandonPendingLoads() {
        for slot in [instrumentSlot].compactMap({ $0 }) + effectSlots where slot.status == .waiting || slot.status == .loading {
            updateSlot(slot.id) {
                $0.status = .failed(.skipped)
                $0.attempt += 1
            }
        }
    }

    /// Try a failed plugin again, keeping its place, bypass and saved state.
    func retryPlugin(id: UUID) async {
        guard slot(id)?.isFailed == true else { return }
        guard await load(slotID: id) else { return }
        rebuildAudioChain()
        onChainRebuilt?()
        rebuildCCParamCache()
    }

    @discardableResult
    private func load(slotID id: UUID) async -> Bool {
        updateSlot(id) {
            $0.status = .loading
            $0.attempt += 1
        }
        guard let slot = slot(id) else { return false }

        let result: Result<AVAudioUnit, Error>
        if let patch = slot.patch, patch.voice != nil {
            do { result = .success(try await PatchLoader.sampler(patch)) }
            catch { result = .failure(error) }
        } else {
            result = await instantiate(slot.componentDescription)
        }

        // The channel may have been removed, or this load superseded, while waiting.
        guard let engine, let current = self.slot(id),
              current.attempt == slot.attempt, current.status == .loading else {
            print("ChannelStrip \(index): Ignored late result for '\(slot.name)'")
            return false
        }

        switch result {
        case .success(let audioUnit):
            let state = current.patch?.voice == nil ? deserializeAUState(current.savedState) : nil
            if let patch = current.patch, patch.voice == nil, state == nil {
                do { try PatchLoader.apply(patch, to: audioUnit.auAudioUnit) }
                catch {
                    updateSlot(id) { $0.status = .failed(PluginLoadMessage(error, afterRetry: current.attempt > 1)) }
                    return false
                }
            }
            engine.attach(audioUnit)
            applyMusicalContext(to: audioUnit.auAudioUnit)
            if let state {
                audioUnit.auAudioUnit.fullState = state
            }
            if current.isBypassed {
                audioUnit.auAudioUnit.shouldBypassEffect = true
            }
            updateSlot(id) {
                $0.audioUnit = audioUnit
                $0.keepsSavedState = current.savedState != nil && state == nil
                $0.status = .loaded
            }
            print("ChannelStrip \(index): Loaded '\(slot.name)'")
            return true
        case .failure(let error):
            updateSlot(id) { $0.status = .failed(PluginLoadMessage(error, afterRetry: current.attempt > 1)) }
            print("ChannelStrip \(index): Failed to load '\(slot.name)': \(error)")
            return false
        }
    }

    /// Create an Audio Unit, giving up after the timeout. Exactly one result is reported.
    private func instantiate(_ description: AudioComponentDescription) async -> Result<AVAudioUnit, Error> {
        await withCheckedContinuation { continuation in
            var isFinished = false  // Main queue only
            func finish(_ result: Result<AVAudioUnit, Error>) {
                guard !isFinished else { return }
                isFinished = true
                continuation.resume(returning: result)
            }

            pluginLoader(description) { audioUnit, error in
                DispatchQueue.main.async {
                    if let audioUnit {
                        finish(.success(audioUnit))
                    } else {
                        finish(.failure(error ?? PluginLoadError.missingUnit))
                    }
                }
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + pluginLoadTimeout) {
                finish(.failure(PluginLoadError.timedOut))
            }
        }
    }

    private func slot(_ id: UUID) -> PluginSlot? {
        if instrumentSlot?.id == id { return instrumentSlot }
        return effectSlots.first { $0.id == id }
    }

    private func updateSlot(_ id: UUID, _ change: (inout PluginSlot) -> Void) {
        if instrumentSlot?.id == id {
            change(&instrumentSlot!)
        } else if let index = effectSlots.firstIndex(where: { $0.id == id }) {
            change(&effectSlots[index])
        }
    }

    /// A disconnected extension is already gone. Do not read its state or
    /// clear its callbacks. Keep the slot, bypass and preset available to Retry.
    func removeInvalidatedUnit(_ unit: AVAudioUnit) {
        guard let slot = ([instrumentSlot].compactMap { $0 } + effectSlots)
            .first(where: { $0.audioUnit === unit }) else { return }
        updateSlot(slot.id) {
            $0.audioUnit = nil
            $0.status = .failed(.disconnected)
            $0.keepsSavedState = false
        }
        effectParameterCache.removeAll()
        if instrumentSlot?.id == slot.id { ccParamCache.removeAll() }
        engine?.detach(unit)
        if !hasCompleteAudioChain() { rebuildAudioChain() }
        onChainRebuilt?()
    }

    /// Detach a slot's plugin from the graph.
    private func unload(_ slot: PluginSlot) {
        guard let audioUnit = slot.audioUnit else { return }
        // Clear blocks before detaching to avoid dangling references
        audioUnit.auAudioUnit.musicalContextBlock = nil
        if !audioUnit.auAudioUnit.midiOutputNames.isEmpty { audioUnit.auAudioUnit.midiOutputEventBlock = nil }
        audioUnit.auAudioUnit.transportStateBlock = nil
        engine?.detach(audioUnit)
    }

    // MARK: - Instrument Loading

    /// Load an AUv3 instrument into this channel. The current instrument keeps playing
    /// until the new one is ready, and stays if the new one fails.
    func loadInstrument(
        _ description: AudioComponentDescription,
        id: UUID,
        name: String = "Instrument",
        completion: @escaping (Bool, Error?) -> Void
    ) {
        var slot = PluginSlot(id: id, name: name, componentDescription: description)
        pendingInstrument = (slot.id, slot.name)

        Task {
            let result = await instantiate(description)

            guard let engine, pendingInstrument?.id == slot.id else {
                completion(false, PluginLoadError.channelUnavailable)
                return
            }
            pendingInstrument = nil

            switch result {
            case .success(let audioUnit):
                unloadInstrument()
                kind = .instrument
                engine.attach(audioUnit)
                applyMusicalContext(to: audioUnit.auAudioUnit)
                slot.audioUnit = audioUnit
                slot.status = .loaded
                instrumentSlot = slot

                rebuildAudioChain()
                onChainRebuilt?()
                rebuildCCParamCache()

                print("ChannelStrip \(index): Loaded instrument")
                completion(true, nil)
            case .failure(let error):
                print("ChannelStrip \(index): Failed to load instrument: \(error)")
                completion(false, error)
            }
        }
    }

    /// Unload the current instrument
    func unloadInstrument() {
        guard let slot = instrumentSlot else { return }
        unload(slot)
        instrumentSlot = nil
        instrumentInfo = nil

        rebuildAudioChain()
        onChainRebuilt?()
    }

    /// Use the device/interface input as this channel's audio source.
    /// AudioEngine must rebuild the input fan-out afterwards.
    func useAudioInput() {
        guard let engine else { return }
        kind = .audioInput

        if let slot = instrumentSlot {
            unload(slot)
            instrumentSlot = nil
            instrumentInfo = nil
        }

        if inputMixer == nil {
            let node = AVAudioMixerNode()
            engine.attach(node)
            inputMixer = node
            updateInputGain()
        }

        midiSourceName = "__none__"
        scaleFilterEnabled = false
        isChordPadTarget = false
        isSingleNoteTarget = false
        rebuildAudioChain()
    }

    /// Only change the choice at soundcheck. The next graph start installs it.
    func selectInputJack(_ jack: AudioInputJack?) {
        inputJack = jack
        jackUnavailable = false
    }

    /// Silence this strip immediately if the original interface disappears.
    /// A replacement port can have the same format and a different microphone.
    func checkInputPort(_ port: AudioRoutePort?) {
        guard kind == .audioInput, let inputJack, !inputJack.isAvailable(on: port) else { return }
        jackUnavailable = true
    }

    /// Called with rendering stopped. The standard converter copies a single
    /// hardware jack to both sides before any insert, including Bloom.
    func prepareInput(port: AudioRoutePort?, format: AVAudioFormat) -> AVAudioNode? {
        guard let engine, let inputMixer else { return nil }
        detachInputConverter()
        guard let inputJack else {
            jackUnavailable = false
            return inputMixer
        }
        // Fail closed until we have verified the map. No fallback to the
        // entire interface if the selected source or converter is missing.
        jackUnavailable = true
        guard inputJack.isAvailable(on: port), inputJack.number <= Int(format.channelCount),
              let stereo = AVAudioFormat(standardFormatWithSampleRate: format.sampleRate, channels: 2)
        else { return nil }
        let description = AudioComponentDescription(componentType: kAudioUnitType_FormatConverter,
            componentSubType: kAudioUnitSubType_AUConverter, componentManufacturer: kAudioUnitManufacturer_Apple,
            componentFlags: 0, componentFlagsMask: 0)
        let converter = AVAudioUnitTimeEffect(audioComponentDescription: description)
        engine.attach(converter)
        engine.connect(converter, to: inputMixer, format: stereo)
        inputConverter = converter
        return converter
    }

    /// Both bus formats must be set before the AU can validate a channel map.
    func finishInputConnection() {
        guard let inputConverter, let inputJack else { return }
        let index = NSNumber(value: inputJack.number - 1)
        let map = [index, index]
        inputConverter.auAudioUnit.channelMap = map
        jackUnavailable = inputConverter.auAudioUnit.channelMap != map
    }

    private func detachInputConverter() {
        if let inputConverter { engine?.detach(inputConverter) }
        inputConverter = nil
    }

    /// Use an AUv3 instrument as this channel's audio source.
    func useInstrumentSource() {
        kind = .instrument
        detachInputConverter()
        jackUnavailable = false
        if let inputMixer {
            engine?.detach(inputMixer)
            self.inputMixer = nil
        }
        rebuildAudioChain()
    }

    // MARK: - Effects Chain

    /// Add an effect to the insert chain
    func addEffect(
        _ description: AudioComponentDescription,
        id: UUID,
        name: String = "Effect",
        completion: @escaping (Bool, Error?) -> Void
    ) {
        guard engine != nil else {
            completion(false, PluginLoadError.channelUnavailable)
            return
        }

        guard effectSlots.count < maxEffects else {
            completion(false, PluginLoadError.maximumEffects)
            return
        }

        let slot = PluginSlot(id: id, name: name, componentDescription: description)
        effectSlots.append(slot)

        Task {
            guard await load(slotID: slot.id) else {
                // Nothing is saved for this effect yet, so an empty slot would shift later ones.
                let reason = self.slot(slot.id).map(\.status)
                effectSlots.removeAll { $0.id == slot.id }
                if case .failed(let message) = reason {
                    completion(false, NSError(domain: "ChannelStrip", code: 2, userInfo: [NSLocalizedDescriptionKey: message.alertText]))
                } else {
                    completion(false, PluginLoadError.channelUnavailable)
                }
                return
            }

            // Small delay to let the audio unit initialize before rebuilding chain
            try? await Task.sleep(for: .milliseconds(50))
            guard self.slot(slot.id) != nil else {
                completion(false, PluginLoadError.channelUnavailable)
                return
            }

            rebuildAudioChain()
            onChainRebuilt?()
            print("ChannelStrip \(index): Added effect (\(effectSlots.count) total)")
            completion(true, nil)
        }
    }

    /// Where an effect is in the chain. The saved configuration can be missing an effect that
    /// is still loading, so an index into one list must not be used on the other.
    func effectIndex(id: UUID) -> Int? {
        effectSlots.firstIndex { $0.id == id }
    }

    /// Put saved effects in chain order. Effects can finish loading in another order than
    /// they were added. Anything without a slot goes last.
    func sortEffects(in config: inout ChannelConfiguration) {
        let ordered = effectSlots.compactMap { slot in config.effects.first { $0.id == slot.id } }
        config.effects = ordered + config.effects.filter { effectIndex(id: $0.id) == nil }
    }

    /// Remove an effect at index
    func removeEffect(at index: Int) {
        guard effectSlots.indices.contains(index) else {
            print("⚠️ ChannelStrip \(self.index): removeEffect - invalid index \(index) (effects: \(effectSlots.count))")
            return
        }

        print("🗑️ ChannelStrip \(self.index): Removing effect at index \(index)")

        let slot = effectSlots.remove(at: index)
        effectParameterCache.removeAll()
        // effectInfos might be out of sync (e.g., during session restore), so check bounds
        if index < effectInfos.count {
            effectInfos.remove(at: index)
        }
        unload(slot)

        rebuildAudioChain()

        // CRITICAL: Reconnect mixer to master - rebuildAudioChain can disconnect it
        onChainRebuilt?()
    }

    /// Toggle bypass on an effect. A plugin that has not loaded picks this up when it does.
    func setEffectBypassed(_ bypassed: Bool, at index: Int) {
        guard effectSlots.indices.contains(index) else {
            print("⚠️ ChannelStrip \(self.index): setEffectBypassed - invalid index \(index) (effects: \(effectSlots.count))")
            return
        }

        effectSlots[index].isBypassed = bypassed
        guard let auUnit = effectSlots[index].audioUnit?.auAudioUnit else { return }
        auUnit.shouldBypassEffect = bypassed
        if !auUnit.midiOutputNames.isEmpty { onChainRebuilt?() }

        // If bypass didn't work, some AUv3s don't support it - log a warning
        if auUnit.shouldBypassEffect != bypassed {
            print("⚠️ ChannelStrip \(self.index): Effect[\(index)] bypass not supported by this plugin")
        }
    }

    /// Apply bypass states from preset
    func applyEffectBypasses(_ bypasses: [Bool]) {
        for (index, bypassed) in bypasses.enumerated() where effectSlots.indices.contains(index) {
            setEffectBypassed(bypassed, at: index)
        }
    }

    // MARK: - Audio Chain Management

    /// Verify the full strip chain reaches the channel mixer.
    func hasCompleteAudioChain() -> Bool {
        guard let engine = engine else { return false }

        let mixerConnectedToMaster = !engine.outputConnectionPoints(for: mixer, outputBus: 0).isEmpty
        guard mixerConnectedToMaster else { return false }

        // Without a source there is nothing to connect
        guard let sourceNode = sourceNode else { return true }
        var previousNode: AVAudioNode? = sourceNode

        for effect in effects {
            guard let prev = previousNode else { return false }

            let connections = engine.outputConnectionPoints(for: prev, outputBus: 0)
            let isConnectedToEffect = connections.contains { $0.node === effect }
            guard isConnectedToEffect else { return false }

            previousNode = effect
        }

        guard let finalNode = previousNode else { return false }

        let finalConnections = engine.outputConnectionPoints(for: finalNode, outputBus: 0)
        return finalConnections.contains { $0.node === mixer }
    }

    /// Rebuild the audio signal chain after changes (also called by AudioEngine after stop/start)
    func rebuildAudioChain() {
        guard let engine = engine else {
            print("⚠️ ChannelStrip \(index): rebuildAudioChain - no engine!")
            return
        }

        print("🔧 ChannelStrip \(index): Rebuilding audio chain (kind: \(kind.rawValue), instrument: \(instrument != nil), effects: \(effects.count))")

        // Disconnect existing connections from nodes we'll reconnect
        if let inputMixer {
            engine.disconnectNodeOutput(inputMixer)
        }
        engine.disconnectNodeInput(mixer)
        if let instrument = instrument {
            engine.disconnectNodeOutput(instrument)
        }
        for effect in effects {
            engine.disconnectNodeInput(effect)
            engine.disconnectNodeOutput(effect)
        }

        // Build the chain: Source -> Effects -> Mixer
        // Negotiate automatically except where a node has a specific bus requirement.
        var previousNode: AVAudioNode? = sourceNode

        for (i, effect) in effects.enumerated() {
            if let prev = previousNode {
                engine.connect(prev, to: effect, format: connectionFormat(from: prev))
                print("   Connected \(type(of: prev)) → effect[\(i)]")
                previousNode = effect
            } else {
                // No source yet - effect can't receive input
                // This is okay during async loading; chain will rebuild when the source loads
                print("   ⚠️ Effect[\(i)] has no input source yet")
                previousNode = nil
            }
        }

        // Connect final node to mixer
        if let finalNode = previousNode {
            engine.connect(finalNode, to: mixer, format: connectionFormat(from: finalNode))
            print("   Connected \(type(of: finalNode)) → mixer")
        } else if !effects.isEmpty {
            print("   ⚠️ No source - effects waiting for input")
        } else {
            print("   ⚠️ No nodes to connect to mixer")
        }

        // Debug: Verify the entire chain is connected
        debugVerifyChain(engine: engine)

        print("🔧 ChannelStrip \(index): Chain rebuild complete")
    }

    private var sourceNode: AVAudioNode? {
        kind == .audioInput ? inputMixer : instrument
    }

    /// The input mixer hands stereo to the effects whatever the hardware provides, because
    /// many effects refuse mono or multichannel input.
    private func connectionFormat(from node: AVAudioNode) -> AVAudioFormat? {
        // Bloom is an in-place effect. With a nil format, AVAudioEngine can
        // leave its output at 48 kHz even after connecting a 44.1 kHz input.
        // Match the actual upstream bus on every rebuild, including route changes.
        if let unit = node as? AVAudioUnit {
            let desc = unit.audioComponentDescription
            let codes = DeviceInventory.Plugin.Codes(type: desc.componentType, subtype: desc.componentSubType,
                                                       manufacturer: desc.componentManufacturer)
            if codes.id == GuitarSetup.bloomID { return unit.inputFormat(forBus: 0) }
        }
        guard node === inputMixer, let engine else { return nil }
        let sampleRate = engine.hardwareOutputFormat.sampleRate
        return AVAudioFormat(standardFormatWithSampleRate: sampleRate > 0 ? sampleRate : 48000, channels: 2)
    }

    /// Debug helper to verify the audio chain is fully connected
    private func debugVerifyChain(engine: AVAudioEngine) {
        print("   📊 Chain verification for channel \(index):")
        
        // Check instrument output
        if let instrument = instrument {
            let instrOutput = engine.outputConnectionPoints(for: instrument, outputBus: 0)
            if instrOutput.isEmpty {
                print("   ❌ Instrument has NO output connection!")
            } else {
                let targetName = instrOutput.first.map { String(describing: type(of: $0.node ?? mixer)) } ?? "?"
                print("   ✓ Instrument → \(targetName)")
            }
        }
        
        // Check each effect output
        for (i, effect) in effects.enumerated() {
            let effectOutput = engine.outputConnectionPoints(for: effect, outputBus: 0)
            if effectOutput.isEmpty {
                print("   ❌ Effect[\(i)] has NO output connection!")
            } else {
                let targetName = effectOutput.first.map { String(describing: type(of: $0.node ?? mixer)) } ?? "?"
                print("   ✓ Effect[\(i)] → \(targetName)")
            }
        }
        
        // Check mixer input count
        let mixerInputCount = mixer.numberOfInputs
        print("   📥 Mixer has \(mixerInputCount) input bus(es)")
        
        // Check mixer output
        let mixerOutput = engine.outputConnectionPoints(for: mixer, outputBus: 0)
        if mixerOutput.isEmpty {
            print("   ❌ Mixer has NO output to master!")
        } else {
            print("   ✓ Mixer → masterMixer")
        }
    }

    // MARK: - Host Musical Context (Tempo Sync)

    /// Give a newly loaded AU the shared host clock (called once at load time).
    /// Tempo changes reach it through the clock, so the blocks are never replaced while rendering.
    private func applyMusicalContext(to au: AUAudioUnit) {
        au.musicalContextBlock = clock.makeMusicalContextBlock()
        au.transportStateBlock = clock.makeTransportStateBlock()
    }

    // MARK: - MIDI Handling
    
    /// Send MIDI note to the instrument (stack-allocated to avoid per-event heap allocation)
    func sendMIDI(noteOn note: UInt8, velocity: UInt8, channel: UInt8 = 0) {
        guard let instrument = instrument else { return }
        if let midiBlock = instrument.auAudioUnit.scheduleMIDIEventBlock {
            let statusByte = 0x90 | (channel & 0x0F)
            var bytes: (UInt8, UInt8, UInt8) = (UInt8(statusByte), note, velocity)
            withUnsafeBytes(of: &bytes) { raw in
                midiBlock(AUEventSampleTimeImmediate, 0, 3, raw.baseAddress!.assumingMemoryBound(to: UInt8.self))
            }
        }
    }
    
    func sendMIDI(noteOff note: UInt8, channel: UInt8 = 0) {
        guard let instrument = instrument else { return }
        if let midiBlock = instrument.auAudioUnit.scheduleMIDIEventBlock {
            var bytes: (UInt8, UInt8, UInt8) = (0x80 | (channel & 0x0F), note, 0)
            withUnsafeBytes(of: &bytes) { raw in
                midiBlock(AUEventSampleTimeImmediate, 0, 3, raw.baseAddress!.assumingMemoryBound(to: UInt8.self))
            }
        }
    }
    
    func sendMIDI(controlChange cc: UInt8, value: UInt8, channel: UInt8 = 0) {
        guard let instrument = instrument else { return }

        setMappedParameter(cc, value: value)

        // Also send as raw MIDI CC (some synths do handle certain CCs natively)
        if let midiBlock = instrument.auAudioUnit.scheduleMIDIEventBlock {
            var bytes: (UInt8, UInt8, UInt8) = (0xB0 | (channel & 0x0F), cc, value)
            withUnsafeBytes(of: &bytes) { raw in
                midiBlock(AUEventSampleTimeImmediate, 0, 3, raw.baseAddress!.assumingMemoryBound(to: UInt8.self))
            }
        }
    }
    
    /// Set the plugin parameter this CC is mapped to, if any
    private func setMappedParameter(_ cc: UInt8, value: UInt8) {
        guard let cached = ccParamCache[cc] else { return }
        let normalized = Float(value) / 127.0
        cached.param.setValue(cached.minValue + normalized * cached.range, originator: nil)
    }

    func sendMIDI(pitchBend lsb: UInt8, msb: UInt8, channel: UInt8 = 0) {
        guard let instrument = instrument else { return }
        if let midiBlock = instrument.auAudioUnit.scheduleMIDIEventBlock {
            let statusByte = 0xE0 | (channel & 0x0F)
            var bytes: (UInt8, UInt8, UInt8) = (UInt8(statusByte), lsb, msb)
            withUnsafeBytes(of: &bytes) { raw in
                midiBlock(AUEventSampleTimeImmediate, 0, 3, raw.baseAddress!.assumingMemoryBound(to: UInt8.self))
            }
        }
    }
    
    // MARK: - Pedals

    /// Last value of each pedal from each control. An empty entry means the instrument was
    /// told the pedal is up. This lives on the strip so that it goes away with the strip or
    /// its instrument: a stale value would hold sustain down for good.
    @ObservationIgnored private var pedals: [UInt8: [PedalControl: UInt8]] = [:]

    func isPedalHeld(_ cc: UInt8, by control: PedalControl) -> Bool {
        pedals[cc]?[control] != nil
    }

    var heldPedals: [(cc: UInt8, control: PedalControl)] {
        pedals.flatMap { cc, holders in holders.keys.map { (cc, $0) } }
    }

    /// Record a pedal movement. Returns what the instrument should now be sent, which is the
    /// furthest any control holds the pedal down, or nil when that has not changed.
    func movePedal(_ cc: UInt8, to value: UInt8, from control: PedalControl) -> UInt8? {
        let previous = pedals[cc].map { $0.values.max() ?? 0 }
        pedals[cc, default: [:]][control] = value > 0 ? value : nil
        let current = pedals[cc]?.values.max() ?? 0
        guard current == previous else { return current }

        // The parameter can have been changed in the plugin since, so it always follows
        setMappedParameter(cc, value: current)
        return nil
    }

    func forgetPedals() {
        pedals.removeAll()
    }

    // MARK: - CC Parameter Mapping

    /// Rebuild the CC-to-parameter cache from saved mappings.
    /// Called after instrument load or when mappings change.
    func rebuildCCParamCache() {
        ccParamCache.removeAll()
        guard let paramTree = instrument?.auAudioUnit.parameterTree else { return }

        for mapping in ccParameterMappings {
            if let param = paramTree.parameter(withAddress: mapping.parameterAddress) {
                ccParamCache[UInt8(mapping.cc)] = (
                    param: param,
                    minValue: param.minValue,
                    range: param.maxValue - param.minValue
                )
            }
        }
        print("ChannelStrip \(index): CC param cache rebuilt (\(ccParamCache.count) mappings)")
    }

    /// Get all available parameters from the loaded instrument (for mapping UI)
    func getInstrumentParameters() -> [AUParameterInfo] {
        guard let paramTree = instrument?.auAudioUnit.parameterTree else { return [] }
        return collectParameters(from: paramTree)
    }

    /// Get writable parameters exposed by an effect insert.
    func getEffectParameters(at index: Int) -> [AUParameterInfo] {
        guard let parameterTree = effectSlots[safe: index]?.audioUnit?.auAudioUnit.parameterTree else { return [] }
        return collectParameters(from: parameterTree).filter(\.isWritable)
    }

    /// Set an effect parameter from a normalized MIDI value. The persistent key path is
    /// preferred; the address only supports older mappings and plugins with stable addresses.
    @discardableResult
    func setEffectParameter(
        at index: Int,
        keyPath: String?,
        fallbackAddress: AUParameterAddress?,
        normalizedValue: Float,
        outputMinimum: Float,
        outputMaximum: Float
    ) -> Bool {
        guard let slot = effectSlots[safe: index],
              let parameterTree = slot.audioUnit?.auAudioUnit.parameterTree else { return false }

        let cacheKey = "\(slot.id):\(keyPath ?? fallbackAddress.map(String.init) ?? "unknown")"
        guard let parameter = effectParameterCache[cacheKey]
                ?? resolveParameter(in: parameterTree, keyPath: keyPath, fallbackAddress: fallbackAddress),
              parameter.flags.contains(.flag_IsWritable) else { return false }
        effectParameterCache[cacheKey] = parameter

        let clampedInput = min(max(normalizedValue, 0), 1)
        let normalizedOutput = outputMinimum + clampedInput * (outputMaximum - outputMinimum)
        let clampedOutput = min(max(normalizedOutput, 0), 1)
        let value = parameter.minValue + clampedOutput * (parameter.maxValue - parameter.minValue)
        parameter.setValue(value, originator: nil)
        return true
    }

    private func resolveParameter(
        in tree: AUParameterTree,
        keyPath: String?,
        fallbackAddress: AUParameterAddress?
    ) -> AUParameter? {
        if let keyPath,
           let parameter = collectParameterNodes(from: tree).first(where: { $0.keyPath == keyPath }) {
            return parameter
        }
        if let fallbackAddress {
            return tree.parameter(withAddress: fallbackAddress)
        }
        return nil
    }

    private func collectParameterNodes(from group: AUParameterGroup) -> [AUParameter] {
        group.children.flatMap { node -> [AUParameter] in
            if let parameter = node as? AUParameter { return [parameter] }
            if let subgroup = node as? AUParameterGroup { return collectParameterNodes(from: subgroup) }
            return []
        }
    }

    private func collectParameters(from group: AUParameterGroup) -> [AUParameterInfo] {
        var result: [AUParameterInfo] = []
        for node in group.children {
            if let param = node as? AUParameter {
                result.append(AUParameterInfo(
                    address: param.address,
                    keyPath: param.keyPath,
                    identifier: param.identifier,
                    displayName: param.displayName,
                    groupName: group.displayName,
                    minValue: param.minValue,
                    maxValue: param.maxValue,
                    unit: param.unitName ?? "",
                    isWritable: param.flags.contains(.flag_IsWritable)
                ))
            } else if let subGroup = node as? AUParameterGroup {
                result.append(contentsOf: collectParameters(from: subGroup))
            }
        }
        return result
    }

    private func collectParameters(from tree: AUParameterTree) -> [AUParameterInfo] {
        var result: [AUParameterInfo] = []
        for node in tree.children {
            if let param = node as? AUParameter {
                result.append(AUParameterInfo(
                    address: param.address,
                    keyPath: param.keyPath,
                    identifier: param.identifier,
                    displayName: param.displayName,
                    groupName: nil,
                    minValue: param.minValue,
                    maxValue: param.maxValue,
                    unit: param.unitName ?? "",
                    isWritable: param.flags.contains(.flag_IsWritable)
                ))
            } else if let group = node as? AUParameterGroup {
                result.append(contentsOf: collectParameters(from: group))
            }
        }
        return result
    }

    /// Add a CC-to-parameter mapping
    func addCCMapping(cc: Int, parameterAddress: AUParameterAddress, parameterName: String) {
        // Remove existing mapping for this CC
        ccParameterMappings.removeAll { $0.cc == cc }
        ccParameterMappings.append(CCParameterMapping(
            cc: cc,
            parameterAddress: parameterAddress,
            parameterName: parameterName
        ))
        rebuildCCParamCache()
    }

    /// Remove a CC mapping
    func removeCCMapping(cc: Int) {
        ccParameterMappings.removeAll { $0.cc == cc }
        ccParamCache.removeValue(forKey: UInt8(cc))
    }

    /// Start observing parameter changes for "learn" mode.
    /// Returns a token that must be passed to stopParameterLearn().
    func startParameterLearn() -> AUParameterObserverToken? {
        guard let paramTree = instrument?.auAudioUnit.parameterTree else { return nil }

        let token = paramTree.token(byAddingParameterObserver: { [weak self] address, value in
            DispatchQueue.main.async {
                guard let self else { return }
                // Find the parameter info
                if let param = paramTree.parameter(withAddress: address) {
                    self.onParameterLearned?(param.address, param.displayName)
                }
            }
        })
        return token
    }

    func stopParameterLearn(token: AUParameterObserverToken?) {
        guard let token, let paramTree = instrument?.auAudioUnit.parameterTree else { return }
        paramTree.removeParameterObserver(token)
    }

    /// Callback for parameter learn mode
    var onParameterLearned: ((AUParameterAddress, String) -> Void)?

    // MARK: - Plugin UI

    /// Get the view controller for the instrument's UI
    func getInstrumentViewController(completion: @escaping (UIViewController?) -> Void) {
        guard let instrument = instrument else {
            completion(nil)
            return
        }
        
        instrument.auAudioUnit.requestViewController { [weak self, weak instrument] viewController in
            DispatchQueue.main.async {
                guard let instrument, self?.instrument === instrument else { return }
                completion(viewController)
            }
        }
    }
    
    /// Get the view controller for an effect's UI
    func getEffectViewController(at index: Int, completion: @escaping (UIViewController?) -> Void) {
        guard let effect = effectSlots[safe: index]?.audioUnit else {
            completion(nil)
            return
        }
        
        effect.auAudioUnit.requestViewController { [weak self, weak effect] viewController in
            DispatchQueue.main.async {
                guard let effect, self?.effects.contains(where: { $0 === effect }) == true else { return }
                completion(viewController)
            }
        }
    }
    
    // MARK: - State Save/Restore
    
    /// Get the full state of this channel for saving
    func getState() -> ChannelStripState {
        var effectStates: [PluginState] = []
        
        for (index, slot) in effectSlots.enumerated() {
            guard let effect = slot.audioUnit else { continue }
            let info = index < effectInfos.count ? effectInfos[index] : nil
            let state = PluginState(
                audioComponentDescription: effect.audioComponentDescription,
                manufacturerName: info?.manufacturerName ?? "Unknown",
                pluginName: info?.name ?? "Unknown",
                presetData: serializeAUState(effect.auAudioUnit.fullState),
                isBypassed: effect.auAudioUnit.shouldBypassEffect
            )
            effectStates.append(state)
        }
        
        var instrumentState: PluginState?
        if let instrument = instrument {
            instrumentState = PluginState(
                audioComponentDescription: instrument.audioComponentDescription,
                manufacturerName: instrumentInfo?.manufacturerName ?? "Unknown",
                pluginName: instrumentInfo?.name ?? "Unknown",
                presetData: serializeAUState(instrument.auAudioUnit.fullState),
                isBypassed: false
            )
        }
        
        return ChannelStripState(
            id: id,
            name: name,
            instrument: instrumentState,
            effects: effectStates,
            volume: volume,
            pan: pan,
            isMuted: isMuted,
            midiChannel: midiChannel,
            scaleFilterEnabled: scaleFilterEnabled,
            isChordPadTarget: isChordPadTarget,
            isSingleNoteTarget: isSingleNoteTarget,
            octaveTranspose: octaveTranspose,
            ccParameterMappings: ccParameterMappings
        )
    }
    
    /// Serialize AU fullState dictionary to Data for persistence
    private func serializeAUState(_ state: [String: Any]?) -> Data? {
        guard let state = state else { return nil }
        do {
            return try PropertyListSerialization.data(fromPropertyList: state, format: .binary, options: 0)
        } catch {
            print("ChannelStrip \(index): Failed to serialize AU state: \(error)")
            return nil
        }
    }
    
    /// Deserialize Data back to AU fullState dictionary
    private func deserializeAUState(_ data: Data?) -> [String: Any]? {
        guard let data = data else { return nil }
        do {
            let plist = try PropertyListSerialization.propertyList(from: data, format: nil)
            return plist as? [String: Any]
        } catch {
            print("ChannelStrip \(index): Failed to deserialize AU state: \(error)")
            return nil
        }
    }
    
    var loadedSlotIDs: [UUID] {
        ([instrumentSlot].compactMap { $0 } + effectSlots).filter { $0.audioUnit != nil }.map(\.id)
    }

    /// Copy live plugin state into the matching entries of a saved channel. Plugins that are
    /// not loaded keep whatever was saved for them.
    func captureState(into config: inout ChannelConfiguration) {
        for id in loadedSlotIDs {
            captureState(ofSlot: id, into: &config)
        }
    }

    /// Copy the live state of one plugin. This can be slow, because the plugin decides how
    /// much work it is.
    func captureState(ofSlot id: UUID, into config: inout ChannelConfiguration) {
        guard let slot = slot(id), let audioUnit = slot.audioUnit else { return }
        guard slot.patch?.voice == nil else { return }
        let data = slot.keepsSavedState ? nil : serializeAUState(audioUnit.auAudioUnit.fullState)
        if let data, data != slot.savedState { updateSlot(id) { $0.savedState = data } }

        if config.instrument?.id == id {
            if let data { config.instrument?.presetData = data }
        } else if let index = config.effects.firstIndex(where: { $0.id == id }) {
            if let data { config.effects[index].presetData = data }
            config.effects[index].isBypassed = slot.isBypassed
        }
    }

    /// The current sound of a plugin, or nil if the plugin does not provide one that can be saved.
    func liveState(ofSlot id: UUID) -> Data? {
        serializeAUState(slot(id)?.audioUnit?.auAudioUnit.fullState)
    }

    /// The unreadable preset is safe elsewhere, so the current sound may be saved again.
    func replaceSavedState(ofSlot id: UUID, with sound: Data) {
        updateSlot(id) {
            $0.keepsSavedState = false
            $0.savedState = sound
        }
    }

    // MARK: - Cleanup
    
    /// Take this channel out of the graph for good. Loads still in flight are dropped.
    func cleanup() {
        guard let engine = engine else { return }
        detachInputConverter()

        if meterTap {
            mixer.removeTap(onBus: 0)
            meterTap = false
        }

        for slot in [instrumentSlot].compactMap({ $0 }) + effectSlots {
            unload(slot)
        }
        if let inputMixer {
            engine.detach(inputMixer)
        }
        engine.detach(mixer)

        discard()
    }

    /// Forget the graph without touching it, for when the system has already torn it down.
    func discard() {
        levelRamp?.cancel()
        engine = nil
        onMixerStateChanged = nil
        onChainRebuilt = nil
        pendingInstrument = nil
        instrumentSlot = nil
        instrumentInfo = nil
        inputMixer = nil
        inputConverter = nil
        effectSlots.removeAll()
        effectInfos.removeAll()
        effectParameterCache.removeAll()
        ccParamCache.removeAll()
    }
}

// MARK: - AUv3 Info

/// Information about a loaded AUv3 plugin
struct AUv3Info: Codable, Equatable {
    let name: String
    let manufacturerName: String
    let componentType: UInt32
    let componentSubType: UInt32
    let componentManufacturer: UInt32
    
    var isInstrument: Bool {
        componentType == kAudioUnitType_MusicDevice
    }
    
    var isEffect: Bool {
        componentType == kAudioUnitType_Effect || componentType == kAudioUnitType_MusicEffect
    }
}

// MARK: - Plugin State

/// Saved state of an AUv3 plugin
struct PluginState: Codable, Equatable {
    var audioComponentDescription: AudioComponentDescription
    var manufacturerName: String
    var pluginName: String
    var presetData: Data?
    var isBypassed: Bool
}

// MARK: - AudioComponentDescription Codable Extension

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
            componentFlags: try container.decode(UInt32.self, forKey: .componentFlags),
            componentFlagsMask: try container.decode(UInt32.self, forKey: .componentFlagsMask)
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

// MARK: - AudioComponentDescription Equatable Extension

extension AudioComponentDescription: @retroactive Equatable {
    public static func == (lhs: AudioComponentDescription, rhs: AudioComponentDescription) -> Bool {
        lhs.componentType == rhs.componentType &&
        lhs.componentSubType == rhs.componentSubType &&
        lhs.componentManufacturer == rhs.componentManufacturer &&
        lhs.componentFlags == rhs.componentFlags &&
        lhs.componentFlagsMask == rhs.componentFlagsMask
    }
}

extension AVAudioEngine {
    /// The format the output device is using now. `inputFormat` on the output node would
    /// return whatever we last connected with.
    var hardwareOutputFormat: AVAudioFormat {
        isInManualRenderingMode ? manualRenderingFormat : outputNode.outputFormat(forBus: 0)
    }
}

// MARK: - CC Parameter Mapping

/// Maps a MIDI CC number to an AUv3 parameter address
struct CCParameterMapping: Codable, Equatable, Identifiable {
    var id = UUID()
    var cc: Int                             // MIDI CC number (0-127)
    var parameterAddress: AUParameterAddress // AUParameter address in the instrument
    var parameterName: String               // Display name for UI
}

/// Info about an available AUParameter (for mapping picker UI)
struct AUParameterInfo: Identifiable {
    let address: AUParameterAddress
    let keyPath: String
    let identifier: String
    let displayName: String
    let groupName: String?
    let minValue: Float
    let maxValue: Float
    let unit: String
    let isWritable: Bool

    var id: String { keyPath }

    var fullDisplayName: String {
        if let group = groupName, !group.isEmpty {
            return "\(group) > \(displayName)"
        }
        return displayName
    }
}

// MARK: - Channel Strip State

/// Complete saved state of a channel strip
struct ChannelStripState: Codable, Equatable {
    var id: UUID
    var name: String
    var instrument: PluginState?
    var effects: [PluginState]
    var volume: Float
    var pan: Float
    var isMuted: Bool
    var midiChannel: Int
    var scaleFilterEnabled: Bool
    var isChordPadTarget: Bool
    var isSingleNoteTarget: Bool
    var octaveTranspose: Int
    var ccParameterMappings: [CCParameterMapping] = []
}
