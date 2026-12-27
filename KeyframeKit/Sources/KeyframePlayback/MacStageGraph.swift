#if os(macOS)
import AVFoundation
import KeyframeKit
import StudioBloom

/// The live Mac path. A show owns its own preloaded bank. All control calls
/// are serialized by the host. The audio and MIDI callbacks stay in C++.
public final class MacStageGraph {
    public struct Reading: Equatable, Sendable {
        public let chord: String?
        public let level: Float?
        public let attacks: UInt32
        public let running: Bool
        public let clipping: Bool
    }
    public struct Route: Sendable {
        public let instrument: Int
        public let layer: StudioScore.Layer

        public init(_ instrument: Int, _ layer: StudioScore.Layer) {
            self.instrument = instrument
            self.layer = layer
        }
    }

    private static let bloomType: AudioComponentDescription = {
        // A private registration avoids changing the installed AU or taking
        // its identifier. This is the Bloom AU running inside Keyframe.
        let d = AudioComponentDescription(componentType: kAudioUnitType_Effect, componentSubType: 0x6B66_626C,
            componentManufacturer: 0x4B46_726D, componentFlags: 0, componentFlagsMask: 0)
        AUAudioUnit.registerSubclass(BloomAudioUnit.self, as: d, name: "Keyframe: Bloom", version: 1)
        return d
    }()

    private let engine: AVAudioEngine
    private let bank: [AVAudioUnit]
    private let router: KFStageRouter
    private let faders: [AVAudioMixerNode]
    private let monitor: AVAudioMixerNode?
    private let bloom: BloomAudioUnit?
    private var parameters = [String: AUParameter]()
    private var lastRoutes: [Int: Int] = [:]
    private var song: UUID?
    private var key: Int?
    private var from: [Float] = []
    private var to: [Float] = []
    private var ramp = 0.0
    private var rampStart = 0.0
    private var endpoint: UInt32 = 0
    private var wantsBloom = false
    private var master: Float = 0
    private var dryLevel: Float = 0

    public init(engine: AVAudioEngine, instruments: [AVAudioUnit], guitar: Bool) throws {
        self.engine = engine
        self.bank = instruments
        guard let router = KFStageRouter(units: instruments.map(\.auAudioUnit)),
              instruments.allSatisfy({ $0.auAudioUnit.outputBusses.count > 0 }) else {
            throw LibraryError("One of the Mac instruments cannot receive notes.")
        }
        self.router = router
        if !engine.isInManualRenderingMode {
            let format = engine.outputNode.outputFormat(forBus: 0)
            guard format.sampleRate > 0 && format.channelCount > 0 else {
                throw LibraryError("Choose a working Mac output before going live.")
            }
        }
        let output = engine.mainMixerNode
        if engine.isInManualRenderingMode {
            engine.connect(output, to: engine.outputNode, format: engine.manualRenderingFormat)
        }
        output.outputVolume = 0
        let rate = engine.isInManualRenderingMode ? engine.manualRenderingFormat.sampleRate
            : engine.outputNode.outputFormat(forBus: 0).sampleRate
        // A newly attached source can still report 44.1 kHz until negotiation.
        // Letting it resample here would offset the beat grid from the mixer.
        guard let clockFormat = AVAudioFormat(standardFormatWithSampleRate: rate, channels: 2) else {
            throw LibraryError("The Mac output has an unsupported clock rate.")
        }
        let clock = router.makeClock(rate: rate)
        engine.attach(clock)
        engine.connect(clock, to: output, fromBus: 0, toBus: 0, format: clockFormat)
        if guitar {
            let input = engine.inputNode
            let format = input.outputFormat(forBus: 0)
            guard format.sampleRate > 0, (1...2).contains(format.channelCount) else {
                throw LibraryError("Select a mono or stereo guitar input in Mac Sound settings.")
            }
            let node = AVAudioUnitEffect(audioComponentDescription: Self.bloomType)
            guard let unit = node.auAudioUnit as? BloomAudioUnit else { throw LibraryError("Bloom could not open.") }
            bloom = unit
            let tree = Dictionary((unit.parameterTree?.allParameters ?? []).map { ($0.identifier, $0) },
                                    uniquingKeysWith: { first, _ in first })
            guard ["enable", "panic", "slot6On", "tempo", "key"].allSatisfy({ tree[$0] != nil }) else {
                throw LibraryError("Bloom could not prepare its six parts.")
            }
            parameters = tree
            let dry = AVAudioMixerNode()
            monitor = dry
            engine.attach(node)
            engine.attach(dry)
            engine.connect(input, to: node, format: format)
            engine.connect(node, to: dry, format: format)
            engine.connect(dry, to: output, format: nil)
            dry.outputVolume = 0
            unit.midiOutputEventBlock = router.output
        } else {
            bloom = nil
            monitor = nil
        }

        var controls: [AVAudioMixerNode] = []
        for node in instruments {
            let fader = AVAudioMixerNode()
            engine.attach(node)
            engine.attach(fader)
            node.auAudioUnit.musicalContextBlock = router.context
            node.auAudioUnit.transportStateBlock = router.transport
            engine.connect(node, to: fader, format: nil)
            engine.connect(fader, to: output, format: nil)
            fader.outputVolume = 0
            controls.append(fader)
        }
        faders = controls
        from = Array(repeating: 0, count: instruments.count)
        to = from
    }

