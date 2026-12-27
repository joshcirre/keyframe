import Foundation

public struct LibraryError: LocalizedError, Equatable {
    public let message: String
    public init(_ message: String) { self.message = message }
    public var errorDescription: String? { message }
}

private let naturals: [Character: Int] = ["C": 0, "D": 2, "E": 4, "F": 5, "G": 7, "A": 9, "B": 11]

/// Reads a note name from the start of `text`. Returns its pitch class and what follows it.
private func parseNote(_ text: Substring) -> (pitchClass: Int, rest: Substring)? {
    guard let letter = text.first, let natural = naturals[letter] else { return nil }
    let rest = text.dropFirst()
    switch rest.first {
    case "#", "♯": return ((natural + 1) % 12, rest.dropFirst())
    case "b", "♭": return ((natural + 11) % 12, rest.dropFirst())
    default: return (natural, rest)
    }
}

/// A key such as "Bb" or "F#m", stored the way it was written.
public struct MusicalKey: Codable, Equatable, Sendable {
    public let name: String
    public let pitchClass: Int
    public let isMinor: Bool

    public init(_ text: String) throws {
        let name = text.trimmingCharacters(in: .whitespaces)
        guard let (pitchClass, rest) = parseNote(Substring(name)) else { throw Self.error(text) }
        switch rest.trimmingCharacters(in: .whitespaces) {
        case "", "maj", "major", "Major": isMinor = false
        case "m", "min", "minor", "Minor": isMinor = true
        default: throw Self.error(text)
        }
        self.name = name
        self.pitchClass = pitchClass
    }

    private static func error(_ text: String) -> LibraryError {
        LibraryError("\"\(text)\" is not a key. Write it like C, Bb, F#m or D minor.")
    }

    public init(from decoder: Decoder) throws {
        try self.init(decoder.singleValueContainer().decode(String.self))
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(name)
    }
}

/// A chord symbol such as "G", "F#m7" or "C/E", stored the way it was written.
public struct Chord: Codable, Equatable, Sendable {
    public let name: String
    public let root: Int
    /// The bass note after a slash, or the root.
    public let bass: Int

    public init(_ text: String) throws {
        let name = text.trimmingCharacters(in: .whitespaces)
        let error = LibraryError("\"\(text)\" is not a chord. Write it like G, F#m7 or C/E, with one chord per item.")
        guard let (root, rest) = parseNote(Substring(name)) else { throw error }

        // The slash in 6/9 is part of the quality
        var quality = rest
        var bass = root
        if let slash = rest.lastIndex(of: "/"), let note = parseNote(rest[rest.index(after: slash)...]) {
            guard note.rest.isEmpty else { throw error }
            bass = note.pitchClass
            quality = rest[..<slash]
        }
        let pattern = #"^(maj|min|dim|aug|sus|add|omit|no|m|M|\+|-|°|ø|Δ|#|b|\(|\)|/9|[0-9])*$"#
        guard quality.range(of: pattern, options: .regularExpression) != nil else { throw error }

        self.name = name
        self.root = root
        self.bass = bass
    }

    public init(from decoder: Decoder) throws {
        try self.init(decoder.singleValueContainer().decode(String.self))
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(name)
    }
}

extension Chord {
    /// Keep the quality (including a 6/9) when a set occurrence changes key.
    public func shifted(by semitones: Int, flats: Bool = false) -> String {
        guard !semitones.isMultiple(of: 12), let (_, suffix) = parseNote(name[...]) else { return name }
        let names = flats ? ["C","Db","D","Eb","E","F","Gb","G","Ab","A","Bb","B"]
                          : ["C","C#","D","D#","E","F","F#","G","G#","A","A#","B"]
        func note(_ pitch: Int) -> String { names[(pitch + semitones % 12 + 12) % 12] }
        if let slash = suffix.lastIndex(of: "/"), parseNote(suffix[suffix.index(after: slash)...]) != nil {
            return note(root) + String(suffix[..<slash]) + "/" + note(bass)
        }
        return note(root) + suffix
    }

    /// Small, playable keyboard voicings for the chord-symbol audition.
    /// Bloom chooses its own voicing from the root, bass and major/minor evidence.
    var auditionIntervals: [Int] {
        let quality = String(parseNote(name[...])?.rest ?? "")
        let diminished = quality.contains("dim") || quality.contains("°") || quality.contains("ø")
        let minor = diminished || quality.hasPrefix("-") || (quality.hasPrefix("m") && !quality.hasPrefix("maj"))
        let augmented = quality.contains("aug") || quality.contains("+") || quality.contains("#5")
        let third = quality.contains("sus2") ? 2 : quality.contains("sus") ? 5 : minor ? 3 : 4
        let fifth = diminished || quality.contains("b5") ? 6 : augmented ? 8 : 7
        var notes = [0]
        if quality != "5", !quality.contains("no3"), !quality.contains("omit3") { notes.append(third) }
        if !quality.contains("no5"), !quality.contains("omit5") { notes.append(fifth) }
        if quality.contains("6") || quality.contains("dim7") || quality.contains("°7") {
            notes.append(9)
        } else if quality.contains("7") || (quality.contains("9") && !quality.contains("add")) || quality.contains("ø") {
            notes.append(quality.contains("maj") || quality.contains("M") || quality.contains("Δ") ? 11 : 10)
        }
        if quality.contains("9") { notes.append(quality.contains("b9") ? 13 : quality.contains("#9") ? 15 : 14) }
        return notes
    }
}
