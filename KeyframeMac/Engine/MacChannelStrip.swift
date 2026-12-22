import AVFoundation
import AudioToolbox
import AppKit
import CoreAudioKit
import os

struct MacAUParameterInfo: Identifiable, Equatable {
    let address: AUParameterAddress
    let keyPath: String
    let displayName: String
    let minValue: Float
    let maxValue: Float
    let unit: String
    let isWritable: Bool

    var id: String { keyPath }
}

/// Creates audio units. Replaceable so tests can control when and whether loads finish.
typealias MacAudioUnitLoader = (AudioComponentDescription, @escaping (AVAudioUnit?, Error?) -> Void) -> Void

enum MacPluginLoadError: LocalizedError {
    case engineUnavailable
    case missingAudioUnit
    case tooManyEffects
    /// The channel, plugin or show was replaced while the plugin was loading
    case superseded

    var errorDescription: String? {
        switch self {
        case .engineUnavailable: return "Engine not available"
        case .missingAudioUnit: return "The plugin could not be created"
        case .tooManyEffects: return "Maximum effects reached"
        case .superseded: return "The plugin is no longer needed"
        }
    }
}

/// One position in the effects chain. It exists whether or not its plugin could be loaded,
/// so slot order always matches the configured order.
struct MacEffectSlot: Identifiable {
    /// The id of the plugin's configuration
    let id: UUID
    let info: MacAUInfo
    fileprivate(set) var unit: AVAudioUnit?
    /// The saved state could not be read, so it must not be replaced by the live state
    fileprivate(set) var keepsSavedState = false
    /// The channel's own setting, kept here so it survives a plugin that is not loaded
    fileprivate(set) var isBypassed: Bool
    /// What a recalled song state asked for. Heard instead of the channel's setting, never saved.
    fileprivate(set) var recalledBypass: Bool?

    init(_ plugin: MacPluginConfiguration) {
        id = plugin.id
        info = MacAUInfo(plugin)
        isBypassed = plugin.isBypassed
    }

    var isEffectivelyBypassed: Bool { recalledBypass ?? isBypassed }

    fileprivate func applyBypass() {
        unit?.auAudioUnit.shouldBypassEffect = isEffectivelyBypassed
    }
}

/// Represents a single channel strip with instrument, effects, and mixing controls
/// Adapted from iOS ChannelStrip, using AppKit for plugin UI hosting
final class MacChannelStrip: ObservableObject, Identifiable {

    // MARK: - Properties

    /// The id of this channel's configuration, stable across launches
    let id: UUID
    var index: Int
    var name: String
    @Published private(set) var kind: MacChannelKind

    // MARK: - Audio Nodes

    private weak var engine: AVAudioEngine?
    private let mixer = AVAudioMixerNode()

    /// Where the audio engine delivers the hardware input for an audio channel.
    /// Only MacAudioEngine connects the shared input node.
    private(set) var audioInputDestination: AVAudioMixerNode?

    private let loadAudioUnit: MacAudioUnitLoader

    /// The instrument AU (synthesizer/sampler)
    private(set) var instrument: AVAudioUnit? {
        didSet {
            live.withLockUnchecked { $0.instrument = instrument }
            objectWillChange.send()
        }
    }
    private(set) var instrumentInfo: MacAUInfo? {
        didSet { onRoutingChanged?() }
    }
    private var instrumentKeepsSavedState = false

    /// Insert effects chain (up to 4)
    @Published private(set) var effectSlots: [MacEffectSlot] = []
    let maxEffects = 4
    private var effectParameterCache: [String: AUParameter] = [:]

    /// Changes whenever a pending instrument load should no longer take effect
    private var instrumentLoadToken = UUID()
    private var isRemoved = false

    /// Output node for connecting to master
    var outputNode: AVAudioMixerNode { mixer }

    // MARK: - Engine Callbacks

    /// The chain was rebuilt, so the connection to master may need repair
    var onChainRebuilt: (() -> Void)?
    var onSoloChanged: (() -> Void)?
    /// Something that decides which MIDI reaches this channel changed
    var onRoutingChanged: (() -> Void)?