    public func start(keyboard: UInt32 = 0) throws {
        // Attaching and negotiating busses can reset a mixer's output gain.
        // Keep the entire graph closed until the bank and dry path are set.
        engine.mainMixerNode.outputVolume = 0
        set("enable", 0)
        engine.prepare()
        monitor?.outputVolume = dryLevel
        try engine.start()
        if keyboard != 0 {
            guard router.attachKeyboard(keyboard) else {
                stop()
                throw LibraryError("The selected MIDI keyboard is no longer available.")
            }
            endpoint = keyboard
        }
        // Bloom deliberately starts disarmed after resource allocation.
        // Only an explicit start may arm it, after the graph is running.
        if wantsBloom { set("enable", 1) }
        engine.mainMixerNode.outputVolume = master
    }

    public func stop() {
        engine.mainMixerNode.outputVolume = 0
        monitor?.outputVolume = 0
        set("enable", 0)
        set("panic", 1)
        router.detachKeyboard()
        endpoint = 0
        router.panic()
        engine.stop()
        bloom?.midiOutputEventBlock = nil
        for unit in bank {
            unit.auAudioUnit.musicalContextBlock = nil
            unit.auAudioUnit.transportStateBlock = nil
        }
    }

    public func read() -> Reading {
        let snapshot = bloom?.snapshot()
        let chord = snapshot?.sounding
        return Reading(chord: chord == "—" ? nil : chord, level: snapshot?.levelDb,
                       attacks: router.attacks, running: engine.isRunning, clipping: snapshot?.clipping ?? false)
    }

    public func setLevel(_ value: Double) {
        master = Float(min(1, max(0, value)))
        engine.mainMixerNode.outputVolume = master
    }
    public func setDry(_ value: Double) {
        dryLevel = Float(min(1, max(0, value)))
        monitor?.outputVolume = dryLevel
    }
    public func keyboard(_ status: UInt8, _ a: UInt8, _ b: UInt8) { router.keyboard(status, first: a, second: b) }
    public func releaseKeys() { router.releaseKeys() }
    public func setHold(_ held: Bool) { set("hold", held ? 1 : 0) }
    public func setBloomEnabled(_ enabled: Bool) {
        wantsBloom = enabled && !lastRoutes.isEmpty
        set("enable", wantsBloom && engine.isRunning ? 1 : 0)
    }
    public var controller: UInt32 { endpoint }

