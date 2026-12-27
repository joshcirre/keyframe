import Foundation

/// Raise this when older apps could no longer read a file correctly.
public let libraryFormatVersion = 1

/// One sound in a song, such as a pad or a steel guitar.
public struct Element: Codable, Equatable, Sendable {
    /// Unique within the song. Sections refer to it.
    public var name: String
    /// A plugin on the iPad, as listed by the iPad.
    public var plugin: String?
    /// The name of a channel that is already set up on the iPad.
    public var channel: String?
    /// What Bloom plays on this element. Without it, the performer plays it.
    public var bloomPart: BloomPart?
    public var bloomSlot: Int?
    public var bloomStyle: BloomStyle?
    public var bloomVelocity: Int?
    public var patch: SoundPatch?
}

public enum BloomPart: String, Codable, CaseIterable, Sendable {
    case pad, strings, synth, steel, bass
}

public struct ElementLevel: Codable, Equatable, Sendable {
    public var element: String
    /// 0 is silent and 1 is full.
    public var level: Double
}

public struct SongSection: Codable, Equatable, Sendable {
    public var name: String
    /// The progression, one chord per item, for Bloom and for the performer.
    public var chords: [Chord]?
    public var bars: Int?
    /// Elements that sound in this section. Any other element is silent.
    public var elements: [ElementLevel]?
    /// How long elements take to reach their new level.
    public var fadeSeconds: Double?
    public var notes: String?
}

public struct LibrarySong: Codable, Equatable, Identifiable, Sendable {
    public var formatVersion = libraryFormatVersion
    public var id = UUID()
    public var title: String
    public var artist: String?
    /// The key that is heard.
    public var key: MusicalKey?
    /// The key the performer's hands play in, when it differs, for example with transpose.
    public var playedKey: MusicalKey?
    public var bpm: Double?
    public var timeSignature: String?
    public var notes: String?
    /// Where the details came from, such as a Planning Center song.
    public var links: [String]?
    public var elements: [Element]?
    public var sections: [SongSection]?
    public var modifiedAt = Date()

    public func validate() throws {
        try requireName(title, "title")
        try validateBPM(bpm)
        if let timeSignature, timeSignature.range(of: #"^[1-9][0-9]?/(2|4|8|16)$"#, options: .regularExpression) == nil {
            throw LibraryError("\"\(timeSignature)\" is not a time signature. Write it like 4/4 or 6/8.")
        }

        _ = try bloomSlots()
        var names: Set<String> = []
        for element in elements ?? [] {
            try requireName(element.name, "element name")
            try element.patch?.validate(plugin: element.plugin)
            if element.patch != nil && element.channel != nil {
                throw LibraryError("A patch needs a new instrument. Leave out channel to keep the existing sound intact.")
            }
            guard names.insert(element.name).inserted else {
                throw LibraryError("Two elements are called \"\(element.name)\". Element names must be unique in a song.")
            }
        }
        for section in sections ?? [] {
            try requireName(section.name, "section name")
            if let bars = section.bars, bars < 1 {
                throw LibraryError("Section \"\(section.name)\" needs at least 1 bar.")
            }
            if let fade = section.fadeSeconds, !(0...120).contains(fade) {
                throw LibraryError("The fade in section \"\(section.name)\" must be between 0 and 120 seconds.")
            }
            var used: Set<String> = []
            for level in section.elements ?? [] {
                guard names.contains(level.element) else {
                    throw LibraryError("Section \"\(section.name)\" uses \"\(level.element)\", which is not one of the song's elements.")
                }
                guard used.insert(level.element).inserted else {
                    throw LibraryError("Section \"\(section.name)\" lists \"\(level.element)\" twice.")
                }
                guard (0...1).contains(level.level) else {
                    throw LibraryError("The level of \"\(level.element)\" in section \"\(section.name)\" must be between 0 and 1.")
                }
            }
        }
    }
}

public struct SetlistItem: Codable, Equatable, Sendable {
    public var songID: UUID
    /// Optional short name for a small pad, independent of the library title.
    public var stageTitle: String?
    /// Replaces the song's own value for this setlist only.
    public var key: MusicalKey?
    public var bpm: Double?
    public var notes: String?
}

public struct LibrarySetlist: Codable, Equatable, Identifiable, Sendable {
    public var formatVersion = libraryFormatVersion
    public var id = UUID()
    public var name: String
    /// yyyy-MM-dd. A plain date, so it cannot move with the time zone.
    public var date: String?
    public var notes: String?
    public var guitar: GuitarSetup?
    public var items: [SetlistItem] = []
    public var modifiedAt = Date()

    public func validate() throws {
        try requireName(name, "name")
        try guitar?.validate()
        if let date {
            let style = Date.ISO8601FormatStyle(timeZone: .gmt).year().month().day()
            guard let parsed = try? style.parse(date), parsed.formatted(style) == date else {
                throw LibraryError("\"\(date)\" is not a date. Write it like 2027-01-03.")
            }
        }
        for item in items {
            try validateBPM(item.bpm)
            if let title = item.stageTitle { try requireName(title, "stage title") }
        }
    }
}