    // MARK: - Channel Controls

    @Published var volume: Float = 1.0 {
        didSet {
            applyGain()
            if oldValue != volume { onMixerStateChanged?() }
        }
    }

    @Published var pan: Float = 0.0 {
        didSet {
            mixer.pan = pan
            if oldValue != pan { onMixerStateChanged?() }
        }
    }

    @Published var isMuted: Bool = false {
        didSet {
            applyGain()
            if oldValue != isMuted { onMixerStateChanged?() }
        }
    }

    @Published var isSoloed: Bool = false {
        didSet { if oldValue != isSoloed { onSoloChanged?() } }
    }

    /// Set by the audio engine while other channels are soloed and this one is not
    var isSilencedBySolo = false {
        didSet { applyGain() }
    }

    /// The only place that decides how loud a channel is
    static func effectiveGain(volume: Float, isMuted: Bool, isSilencedBySolo: Bool) -> Float {
        isMuted || isSilencedBySolo ? 0 : pow(volume, 2.2)
    }

    private func applyGain() {
        mixer.outputVolume = Self.effectiveGain(volume: volume, isMuted: isMuted, isSilencedBySolo: isSilencedBySolo)
    }

    var onMixerStateChanged: (() -> Void)?

    // MARK: - MIDI Settings

    @Published var midiChannel: Int = 0 {  // 0 = omni
        didSet { onRoutingChanged?() }
    }
    @Published var midiSourceName: String? = nil {
        didSet { onRoutingChanged?() }
    }
    @Published var scaleFilterEnabled: Bool = false {
        didSet { onRoutingChanged?() }
    }
    @Published var isChordPadTarget: Bool = false {
        didSet { onRoutingChanged?() }
    }

    // MARK: - Spillover (smooth preset transitions)

    /// State shared between the main thread and the MIDI thread
    private struct LiveState {
        var instrument: AVAudioUnit?

        /// Set of currently active (held) MIDI notes
        var activeNotes: Set<UInt8> = []

        /// Changes to apply when all notes release
        var pendingVolume: Float?
        var pendingMute: Bool?
        var pendingPan: Float?

        var hasPendingChanges: Bool {
            pendingVolume != nil || pendingMute != nil || pendingPan != nil
        }
    }

    private let live = OSAllocatedUnfairLock(uncheckedState: LiveState())

    var activeNotes: Set<UInt8> { live.withLockUnchecked { $0.activeNotes } }

    /// Check if this channel has notes being held
    var hasActiveNotes: Bool { !activeNotes.isEmpty }

    /// Check if there are pending state changes
    var hasPendingChanges: Bool { live.withLockUnchecked { $0.hasPendingChanges } }

    // MARK: - Metering

    @Published var peakLevel: Float = -60.0
    private var meterTap: Bool = false
    private var pendingPeakLevel: Float = -60.0
    private var meterUpdateTimer: Timer?

    // MARK: - State

    var isInstrumentLoaded: Bool { instrument != nil }
    @Published private var loadsInFlight = 0
    var isLoading: Bool { loadsInFlight > 0 }

    // MARK: - Host Musical Context

    private var hostTempo: Double = 120.0
    private var hostIsPlaying: Bool = true

    // MARK: - Initialization

    init(
        engine: AVAudioEngine,
        index: Int,
        id: UUID = UUID(),
        kind: MacChannelKind = .instrument,
        loader: @escaping MacAudioUnitLoader = MacChannelStrip.systemLoader
    ) {
        self.engine = engine
        self.index = index
        self.id = id
        self.kind = kind
        self.loadAudioUnit = loader
        self.name = "Channel \(index + 1)"

        setupMixer()
    }

    static let systemLoader: MacAudioUnitLoader = { description, completion in
        AVAudioUnit.instantiate(with: description, options: [], completionHandler: completion)
    }

