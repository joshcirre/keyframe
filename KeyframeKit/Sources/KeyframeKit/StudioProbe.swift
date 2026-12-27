import Foundation
import CryptoKit

/// A bounded sound check. The iPad receives musical settings for one part,
/// never raw MIDI, an arbitrary AU state or a recording request.
public struct StudioPhrase: Codable, Hashable, Sendable {
    public struct Harmony: Codable, Hashable, Sendable {
        public let root: Int
        public let bass: Int
        public let minor: Bool
        public let intervals: [Int]

        init(root: Int, bass: Int, minor: Bool, intervals: [Int]? = nil) {
            self.root = root
            self.bass = bass
            self.minor = minor
            self.intervals = intervals ?? [0, minor ? 3 : 4, 7]
        }

        init(_ chord: Chord, shift: Int) {
            let quality = chord.name.dropFirst().drop(while: { "#♯b♭".contains($0) })
            self.init(root: (chord.root + shift + 12) % 12, bass: (chord.bass + shift + 12) % 12,
                      minor: quality.hasPrefix("-") || (quality.hasPrefix("m") && !quality.hasPrefix("maj")),
                      intervals: chord.auditionIntervals)
        }
    }

    public static let rate = 44_100
    public static let longest = rate * 12
    public let bpm: Int
    public let numerator: Int
    public let denominator: Int
    public let octave: Int
    public let frames: Int
    public let harmony: [Harmony]
    public let part: BloomPart?
    public let style: BloomStyle
    public let velocity: Int
    public let dynamics: Int
    public var seconds: Double { Double(frames) / Double(Self.rate) }

    /// A long chart is split at chord boundaries. All layers use the same
    /// clock, including when some sounds come from a paired iPad.
    private static func perPage(_ cue: StudioScore.Cue) -> Int {
        let capacity = 12 * Double(cue.chords.count) / cue.duration
        return Int(max(1, min(16, floor(capacity + 0.00001))))
    }
    public static func pages(_ cue: StudioScore.Cue) -> Int {
        max(1, (cue.chords.count + perPage(cue) - 1) / perPage(cue))
    }
    public static func range(_ cue: StudioScore.Cue, page: Int) -> Range<Int> {
        let start = max(0, min(page, pages(cue) - 1)) * perPage(cue)
        return start..<min(cue.chords.count, start + perPage(cue))
    }

    public init(cue: StudioScore.Cue, layer: StudioScore.Layer, page: Int = 0) {
        bpm = cue.bpm
        let meter = cue.meter.split(separator: "/").compactMap { Int($0) }
        numerator = meter.count == 2 ? meter[0] : 4
        denominator = meter.count == 2 ? meter[1] : 4
        octave = layer.slot == nil ? layer.channel?.octaveTranspose ?? 0 : 0
        let range = Self.range(cue, page: page)
        let seconds = min(12, max(0.5, cue.chords.count < 2
            ? min(cue.duration, max(1, ceil(2 / cue.secondsPerBar)) * cue.secondsPerBar)
            : cue.duration * Double(range.count) / Double(cue.chords.count)))
        if cue.chords.isEmpty {
            let root = cue.key?.pitchClass ?? 0
            harmony = [Harmony(root: root, bass: root, minor: cue.key?.isMinor ?? false)]
        } else {
            harmony = cue.chords[range].map { Harmony($0, shift: cue.chartShift) }
        }
        frames = min(Self.longest, max(22_050, Int((seconds * Double(Self.rate)).rounded())))
        part = layer.element.bloomPart
        style = layer.element.bloomStyle ?? .simple
        velocity = layer.element.bloomVelocity ?? (part == nil ? 82 : 70)
        dynamics = Int((cue.guitar?.dynamics ?? 60).rounded())
    }

    public func validate() throws {
        guard (20...300).contains(bpm), (22_050...Self.longest).contains(frames),
              (1...99).contains(numerator), [2,4,8,16].contains(denominator), (-3...3).contains(octave),
              (1...16).contains(harmony.count),
              harmony.allSatisfy({ (0..<12).contains($0.root) && (0..<12).contains($0.bass)
                  && (1...6).contains($0.intervals.count) && $0.intervals.first == 0
                  && $0.intervals.allSatisfy { (0...15).contains($0) } }),
              (1...127).contains(velocity), (0...100).contains(dynamics),
              part != .steel || style == .simple,
              style != .movingLine || part == .pad || part == .strings else {
            throw LibraryError("Check the chords, tempo and Bloom settings for this cue.")
        }
    }
}

public struct StudioProbe: Codable, Sendable {
    /// A device-wide failure. Finish the local parts of this request without
    /// asking the same unavailable iPad again for every other sound.
    public struct Unavailable: LocalizedError, Sendable {
        public let message: String
        public init(_ message: String) { self.message = message }
        public var errorDescription: String? { message }
    }

    /// Report enough information to recognize a reused channel without
    /// sending native state, preset names or private parameter values.
    public static func match(plugin: String, patch: SoundPatch?, slot: Int?) -> String? {
        struct Identity: Encodable {
            let plugin: String
            let patch: SoundPatch?
            let slot: Int?
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        guard let bytes = try? encoder.encode(Identity(plugin: plugin, patch: patch, slot: slot)) else { return nil }
        return Data(SHA256.hash(data: bytes)).base64EncodedString()
    }
    public enum Source: Codable, Hashable, Sendable {
        case instrument(plugin: String, version: String?, patch: SoundPatch?)
        case channel(id: UUID, revision: String)
    }
    public let id: UUID
    public let device: UUID
    public let source: Source
    public let phrase: StudioPhrase
    public init(device: UUID, source: Source, phrase: StudioPhrase) {
        self.id = UUID()
        self.device = device
        self.source = source
        self.phrase = phrase
    }

    public func validate() throws {
        try phrase.validate()
        switch source {
        case .channel(_, let revision):
            guard !revision.isEmpty, revision.utf8.count <= 128 else { throw LibraryError("Get a fresh channel report.") }
        case .instrument(let plugin, let version, let patch):
            guard plugin.utf8.count < 64, DeviceInventory.Plugin.Codes(id: plugin) != nil,
                  (version?.utf8.count ?? 0) < 128, (patch?.parameters?.count ?? 0) <= 128,
                  (patch?.preset?.utf8.count ?? 0) <= 1024,
                  patch?.parameters?.contains(where: { $0.path.utf8.count > 1024 }) != true else {
                throw LibraryError("Check the instrument and its preset controls.")
            }
            try patch?.validate(plugin: plugin)
        }
    }

    /// Stereo signed PCM16, 44.1 kHz, with no container metadata or URLs.
    public struct Reply: Codable, Sendable {
        public let id: UUID
        public let audio: Data
        public init(id: UUID, audio: Data) { self.id = id; self.audio = audio }
    }

    public func checked(_ result: Reply) throws -> Data {
        try validate()
        guard result.id == id, result.audio.count == phrase.frames * 4 else {
            throw LibraryError("The iPad returned a different sound check. Try this cue again.")
        }
        return result.audio
    }
}
