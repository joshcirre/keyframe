import Foundation

/// Builds a single-program SoundFont for AUSampler from a small, portable recipe.
/// The oscillators are original. No instrument samples or user files are needed.
/// Render once when loading the session, never on the audio thread or on a pad tap.
public enum VoiceBank {
    private struct Tone {
        let attack, decay: Double
        let sustainCB: Int
        let release: Double
        let partials: [Double]
        let spread: Double

        init(_ attack: Double, _ decay: Double, _ sustainCB: Int, _ release: Double,
             _ partials: [Double], _ spread: Double) {
            self.attack = attack
            self.decay = decay
            self.sustainCB = sustainCB
            self.release = release
            self.partials = partials
            self.spread = spread
        }
    }

    private static func program(_ voice: SoundPatch.Voice) -> Tone {
        let tone: Tone
        switch voice {
        case .halo:    tone = Tone(0.32, 1.5, 24, 1.2, [1, 0.40, 0.20, 0.12, 0.04, 0.03], 0.30)
        case .strings: tone = Tone(0.24, 1.1, 18, 0.85, [1, 0.56, 0.52, 0.28, 0.22, 0.19, 0.16, 0.12, 0.09, 0.05], 0.40)
        case .pulse:   tone = Tone(0.012, 0.44, 100, 0.19, [1, 0.13, 0.39, 0.08, 0.23, 0.03, 0.12], 0.12)
        case .steel:   tone = Tone(0.11, 2.8, 72, 0.63, [1, 0.66, 0.18, 0.27, 0.23, 0.08, 0.13, 0.025], 0.09)
        case .bass:    tone = Tone(0.014, 0.68, 36, 0.14, [1, 0.32, 0.11, 0.09, 0.03], 0)
        case .felt:    tone = Tone(0.008, 3.6, 180, 0.47, [1, 0.48, 0.16, 0.05, 0.025], 0.13)
        case .chime:   tone = Tone(0.006, 1.9, 230, 0.64, [1, 0.13, 0.08, 0.38, 0, 0.16, 0, 0.10], 0.11)
        case .organ:   tone = Tone(0.03, 0.8, 10, 0.12, [1, 0.53, 0.32, 0.16, 0, 0.075], 0.04)
        }

        return tone
    }

    public static func defaults(for voice: SoundPatch.Voice) -> (attack: Double, release: Double, tone: Double) {
        let preset = program(voice)
        return (preset.attack, preset.release, 0.5)
    }

    public static func make(_ patch: SoundPatch) throws -> Data {
        try patch.validate(plugin: SoundPatch.samplerID)
        guard let voice = patch.voice else { throw LibraryError("Choose a Keyframe voice.") }
        let tone = program(voice)
        var pcm = Data(), samples = Data(), zones = Data(), generators = Data()
        let roots = [36, 48, 60, 72, 84]
        let brightness = patch.tone ?? 0.5
        func gen(_ id: Int, _ value: Int) { generators.words(id, value) }
        func tc(_ seconds: Double) -> Int { Int((1200 * log2(seconds)).rounded()) }

        for (i, root) in roots.enumerated() {
            let start = pcm.count / 2
            let pitch = 440 * exp2(Double(root - 69) / 12)
            // Integral cycles make even the beating sidebands loop without a seam.
            let cycles = Int((pitch * 1.32).rounded())
            let length = Int((24_000 * Double(cycles) / pitch).rounded())
            let rate = Int((pitch * Double(length) / Double(cycles)).rounded())
            var wave = [Double](repeating: 0, count: length)
            for (index, partial) in tone.partials.enumerated() where partial > 0 {
                let h = index + 1
                guard pitch * Double(h) < 9_000 else { continue }
                let level = partial * pow(0.25 + brightness * 1.5, Double(index) * 0.56)
                let phase = Double(h * h) * 1.473
                let stretch = voice == .chime && h > 2 ? 1.018 : (voice == .felt ? 1 + Double(index*index) * 0.0004 : 1)
                let n = (Double(cycles * h) * stretch).rounded()
                let step = 2 * Double.pi / Double(length)
                for frame in wave.indices {
                    let t = Double(frame) * step
                    let angle = n * t + phase
                    wave[frame] += level * (sin(angle) + tone.spread * (
                        sin(angle - t + Double(h)) + 0.74 * sin(angle + t * 2 + phase)))
                }
            }
            let gain = 27_000 / max(1, wave.lazy.map(abs).max() ?? 1)
            let samples16 = (0..<(length + 32)).map { Int16((wave[$0 % length] * gain).rounded()).littleEndian }
            samples16.withUnsafeBytes { pcm.append(contentsOf: $0) }
            pcm.append(Data(count: 46 * 2))
            samples.label("\(voice.rawValue) \(root)")
            samples.dwords(start, start + length + 32, start + 16, start + length + 16, rate)
            samples.words(root, 0, 1) // root plus zero fine tuning, no link, mono

            zones.words(generators.count / 4, 0)
            let low = i == 0 ? 0 : root - 6
            let high = i == roots.count - 1 ? 127 : root + 5
            gen(43, low | high << 8) // key range must come first
            gen(34, tc(patch.attack ?? tone.attack))
            gen(36, tc(tone.decay))
            gen(37, tone.sustainCB)
            gen(38, tc(patch.release ?? tone.release))
            gen(54, 1) // continuous loop through release
            gen(53, i) // sampleID always last
        }
        zones.words(generators.count / 4, 0)
        generators.words(0, 0)
        samples.label("EOS")
        samples.append(Data(count: 26))
        var info = Data(), data = Data(), programs = Data()
        info.chunk("ifil", Data([2, 0, 1, 0]))
        info.chunk("isng", Data("EMU8000\0".utf8))
        info.chunk("INAM", Data("Keyframe\0\0".utf8))
        data.chunk("smpl", pcm)
        var presets = Data()
        for (i, name) in [voice.name, "EOP"].enumerated() {
            presets.label(name)
            presets.words(0, 0, i)
            presets.dwords(0, 0, 0)
        }
        var inst = Data()
        inst.label(voice.name)
        inst.words(0)
        inst.label("EOI")
        inst.words(roots.count)
        programs.chunk("phdr", presets)
        programs.chunk("pbag", Data([0,0,0,0,1,0,0,0]))
        programs.chunk("pmod", Data(count: 10))
        programs.chunk("pgen", Data([41,0,0,0,0,0,0,0]))
        programs.chunk("inst", inst)
        programs.chunk("ibag", zones)
        programs.chunk("imod", Data(count: 10))
        programs.chunk("igen", generators)
        programs.chunk("shdr", samples)
        var bank = Data("sfbk".utf8)
        bank.chunk("LIST", Data("INFO".utf8) + info)
        bank.chunk("LIST", Data("sdta".utf8) + data)
        bank.chunk("LIST", Data("pdta".utf8) + programs)
        var file = Data()
        file.chunk("RIFF", bank)
        return file
    }
}

private extension Data {
    mutating func chunk(_ name: String, _ bytes: Data) {
        append(contentsOf: name.utf8)
        dwords(bytes.count)
        append(bytes)
        if !bytes.count.isMultiple(of: 2) { append(0) }
    }
    mutating func label(_ name: String) {
        let bytes = name.utf8.prefix(19)
        append(contentsOf: bytes)
        append(Data(count: 20 - bytes.count))
    }
    mutating func words(_ values: Int...) {
        for value in values {
            append(UInt8(truncatingIfNeeded: value))
            append(UInt8(truncatingIfNeeded: value >> 8))
        }
    }
    mutating func dwords(_ values: Int...) {
        for value in values { words(value, value >> 16) }
    }
}