    private func setupMixer() {
        guard let engine = engine else { return }

        engine.attach(mixer)
        applyGain()
        mixer.pan = pan

        // NOTE: Metering tap is installed lazily when instrument is loaded
        // to avoid overhead on empty channels. See installMeteringTapIfNeeded()

        // Timer to read pending meter value (200ms = 5Hz to reduce CPU load)
        // Only updates if we have a metering tap installed
        meterUpdateTimer = Timer.scheduledTimer(withTimeInterval: 0.2, repeats: true) { [weak self] _ in
            guard let self = self, self.meterTap else { return }
            let pending = self.pendingPeakLevel
            let newLevel = max(pending, self.peakLevel - 6.0)
            // Only update if changed significantly to reduce SwiftUI updates
            if abs(self.peakLevel - newLevel) > 2.0 {
                self.peakLevel = newLevel.isFinite ? newLevel : -60
            }
        }
    }

    /// Install metering tap only when needed (when instrument is loaded)
    private func installMeteringTapIfNeeded() {
        guard !meterTap, let engine = engine else { return }

        let format = mixer.outputFormat(forBus: 0)
        if format.sampleRate > 0 {
            mixer.installTap(onBus: 0, bufferSize: 2048, format: format) { [weak self] buffer, _ in
                self?.processMeterData(buffer)
            }
            meterTap = true
            print("MacChannelStrip \(index): Installed metering tap")
        }
    }

    /// Remove metering tap when instrument is unloaded
    private func removeMeteringTap() {
        guard meterTap else { return }
        mixer.removeTap(onBus: 0)
        meterTap = false
        peakLevel = -60
    }

    private func processMeterData(_ buffer: AVAudioPCMBuffer) {
        // Skip processing if muted (no audio to meter)
        guard !isMuted else {
            pendingPeakLevel = -60
            return
        }

        guard let channelData = buffer.floatChannelData else { return }

        let frameCount = Int(buffer.frameLength)
        var maxSample: Float = 0

        // Sample every 32nd frame for efficiency (still accurate enough for meters)
        let stride = max(1, frameCount / 32)
        var frame = 0
        while frame < frameCount {
            let sample = abs(channelData[0][frame])
            if sample > maxSample {
                maxSample = sample
            }
            frame += stride
        }

        let db: Float
        if maxSample > 0.0001 && maxSample.isFinite {  // Threshold to avoid log(0)
            db = 20 * log10(maxSample)
        } else {
            db = -60
        }
        pendingPeakLevel = db.isFinite ? db : -60
    }

    // MARK: - Plugin Loading

    /// Create an audio unit and return on the main thread.
    private func instantiate(_ description: AudioComponentDescription, completion: @escaping (Result<AVAudioUnit, Error>) -> Void) {
        loadsInFlight += 1
        loadAudioUnit(description) { [weak self] audioUnit, error in
            DispatchQueue.main.async {
                self?.loadsInFlight -= 1
                if let error {
                    completion(.failure(error))
                } else if let audioUnit {
                    completion(.success(audioUnit))
                } else {
                    completion(.failure(MacPluginLoadError.missingAudioUnit))
                }
            }
        }
    }

    /// Load every configured plugin, one at a time and in the configured order.
    /// Every effect has its slot from the start, and keeps it if its plugin fails.
    func restorePlugins(
        instrument: MacPluginConfiguration?,
        effects: [MacPluginConfiguration],
        onPluginFinished: @escaping (MacPluginConfiguration, Bool) -> Void,
        completion: @escaping () -> Void
    ) {
        effectSlots = effects.map { MacEffectSlot($0) }

        func loadEffect(at index: Int) {
            guard index < effects.count else {
                completion()
                return
            }
            let effect = effects[index]
            loadEffectSlot(effect) { success, _ in
                onPluginFinished(effect, success)
                loadEffect(at: index + 1)
            }
        }

        if let instrument {
            loadInstrument(instrument) { success, _ in
                onPluginFinished(instrument, success)
                loadEffect(at: 0)
            }
        } else {
            loadEffect(at: 0)
        }
    }

    // MARK: - Instrument Loading

