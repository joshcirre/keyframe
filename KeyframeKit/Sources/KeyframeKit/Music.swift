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
