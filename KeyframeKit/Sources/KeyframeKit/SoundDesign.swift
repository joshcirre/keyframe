import Foundation

/// The exact sound to load on a new instrument instance. No opaque plug-in state
/// or file names are accepted from the sender.
public struct SoundPatch: Codable, Hashable, Sendable {
    public static let samplerID = "aumu/samp/appl"

    public struct Control: Codable, Hashable, Sendable {
        public var path: String
        public var value: Double
        public init(path: String, value: Double) {
            self.path = path
            self.value = value
        }
    }

    public enum Voice: String, Codable, CaseIterable, Sendable {
        case halo, strings, pulse, steel, bass, felt, chime, organ

        public var name: String {
            switch self {
            case .halo: "Warm pad"
            case .strings: "Chamber strings"
            case .pulse: "Analog pulse"
            case .steel: "Swelling steel"
            case .bass: "Round bass"
            case .felt: "Felt keys"
            case .chime: "Glass bell"
            case .organ: "Soft organ"
            }
        }
    }

    /// Original Keyframe programs for Apple's sampler, or an AU preset and edits.
    public var voice: Voice?
    public var attack: Double?
    public var release: Double?
    public var tone: Double?
    public var preset: String?
    public var number: Int?
    public var parameters: [Control]?

    public init(voice: Voice? = nil, attack: Double? = nil, release: Double? = nil, tone: Double? = nil,
                preset: String? = nil, number: Int? = nil, parameters: [Control]? = nil) {
        self.voice = voice
        self.attack = attack
        self.release = release
        self.tone = tone
        self.preset = preset
        self.number = number
        self.parameters = parameters
    }

    public func validate(plugin: String?) throws {
        guard let plugin, !plugin.isEmpty else { throw LibraryError("A patch needs an instrument plugin id.") }
        let controls = parameters ?? []
        if voice != nil {
            guard plugin == Self.samplerID, preset == nil, number == nil, controls.isEmpty else {
                throw LibraryError("A Keyframe voice uses \(Self.samplerID) with attack, release and tone only.")
            }
            try check(attack, in: 0.001...4, "Attack in seconds")
            try check(release, in: 0.02...6, "Release in seconds")
            try check(tone, in: 0...1, "Tone")
            return
        }
        guard attack == nil, release == nil, tone == nil else {
            throw LibraryError("Use a Keyframe voice for attack, release and tone, or AU parameter paths for other instruments.")
        }
        if let preset {
            guard !preset.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                throw LibraryError("Use the preset name from list_patches.")
            }
        } else if controls.isEmpty || number != nil {
            throw LibraryError("A patch needs an exact preset name or parameter values. A number alone can change meaning.")
        }
        var used = Set<String>()
        for control in controls {
            guard !control.path.isEmpty, used.insert(control.path).inserted, control.value.isFinite else {
                throw LibraryError("Each patch control needs a unique path and a finite value.")
            }
        }
    }
}

private func check(_ value: Double?, in range: ClosedRange<Double>, _ name: String) throws {
    if let value, !range.contains(value) {
        throw LibraryError("\(name) must be between \(range.lowerBound) and \(range.upperBound).")
    }
}

public enum BloomStyle: String, Codable, CaseIterable, Sendable {
    case simple, strums, eighths, arpeggio, fastArpeggio, movingLine
}

/// Applied only to sets with a Bloom part. The dry path stays on the selected input.
public struct GuitarSetup: Codable, Equatable, Sendable {
    public static let bloomID = "aufx/blm1/Blom"
    public var channel: String?
    public var level: Double?
    public var dynamics: Double?
    public var gate: Double?
    public var fade: Double?
    public var capo: Int?

    public init(channel: String? = nil, level: Double? = nil, dynamics: Double? = nil,
                gate: Double? = nil, fade: Double? = nil, capo: Int? = nil) {
        self.channel = channel
        self.level = level
        self.dynamics = dynamics
        self.gate = gate
        self.fade = fade
        self.capo = capo
    }

    func validate() throws {
        if let channel, channel.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            throw LibraryError("Use an audio input name from get_ipad.")
        }
        try check(level, in: 0...1, "Dry guitar level")
        try check(dynamics, in: 0...100, "Bloom dynamics")
        try check(gate, in: -80 ... -25, "Bloom gate in dB")
        try check(fade, in: 1...20, "Bloom ending fade in seconds")
        if let capo, !(0...11).contains(capo) { throw LibraryError("Capo must be between 0 and 11.") }
    }
}

extension LibrarySong {
    public var usesBloom: Bool { elements?.contains { $0.bloomPart != nil } == true }
    public var usesSoundDesign: Bool { usesBloom || elements?.contains { $0.patch != nil } == true }

    /// Explicit assignments win. A second pad goes to slot 6 by default.
    public func bloomSlots() throws -> [String: Int] {
        var result = [String: Int]()
        for element in elements ?? [] {
            guard let part = element.bloomPart else {
                if element.bloomSlot != nil || element.bloomStyle != nil || element.bloomVelocity != nil {
                    throw LibraryError("Choose a Bloom part for \(element.name) first.")
                }
                continue
            }
            if let slot = element.bloomSlot {
                guard (1...6).contains(slot), !result.values.contains(slot) else {
                    throw LibraryError("Each Bloom slot must be unique and between 1 and 6.")
                }
                result[element.name] = slot
            }
            if let v = element.bloomVelocity, !(1...127).contains(v) {
                throw LibraryError("Bloom velocity must be between 1 and 127.")
            }
            let style = element.bloomStyle ?? .simple
            if part == .steel && style != .simple || style == .movingLine && part != .pad && part != .strings {
                throw LibraryError("Bloom cannot play \(part.rawValue) in the \(style.rawValue) style.")
            }
        }
        let defaults: [BloomPart] = [.pad, .strings, .synth, .steel, .bass, .pad]
        for el in elements ?? [] where el.bloomPart != nil && el.bloomSlot == nil {
            let free = (1...6).filter { !result.values.contains($0) }
            guard let slot = free.first(where: { defaults[$0 - 1] == el.bloomPart }) ?? free.first else {
                throw LibraryError("Bloom supports up to six independent parts in a song.")
            }
            result[el.name] = slot
        }
        return result
    }
}