    func loadInstrument(_ plugin: MacPluginConfiguration, completion: @escaping (Bool, Error?) -> Void) {
        guard engine != nil, !isRemoved else {
            print("MacChannelStrip \(index): loadInstrument failed - no engine")
            completion(false, MacPluginLoadError.engineUnavailable)
            return
        }

        print("MacChannelStrip \(index): Loading instrument '\(plugin.name)'")
        unloadInstrument()
        let token = instrumentLoadToken

        instantiate(plugin.audioComponentDescription) { [weak self] result in
            guard let self, let engine = self.engine, !self.isRemoved, self.instrumentLoadToken == token else {
                completion(false, MacPluginLoadError.superseded)
                return
            }

            let audioUnit: AVAudioUnit
            switch result {
            case .success(let loaded):
                audioUnit = loaded
            case .failure(let error):
                print("MacChannelStrip \(self.index): Failed to load instrument: \(error)")
                self.onRoutingChanged?()
                completion(false, error)
                return
            }

            engine.attach(audioUnit)
            if audioUnit.auAudioUnit.scheduleMIDIEventBlock == nil {
                print("MacChannelStrip \(self.index): WARNING - scheduleMIDIEventBlock is nil!")
            }

            self.applyMusicalContext(to: audioUnit.auAudioUnit)
            self.instrument = audioUnit
            self.rebuildAudioChain()

            // Install metering tap now that we have an instrument
            self.installMeteringTapIfNeeded()

            // Restored in the same turn, so a save can never capture the factory sound instead
            self.instrumentKeepsSavedState = !self.restoreState(plugin.presetData, to: audioUnit)
            self.instrumentInfo = MacAUInfo(plugin)

            print("MacChannelStrip \(self.index): Loaded instrument successfully")
            completion(true, nil)
        }
    }

    func unloadInstrument() {
        // Also abandons a load that has not finished
        instrumentLoadToken = UUID()
        guard let instrument = instrument, let engine = engine else { return }

        // Close any open plugin window for this channel's instrument
        // This ensures the window is recreated with the new instrument's UI
        PluginWindowManager.shared.closeWindow(id: "instrument-\(id)")

        instrument.auAudioUnit.musicalContextBlock = nil
        instrument.auAudioUnit.transportStateBlock = nil

        self.instrument = nil
        engine.detach(instrument)
        self.instrumentInfo = nil

        // Remove metering tap when no instrument
        removeMeteringTap()

        rebuildAudioChain()
    }

    /// Receive the Mac's current hardware input through this strip and its effects.
    /// Called by MacAudioEngine, which owns the connection to the input itself.
    func useAudioInput() {
        guard let engine, !isRemoved else { return }
        kind = .audioInput
        unloadInstrument()

        if audioInputDestination == nil {
            let destination = AVAudioMixerNode()
            engine.attach(destination)
            audioInputDestination = destination
        }

        midiSourceName = nil
        midiChannel = 0
        scaleFilterEnabled = false
        isChordPadTarget = false
        installMeteringTapIfNeeded()
        rebuildAudioChain()
    }

    func useInstrumentSource() {
        kind = .instrument
        removeAudioInputDestination()
        if instrument == nil {
            removeMeteringTap()
        }
        rebuildAudioChain()
    }

    private func removeAudioInputDestination() {
        guard let destination = audioInputDestination else { return }
        engine?.detach(destination)
        audioInputDestination = nil
    }

    // MARK: - Effects Chain

    /// The window id for an effect's editor, tied to the plugin rather than its position
    func effectWindowId(at index: Int) -> String? {
        guard effectSlots.indices.contains(index) else { return nil }
        return "effect-\(id)-\(effectSlots[index].id)"
    }

    /// Add a new effect. If it fails to load, nothing is added.
    func addEffect(_ plugin: MacPluginConfiguration, completion: @escaping (Bool, Error?) -> Void) {
        guard effectSlots.count < maxEffects else {
            completion(false, MacPluginLoadError.tooManyEffects)
            return
        }

        effectSlots.append(MacEffectSlot(plugin))
        loadEffectSlot(plugin) { [weak self] success, error in
            if !success {
                self?.effectSlots.removeAll { $0.id == plugin.id }
            }
            completion(success, error)
        }
    }

