import AVFoundation
import KeyframeKit

/// A short-lived, isolated instance. This never opens an input, starts the live
/// engine or changes a preset on a channel in the user's session.
enum SoundInspector {
    private static let units = [
        "value", "index", "switch", "%", "s", "frames", "phase", "rate", "Hz", "cents", "semitones",
        "MIDI note", "CC", "dB", "gain", "degrees", "crossfade", "fader", "pan", "m", "absolute cents",
        "octaves", "BPM", "beats", "ms", "ratio", "custom", "MIDI 2 controller"
    ]

    static func version(_ version: UInt32) -> String {
        "\(version >> 16).\((version >> 8) & 255).\(version & 255)"
    }

    static func report(_ unit: AUAudioUnit, plugin: DeviceInventory.Plugin) -> PluginSounds {
        let presets = (unit.factoryPresets ?? []).map { PluginSounds.Preset(name: $0.name, number: $0.number, source: "factory") }
            + (unit.supportsUserPresets ? unit.userPresets : []).map { PluginSounds.Preset(name: $0.name, number: $0.number, source: "user") }
        let controls = (unit.parameterTree?.allParameters ?? []).compactMap { p -> PluginSounds.Parameter? in
            guard p.minValue.isFinite, p.maxValue.isFinite else { return nil }
            let index = Int(p.unit.rawValue)
            let label = p.unitName ?? (units.indices.contains(index) ? units[index] : "unit \(index)")
            let value = p.flags.contains(.flag_IsReadable) ? p.value : nil
            return PluginSounds.Parameter(path: p.keyPath, name: p.displayName, address: String(p.address),
                                          min: Double(p.minValue), max: Double(p.maxValue),
                                          value: value.flatMap { $0.isFinite ? Double($0) : nil },
                                          unit: label, choices: p.valueStrings, writable: p.flags.contains(.flag_IsWritable))
        }
        return PluginSounds(plugin: plugin.id, version: version(unit.componentVersion),
                            presets: presets, parameters: controls, midiOutputs: unit.midiOutputNames,
                            receivesMIDI: unit.scheduleMIDIEventBlock != nil, latency: unit.latency.isFinite ? unit.latency : 0,
                            inputs: unit.inputBusses.count, outputs: unit.outputBusses.count,
                            hasEditor: unit.providesUserInterface, currentPreset: unit.currentPreset?.name)
    }

    @MainActor
    static func load(_ plugin: DeviceInventory.Plugin, timeout: Double = 12) async throws -> AVAudioUnit {
        guard let codes = DeviceInventory.Plugin.Codes(id: plugin.id) else { throw PluginLoadError.missingUnit }
        let desc = AudioComponentDescription(componentType: codes.type, componentSubType: codes.subtype,
                                              componentManufacturer: codes.manufacturer, componentFlags: 0, componentFlagsMask: 0)
        return try await withCheckedThrowingContinuation { continuation in
            var finished = false
            func finish(_ result: Result<AVAudioUnit, Error>) {
                guard !finished else { return }
                finished = true
                continuation.resume(with: result)
            }
            AVAudioUnit.instantiate(with: desc, options: []) { unit, error in
                DispatchQueue.main.async {
                    if let unit { finish(.success(unit)) }
                    else { finish(.failure(error ?? PluginLoadError.missingUnit)) }
                }
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + timeout) { finish(.failure(PluginLoadError.timedOut)) }
        }
    }

    /// One short note, then a voiced chord and a quiet gap for the release.
    /// Effects use the same sampler phrase every time. Only the last node's
    /// output is captured. There is no hardware input in this graph.
    static func render(_ unit: AVAudioUnit, source: AVAudioUnitSampler? = nil, to file: URL, id: UUID) throws -> PluginSounds.Preview {
        let instrument = source ?? unit
        guard unit.auAudioUnit.outputBusses.count > 0, source == nil || unit.auAudioUnit.inputBusses.count > 0 else {
            throw LibraryError("This unit does not expose the audio buses needed for a preview.")
        }
        guard let send = instrument.auAudioUnit.scheduleMIDIEventBlock else { throw LibraryError("No MIDI input.") }
        let rate = 44100.0
        let format = AVAudioFormat(standardFormatWithSampleRate: rate, channels: 2)!
        let graph = AVAudioEngine()
        try graph.enableManualRenderingMode(.offline, format: format, maximumFrameCount: 512)
        graph.attach(unit)
        if let source {
            graph.attach(source)
            graph.connect(source, to: unit, format: format)
        }
        defer {
            graph.stop()
            if let source {
                graph.detach(source)
                source.auAudioUnit.reset()
            }
            graph.detach(unit)
            unit.auAudioUnit.reset()
        }
        graph.connect(unit, to: graph.mainMixerNode, format: format)
        graph.prepare()
        try graph.start()
        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 512)!
        let mono = AVAudioFormat(standardFormatWithSampleRate: rate, channels: 1)!
        let length = 224 * 512
        let clip = AVAudioPCMBuffer(pcmFormat: mono, frameCapacity: AVAudioFrameCount(length))!
        clip.frameLength = clip.frameCapacity
        let samples = clip.floatChannelData![0]
        func midi(_ a: UInt8, _ b: UInt8, _ c: UInt8) {
            var message = (a, b, c)
            withUnsafeBytes(of: &message) { send(AUEventSampleTimeImmediate, 0, 3, $0.baseAddress!.assumingMemoryBound(to: UInt8.self)) }
        }
        var peak: Float = 0
        var sustain: Float = 0
        var tail: Float = 0
        for block in 0..<224 {
            switch block {
            case 0: midi(0x90, 43, 86)
            case 38: midi(0x80, 43, 0)
            case 48: midi(0x90, 55, 80)
            case 50: midi(0x90, 62, 72)
            case 52: midi(0x90, 71, 69)
            case 147: for note: UInt8 in [55, 62, 71] { midi(0x80, note, 0) }
            default: break
            }
            guard try graph.renderOffline(512, to: buffer) == .success, buffer.frameLength == 512 else {
                throw LibraryError("This instrument could not render offline.")
            }
            for frame in 0..<512 {
                let x = (buffer.floatChannelData![0][frame] + buffer.floatChannelData![1][frame]) * 0.5
                guard x.isFinite else { throw LibraryError("Invalid audio from instrument.") }
                samples[block * 512 + frame] = x
                peak = max(peak, abs(x))
                if (114...146).contains(block) { sustain = max(sustain, abs(x)) }
                if block > 192 { tail = max(tail, abs(x)) }
            }
        }
        guard peak > 0.0001 else { throw LibraryError("No sound for the preview notes.") }
        // Keep relative levels. Attenuate loud presets and taper the edges.
        let gain = min(1, 0.55 / peak)
        for frame in 0..<length {
            samples[frame] *= gain * min(1, Float(frame) / 64, Float(length - frame - 1) / 2048)
        }
        let settings: [String: Any] = [AVFormatIDKey: kAudioFormatMPEG4AAC, AVNumberOfChannelsKey: 1,
                                       AVSampleRateKey: rate, AVEncoderBitRateKey: 64000]
        let out = try AVAudioFile(forWriting: file, settings: settings, commonFormat: .pcmFormatFloat32, interleaved: false)
        try out.write(from: clip)
        out.close()
        func db(_ x: Float) -> Double { (200 * log10(Double(max(x, 0.000001)))).rounded() / 10 }
        var preview = PluginSounds.Preview(id: id, peakDB: db(peak), sustainDB: db(sustain), tailDB: db(tail))
        preview.input = source == nil ? "MIDI notes" : "Keyframe felt keys"
        return preview
    }
}