    /// Unchanged strips keep their held notes over a cue boundary. Bloom
    /// receives the same slot, tempo, capo, articulation and dynamics as iPad.
    public func recall(_ cue: StudioScore.Cue, routes: [Route], fade: Double, now: Double) throws {
        guard routes.allSatisfy({ bank.indices.contains($0.instrument) }) else {
            throw LibraryError("Prepare the Mac stage again to load this sound.")
        }
        let meter = cue.meter.split(separator: "/").compactMap { Int($0) }
        router.clock(cue.bpm, numerator: meter.first ?? 4, denominator: meter.last ?? 4, restart: song != cue.id.row)
        song = cue.id.row
        let nextKey = cue.key.map { ($0.pitchClass + ($0.isMinor ? 3 : 0)) % 12 + 1 } ?? 0
        let lanes = routes.filter { $0.layer.slot != nil }
        let slots = Dictionary(lanes.map { ($0.layer.slot!, $0.instrument) }, uniquingKeysWith: { first, _ in first })
        let reset = slots != lastRoutes || nextKey != key
        if reset { set("enable", 0); set("hold", 0) }
        lastRoutes = slots
        key = nextKey
        from = faders.map(\.outputVolume)
        to = Array(repeating: 0, count: bank.count)
        let byInstrument = Dictionary(grouping: routes, by: \.instrument)
        for i in bank.indices {
            guard let matches = byInstrument[i], let layer = matches.max(by: { $0.layer.level < $1.layer.level })?.layer else {
                router.route(i, slot: -1, transpose: 0)
                continue
            }
            let offset = layer.slot == nil ? cue.keyboardOffset + min(3, max(-3, layer.channel?.octaveTranspose ?? 0)) * 12 : 0
            router.route(i, slot: layer.slot ?? (layer.level > 0 ? 0 : -1), transpose: offset)
            faders[i].pan = Float(layer.pan)
            to[i] = Float(layer.level)
        }
        ramp = min(120, max(0, fade))
        rampStart = now
        tick(now)

        guard bloom != nil else { return }
        let setup = cue.guitar ?? GuitarSetup()
        set("key", Float(nextKey))
        set("tempo", Float(cue.bpm))
        set("capo", Float(setup.capo ?? 0))
        set("dynamics", Float(setup.dynamics ?? 60))
        set("gate", Float(setup.gate ?? -55))
        set("ending", 0)
        set("fade", Float(setup.fade ?? 4))
        set("follow", 2)
        set("bassNote", 1)
        set("swell", 0)
        set("bendRange", 2)
        let parts: [BloomPart] = [.pad, .strings, .synth, .steel, .bass]
        for slot in 1...6 {
            let prefix = "slot\(slot)"
            set(slot == 1 ? "midiChannel" : prefix + "Channel", Float(slot))
            guard let layer = lanes.first(where: { $0.layer.slot == slot })?.layer,
                  let part = layer.element.bloomPart else {
                set(prefix + "On", 0)
                continue
            }
            set(prefix + "Part", Float(parts.firstIndex(of: part) ?? 0))
            set(prefix + "Style", Float(BloomStyle.allCases.firstIndex(of: layer.element.bloomStyle ?? .simple) ?? 0))
            set(prefix + "Entry", 0)
            set(slot == 1 ? "velocity" : prefix + "Velocity", Float(layer.element.bloomVelocity ?? 70))
            set(prefix + "On", 1)
        }
        setBloomEnabled(true)
    }

    public func tick(_ now: Double) {
        guard ramp >= 0 else { return }
        let progress = ramp == 0 ? 1 : Float(min(1, max(0, (now - rampStart) / ramp)))
        for i in faders.indices { faders[i].outputVolume = from[i] + progress * (to[i] - from[i]) }
        if progress >= 1 { ramp = -1 }
    }

    var levels: [Float] { faders.map(\.outputVolume) }
    func parameter(_ name: String) -> Float? { parameters[name]?.value }

    private func set(_ name: String, _ value: Float) {
        if let p = parameters[name] { bloom?.setHostParameter(p, value: value) }
    }
}
#endif