    private func loadEffectSlot(_ plugin: MacPluginConfiguration, completion: @escaping (Bool, Error?) -> Void) {
        guard engine != nil, !isRemoved else {
            completion(false, MacPluginLoadError.engineUnavailable)
            return
        }

        instantiate(plugin.audioComponentDescription) { [weak self] result in
            let audioUnit: AVAudioUnit
            switch result {
            case .success(let loaded):
                audioUnit = loaded
            case .failure(let error):
                print("MacChannelStrip: Failed to load effect '\(plugin.name)': \(error)")
                completion(false, error)
                return
            }

            // Small delay to let the audio unit initialize before rebuilding chain
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) {
                // The slot is gone when the effect or its channel was removed meanwhile
                guard let self, let engine = self.engine, !self.isRemoved,
                      let slotIndex = self.effectSlots.firstIndex(where: { $0.id == plugin.id }) else {
                    completion(false, MacPluginLoadError.superseded)
                    return
                }

                engine.attach(audioUnit)
                self.applyMusicalContext(to: audioUnit.auAudioUnit)
                self.effectSlots[slotIndex].unit = audioUnit
                self.rebuildAudioChain()
                self.effectSlots[slotIndex].keepsSavedState = !self.restoreState(plugin.presetData, to: audioUnit)
                // Last, because restoring state can change the plugin's own bypass
                self.effectSlots[slotIndex].applyBypass()

                print("MacChannelStrip \(self.index): Loaded effect '\(plugin.name)'")
                completion(true, nil)
            }
        }
    }

    func removeEffect(at index: Int) {
        guard index < effectSlots.count, let engine = engine else { return }

        // Close any open plugin window for this effect
        if let windowId = effectWindowId(at: index) {
            PluginWindowManager.shared.closeWindow(id: windowId)
        }

        let slot = effectSlots.remove(at: index)
        effectParameterCache.removeAll()

        if let effect = slot.unit {
            effect.auAudioUnit.musicalContextBlock = nil
            effect.auAudioUnit.transportStateBlock = nil
            engine.detach(effect)
        }
        rebuildAudioChain()
    }

    private func effectUnit(at index: Int) -> AVAudioUnit? {
        effectSlots.indices.contains(index) ? effectSlots[index].unit : nil
    }

    func isEffectBypassed(at index: Int) -> Bool {
        effectSlots.indices.contains(index) && effectSlots[index].isEffectivelyBypassed
    }

    /// Change the channel's own setting. It replaces whatever a song had recalled.
    func setEffectBypassed(_ bypassed: Bool, at index: Int) {
        guard effectSlots.indices.contains(index) else { return }
        let isChanged = effectSlots[index].isBypassed != bypassed
        effectSlots[index].isBypassed = bypassed
        effectSlots[index].recalledBypass = nil
        effectSlots[index].applyBypass()
        if isChanged { onMixerStateChanged?() }
    }

    /// Recall a song's bypasses without changing the channel's own settings
    func applyEffectBypasses(_ bypasses: [Bool]) {
        for (index, bypassed) in bypasses.enumerated() where effectSlots.indices.contains(index) {
            effectSlots[index].recalledBypass = bypassed
            effectSlots[index].applyBypass()
        }
    }

    // MARK: - Audio Chain Management

    private func rebuildAudioChain() {
        guard let engine = engine else {
            print("MacChannelStrip \(index): rebuildAudioChain failed - no engine")
            return
        }

        // Slots whose plugin is missing pass audio straight through
        let effects = effectSlots.compactMap(\.unit)
        let source: AVAudioNode? = kind == .audioInput ? audioInputDestination : instrument

        // Disconnect all existing connections
        for node in [source].compactMap({ $0 }) + effects {
            engine.disconnectNodeOutput(node)
        }
        engine.disconnectNodeInput(mixer)

        let format = engine.outputNode.inputFormat(forBus: 0)
        print("MacChannelStrip \(index): rebuildAudioChain with format: \(format.sampleRate)Hz, \(format.channelCount)ch")

        // Build the chain: source (instrument or hardware input) -> effects -> mixer
        if source == nil {
            print("MacChannelStrip \(index): No source to connect")
        }
        let chain = [source].compactMap { $0 } + effects + [mixer]
        for (node, next) in zip(chain, chain.dropFirst()) {
            engine.connect(node, to: next, format: format)
        }

        onChainRebuilt?()
    }

    // MARK: - Host Musical Context

    func updateMusicalContext(tempo: Double, isPlaying: Bool) {
        hostTempo = tempo
        hostIsPlaying = isPlaying
    }

    func applyMusicalContextToAllAUs() {
        if let instrument = instrument {
            applyMusicalContext(to: instrument.auAudioUnit)
        }

        for effect in effectSlots.compactMap(\.unit) {
            applyMusicalContext(to: effect.auAudioUnit)
        }
    }

    private func applyMusicalContext(to au: AUAudioUnit) {
        au.musicalContextBlock = { [weak self] (
            currentTempo: UnsafeMutablePointer<Double>?,
            timeSignatureNumerator: UnsafeMutablePointer<Double>?,
            timeSignatureDenominator: UnsafeMutablePointer<Int>?,
            currentBeatPosition: UnsafeMutablePointer<Double>?,
            sampleOffsetToNextBeat: UnsafeMutablePointer<Int>?,
            currentMeasureDownbeatPosition: UnsafeMutablePointer<Double>?
        ) -> Bool in
            guard let self = self else { return false }

            currentTempo?.pointee = self.hostTempo
            timeSignatureNumerator?.pointee = 4.0
            timeSignatureDenominator?.pointee = 4
            currentBeatPosition?.pointee = 0.0
            sampleOffsetToNextBeat?.pointee = 0
            currentMeasureDownbeatPosition?.pointee = 0.0

            return true
        }

        au.transportStateBlock = { [weak self] (
            transportStateFlags: UnsafeMutablePointer<AUHostTransportStateFlags>?,
            currentSamplePosition: UnsafeMutablePointer<Double>?,
            cycleStartBeatPosition: UnsafeMutablePointer<Double>?,
            cycleEndBeatPosition: UnsafeMutablePointer<Double>?
        ) -> Bool in
            guard let self = self else { return false }

            var rawFlags: UInt = 1  // Changed
            if self.hostIsPlaying {
                rawFlags |= 2  // Moving (playing)
            }

            transportStateFlags?.pointee = AUHostTransportStateFlags(rawValue: rawFlags)
            currentSamplePosition?.pointee = 0
            cycleStartBeatPosition?.pointee = 0
            cycleEndBeatPosition?.pointee = 0

            return true
        }
    }

    // MARK: - MIDI Handling

    // Called from the MIDI thread as well as the main thread. Nothing here may wait on the
    // main thread or touch published properties.

    private func schedule(_ data: [UInt8], on instrument: AVAudioUnit) {
        guard let midiBlock = instrument.auAudioUnit.scheduleMIDIEventBlock else { return }
        data.withUnsafeBufferPointer { bufferPointer in
            midiBlock(AUEventSampleTimeImmediate, 0, bufferPointer.count, bufferPointer.baseAddress!)
        }
    }

    private func send(_ data: [UInt8]) {
        guard let instrument = live.withLockUnchecked({ $0.instrument }) else { return }
        schedule(data, on: instrument)
    }

    func sendMIDI(noteOn note: UInt8, velocity: UInt8) {
        let instrument = live.withLockUnchecked { state -> AVAudioUnit? in
            guard let instrument = state.instrument else { return nil }
            // Track active note for spillover
            state.activeNotes.insert(note)
            return instrument
        }
        if let instrument { schedule([0x90, note, velocity], on: instrument) }
    }

    func sendMIDI(noteOff note: UInt8) {
        let (instrument, shouldApply) = live.withLockUnchecked { state -> (AVAudioUnit?, Bool) in
            guard let instrument = state.instrument else { return (nil, false) }
            // Track note release for spillover
            state.activeNotes.remove(note)
            return (instrument, state.activeNotes.isEmpty && state.hasPendingChanges)
        }
        if let instrument { schedule([0x80, note, 0], on: instrument) }

        // Apply pending state changes when all notes are released
        if shouldApply {
            DispatchQueue.main.async { [weak self] in self?.applyPendingChanges() }
        }
    }

    func sendMIDI(controlChange cc: UInt8, value: UInt8) {
        send([0xB0, cc, value])
    }

    func sendMIDI(pitchBend lsb: UInt8, msb: UInt8) {
        // Pitch bend: 0xE0 + channel, LSB, MSB
        send([0xE0, lsb, msb])
    }

    // MARK: - Audio Unit Parameters

    func getEffectParameters(at index: Int) -> [MacAUParameterInfo] {
        guard let parameterTree = effectUnit(at: index)?.auAudioUnit.parameterTree else { return [] }
        return collectParameters(from: parameterTree).filter(\.isWritable)
    }

    @discardableResult
    func setEffectParameter(
        at index: Int,
        keyPath: String?,
        fallbackAddress: AUParameterAddress?,
        normalizedValue: Float,
        outputMinimum: Float,
        outputMaximum: Float
    ) -> Bool {
        guard let parameterTree = effectUnit(at: index)?.auAudioUnit.parameterTree else { return false }

        let cacheKey = "\(effectSlots[index].id):\(keyPath ?? fallbackAddress.map(String.init) ?? "unknown")"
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

    private func collectParameters(from group: AUParameterGroup) -> [MacAUParameterInfo] {
        collectParameterNodes(from: group).map { parameter in
            MacAUParameterInfo(
                address: parameter.address,
                keyPath: parameter.keyPath,
                displayName: parameter.displayName,
                minValue: parameter.minValue,
                maxValue: parameter.maxValue,
                unit: parameter.unitName ?? "",
                isWritable: parameter.flags.contains(.flag_IsWritable)
            )
        }
    }

    /// What panic sends, in order: pedal up first so nothing stays held behind it, every
    /// note individually, then All Notes Off and All Sound Off
    static let panicMessages: [[UInt8]] = [[0xB0, 64, 0]]
        + (UInt8(0)...127).map { [0x80, $0, 0] }
        + [[0xB0, 123, 0], [0xB0, 120, 0]]

    /// Silence the instrument whatever the note tracking believes (MIDI panic)
    func sendAllNotesOff() {
        for message in Self.panicMessages {
            send(message)
        }

        // Apply any pending changes immediately
        live.withLockUnchecked { $0.activeNotes.removeAll() }
        applyPendingChanges()
    }

    // MARK: - Spillover State Management

    /// Apply state changes with spillover support
    /// If notes are active, queue changes; otherwise apply immediately
    func applyStateWithSpillover(volume: Float? = nil, pan: Float? = nil, mute: Bool? = nil, spilloverEnabled: Bool = true) {
        let isQueued = live.withLockUnchecked { state -> Bool in
            guard spilloverEnabled && !state.activeNotes.isEmpty else { return false }
            // Queue changes for when notes release
            if let volume { state.pendingVolume = volume }
            if let pan { state.pendingPan = pan }
            if let mute { state.pendingMute = mute }
            return true
        }
        if isQueued {
            print("MacChannelStrip \(index): Queued state changes (notes active)")
            return
        }

        // Apply immediately, dropping anything an earlier change left waiting
        clearPendingChanges()
        if let volume { self.volume = volume }
        if let pan { self.pan = pan }
        if let mute { self.isMuted = mute }
    }

    /// Take the pending changes out of the shared state
    private func takePendingChanges() -> (volume: Float?, pan: Float?, mute: Bool?) {
        live.withLockUnchecked { state in
            defer {
                state.pendingVolume = nil
                state.pendingPan = nil
                state.pendingMute = nil
            }
            return (state.pendingVolume, state.pendingPan, state.pendingMute)
        }
    }

    /// Apply any pending state changes
    private func applyPendingChanges() {
        let pending = takePendingChanges()
        if let volume = pending.volume { self.volume = volume }
        if let pan = pending.pan { self.pan = pan }
        if let mute = pending.mute { self.isMuted = mute }
    }

    /// Clear any pending state changes without applying
    func clearPendingChanges() {
        _ = takePendingChanges()
    }

    // MARK: - Plugin UI (macOS)

    /// Get the view controller for the instrument's UI
    func getInstrumentViewController(completion: @escaping (NSViewController?) -> Void) {
        guard let instrument = instrument else {
            completion(nil)
            return
        }

        instrument.auAudioUnit.requestViewController { viewController in
            DispatchQueue.main.async {
                completion(viewController as? NSViewController)
            }
        }
    }

    /// Get the view controller for an effect's UI
    func getEffectViewController(at index: Int, completion: @escaping (NSViewController?) -> Void) {
        guard let effect = effectUnit(at: index) else {
            completion(nil)
            return
        }

        effect.auAudioUnit.requestViewController { viewController in
            DispatchQueue.main.async {
                completion(viewController as? NSViewController)
            }
        }
    }

    // MARK: - Cleanup

    func cleanup() {
        guard let engine = engine, !isRemoved else { return }

        // Loads still in flight check this and drop their result
        isRemoved = true

        // Channel ids survive reopening a show, so a window left behind here would be
        // mistaken for the new instance's editor
        PluginWindowManager.shared.closeAllWindows(for: id)

        meterUpdateTimer?.invalidate()
        meterUpdateTimer = nil

        if meterTap {
            mixer.removeTap(onBus: 0)
            meterTap = false
        }

        let units = [instrument].compactMap { $0 } + effectSlots.compactMap(\.unit)
        self.instrument = nil
        self.effectSlots.removeAll()

        for unit in units {
            unit.auAudioUnit.musicalContextBlock = nil
            unit.auAudioUnit.transportStateBlock = nil
            engine.detach(unit)
        }

        removeAudioInputDestination()
        engine.detach(mixer)
    }

    // MARK: - State Restoration

    /// Apply saved state. Returns false when there was state that could not be applied.
    private func restoreState(_ data: Data?, to unit: AVAudioUnit) -> Bool {
        guard let data else { return true }

        do {
            let state = try NSKeyedUnarchiver.unarchivedObject(ofClasses: [NSDictionary.self, NSString.self, NSNumber.self, NSData.self, NSArray.self, NSDate.self, NSNull.self, NSSet.self, NSURL.self, NSUUID.self], from: data)
            if let dict = state as? [String: Any] {
                unit.auAudioUnit.fullState = dict
                return true
            }
        } catch {
            print("MacChannelStrip: Failed to restore plugin state: \(error)")
        }
        return false
    }

    private func saveState(of unit: AVAudioUnit) -> Data? {
        guard let state = unit.auAudioUnit.fullState else { return nil }

        do {
            return try NSKeyedArchiver.archivedData(withRootObject: state, requiringSecureCoding: false)
        } catch {
            print("MacChannelStrip: Failed to save plugin state: \(error)")
            return nil
        }
    }

    /// The instrument's current state, or nil when the saved state should be left alone
    func saveInstrumentState() -> Data? {
        guard let instrument, !instrumentKeepsSavedState else { return nil }
        return saveState(of: instrument)
    }

    /// The effect's current state, or nil when the saved state should be left alone
    func saveEffectState(id: UUID) -> Data? {
        guard let slot = effectSlots.first(where: { $0.id == id }),
              let unit = slot.unit, !slot.keepsSavedState else { return nil }
        return saveState(of: unit)
    }

    /// The saved sound of a loaded plugin could not be read. It is being kept as it was.
    var hasUnreadableInstrumentState: Bool { instrument != nil && instrumentKeepsSavedState }
}

// MARK: - AU Info

struct MacAUInfo: Codable, Equatable {
    let name: String
    let manufacturerName: String
    let componentType: UInt32
    let componentSubType: UInt32
    let componentManufacturer: UInt32

    init(_ plugin: MacPluginConfiguration) {
        name = plugin.name
        manufacturerName = plugin.manufacturerName
        componentType = plugin.audioComponentDescription.componentType
        componentSubType = plugin.audioComponentDescription.componentSubType
        componentManufacturer = plugin.audioComponentDescription.componentManufacturer
    }

    var isInstrument: Bool {
        componentType == kAudioUnitType_MusicDevice
    }

    var isEffect: Bool {
        componentType == kAudioUnitType_Effect || componentType == kAudioUnitType_MusicEffect
    }
}