/// What an iPad says it has. The iPad writes this. Nothing on the Mac may change it.
public struct DeviceInventory: Codable, Equatable, Identifiable, Sendable {
    public struct Plugin: Codable, Equatable, Identifiable, Sendable {
        /// "type/subtype/manufacturer" codes, which stay the same when a plugin is renamed.
        public var id: String
        public var name: String
        public var manufacturer: String
        public var kind: Kind
        public var version: String?

        public init(id: String, name: String, manufacturer: String, kind: Kind) {
            self.id = id
            self.name = name
            self.manufacturer = manufacturer
            self.kind = kind
        }

        /// The Audio Unit codes that make up an id.
        public struct Codes: Equatable, Sendable {
            public var type: UInt32
            public var subtype: UInt32
            public var manufacturer: UInt32

            public init(type: UInt32, subtype: UInt32, manufacturer: UInt32) {
                self.type = type
                self.subtype = subtype
                self.manufacturer = manufacturer
            }

            public init?(id: String) {
                let codes = id.split(separator: "/", omittingEmptySubsequences: false).map(Self.code)
                guard codes.count == 3, let type = codes[0], let subtype = codes[1], let manufacturer = codes[2] else { return nil }
                self.init(type: type, subtype: subtype, manufacturer: manufacturer)
            }

            public var id: String {
                [type, subtype, manufacturer].map(Self.text).joined(separator: "/")
            }

            /// A code is any four bytes. The ones that are not plain text, or that an id uses
            /// itself, are written as in a web address, such as %2F.
            private static func text(_ code: UInt32) -> String {
                withUnsafeBytes(of: code.bigEndian) { bytes in
                    bytes.map { byte in
                        (0x20...0x7E).contains(byte) && byte != UInt8(ascii: "/") && byte != UInt8(ascii: "%")
                            ? String(UnicodeScalar(byte)) : String(format: "%%%02X", byte)
                    }.joined()
                }
            }

            private static func code(_ text: Substring) -> UInt32? {
                var bytes: [UInt8] = []
                var rest = text.utf8
                while let byte = rest.popFirst() {
                    guard byte == UInt8(ascii: "%") else {
                        bytes.append(byte)
                        continue
                    }
                    guard rest.count >= 2, let escaped = UInt8(String(decoding: rest.prefix(2), as: UTF8.self), radix: 16) else { return nil }
                    bytes.append(escaped)
                    rest = rest.dropFirst(2)
                }
                return bytes.count == 4 ? bytes.reduce(0) { $0 << 8 | UInt32($1) } : nil
            }
        }
    }

    public enum Kind: String, Codable, CaseIterable, Sendable {
        case instrument, effect, midi
    }

    public struct Channel: Codable, Equatable, Identifiable, Sendable {
        public var id: UUID
        public var name: String
        /// Plugin ids, instrument first.
        public var plugins: [String]
        public var kind: Kind?
        /// Only faders and a revision travel with the report. Native state
        /// and effects stay on the device that owns the channel.
        public var volume: Double?
        public var pan: Double?
        public var soundRevision: String?
        /// Identifies the plug-in/patch/slot that SetlistConverter would reuse.
        public var instrumentMatch: String?
        public var hasNativeSound: Bool?
        public var octaveTranspose: Int?

        public enum Kind: String, Codable, Sendable {
            case instrument
            /// Such as a guitar or a microphone
            case audioInput
        }

        public init(id: UUID, name: String, plugins: [String], kind: Kind? = nil) {
            self.id = id
            self.name = name
            self.plugins = plugins
            self.kind = kind
        }
    }

    public var formatVersion = libraryFormatVersion
    public var id: UUID
    public var name: String
    public var publishedAt: Date
    public var plugins: [Plugin]
    /// Channels in the session that was open.
    public var channels: [Channel]
    /// Setlists it has received.
    public var receipts: [SetlistReceipt]?
    /// Missing on iPads running the original setlist receiver.
    public var soundDesignVersion: Int?
    public var sounds: [PluginSounds]?

    public init(id: UUID, name: String, publishedAt: Date, plugins: [Plugin], channels: [Channel], receipts: [SetlistReceipt]? = nil) {
        self.id = id
        self.name = name
        self.publishedAt = publishedAt
        self.plugins = plugins
        self.channels = channels
        self.receipts = receipts
    }
}

private func requireName(_ text: String, _ label: String) throws {
    guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
        throw LibraryError("The \(label) cannot be empty.")
    }
}

private func validateBPM(_ bpm: Double?) throws {
    guard let bpm else { return }
    guard (20...300).contains(bpm) else {
        throw LibraryError("\(bpm.formatted()) BPM is outside 20 to 300.")
    }
}
