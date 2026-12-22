import Foundation

/// Songs, setlists and iPad inventories, as one JSON file each. Separate files let a sync
/// service merge edits to different songs without a conflict.
public struct Library: Sendable {
    public let directory: URL

    public init(directory: URL) {
        self.directory = directory
    }

    /// `KEYFRAME_LIBRARY` replaces the usual folder.
    public static var standard: Library {
        if let path = ProcessInfo.processInfo.environment["KEYFRAME_LIBRARY"], !path.isEmpty {
            return Library(directory: URL(filePath: path, directoryHint: .isDirectory))
        }
        return Library(directory: .applicationSupportDirectory.appending(path: "Keyframe/Library", directoryHint: .isDirectory))
    }

    // MARK: - Reading

    public struct Contents<Item> {
        public var items: [Item] = []
        /// Files that could not be read. They are left alone.
        public var problems: [String] = []
    }

    public func songs() throws -> Contents<LibrarySong> {
        var contents: Contents<LibrarySong> = try read("Songs")
        contents.items.sort { $0.title.localizedStandardCompare($1.title) == .orderedAscending }
        return contents
    }

    /// Newest first. Setlists without a date go last.
    public func setlists() throws -> Contents<LibrarySetlist> {
        var contents: Contents<LibrarySetlist> = try read("Setlists")
        contents.items.sort { ($0.date ?? "", $1.name) > ($1.date ?? "", $0.name) }
        return contents
    }

    /// Most recently published first.
    public func devices() throws -> Contents<DeviceInventory> {
        var contents: Contents<DeviceInventory> = try read("Devices")
        contents.items.sort { $0.publishedAt > $1.publishedAt }
        return contents
    }

    private func read<Item: Decodable>(_ folder: String) throws -> Contents<Item> {
        let url = directory.appending(path: folder, directoryHint: .isDirectory)
        guard FileManager.default.fileExists(atPath: url.path) else { return Contents() }

        var contents = Contents<Item>()
        let files = try FileManager.default.contentsOfDirectory(at: url, includingPropertiesForKeys: nil)
        for file in files.sorted(by: { $0.path < $1.path }) where file.pathExtension == "json" {
            do {
                contents.items.append(try Self.decode(Data(contentsOf: file)))
            } catch {
                contents.problems.append("\(folder)/\(file.lastPathComponent): \(Self.describe(error))")
            }
        }
        return contents
    }

    /// With fractions, so that the newer of two changes in the same second can be told.
    private static let dateStyle = Date.ISO8601FormatStyle(includingFractionalSeconds: true)

    private struct Header: Decodable { let formatVersion: Int }

    static func decode<Item: Decodable>(_ data: Data) throws -> Item {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .custom { decoder in
            let container = try decoder.singleValueContainer()
            let text = try container.decode(String.self)
            // Whole seconds are valid too, for files that were written by hand
            guard let date = (try? dateStyle.parse(text)) ?? (try? Date.ISO8601FormatStyle().parse(text)) else {
                throw DecodingError.dataCorruptedError(in: container, debugDescription: "\"\(text)\" is not a date and time.")
            }
            return date
        }
        guard try decoder.decode(Header.self, from: data).formatVersion <= libraryFormatVersion else {
            throw LibraryError("made with a newer version of Keyframe")
        }
        return try decoder.decode(Item.self, from: data)
    }

    static func encode(_ item: some Encodable) throws -> Data {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .custom { date, encoder in
            var container = encoder.singleValueContainer()
            try container.encode(date.formatted(dateStyle))
        }
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        return try encoder.encode(item)
    }

    /// A message that says which field is wrong, for a person or an agent to act on.
    static func describe(_ error: Error) -> String {
        func path(_ context: DecodingError.Context) -> String {
            context.codingPath.map { $0.intValue.map { "[\($0)]" } ?? $0.stringValue }.joined(separator: ".")
        }
        switch error {
        case DecodingError.keyNotFound(let key, let context):
            let place = path(context)
            return "\"\(key.stringValue)\" is missing" + (place.isEmpty ? "" : " in \(place)")
        case DecodingError.typeMismatch(let type, let context), DecodingError.valueNotFound(let type, let context):
            return "\(path(context)) must be \(type)"
        case DecodingError.dataCorrupted(let context):
            return "\(path(context)): \(context.debugDescription)"
        default:
            return error.localizedDescription
        }
    }

    // MARK: - Writing

    public func save(_ song: LibrarySong) throws {
        try song.validate()
        try write(song, to: "Songs", id: song.id)
    }

    public func save(_ setlist: LibrarySetlist) throws {
        try setlist.validate()
        try write(setlist, to: "Setlists", id: setlist.id)
    }

    public func save(_ device: DeviceInventory) throws {
        try write(device, to: "Devices", id: device.id)
    }

    private func write(_ item: some Encodable, to folder: String, id: UUID) throws {
        let folder = directory.appending(path: folder, directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try Self.encode(item).write(to: folder.appending(path: "\(id.uuidString).json"), options: .atomic)
    }

    public func delete(_ song: LibrarySong) throws {
        try moveToDeleted("Songs", id: song.id)
    }

    public func delete(_ setlist: LibrarySetlist) throws {
        try moveToDeleted("Setlists", id: setlist.id)
    }

    /// Keeps the file, so that a mistake can be undone.
    private func moveToDeleted(_ folder: String, id: UUID) throws {
        let deleted = directory.appending(path: "Deleted/\(folder)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: deleted, withIntermediateDirectories: true)
        let target = deleted.appending(path: "\(id.uuidString).json")
        try? FileManager.default.removeItem(at: target)
        try FileManager.default.moveItem(at: directory.appending(path: "\(folder)/\(id.uuidString).json"), to: target)
    }

    /// Runs one change at a time, also between processes. Several agents can have a server each.
    func locked<Result>(_ body: () throws -> Result) throws -> Result {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let descriptor = open(directory.path, O_RDONLY)
        guard descriptor >= 0 else { throw LibraryError("Cannot open \(directory.path)") }
        defer { close(descriptor) }
        guard flock(descriptor, LOCK_EX) == 0 else { throw LibraryError("Cannot lock \(directory.path)") }
        return try body()
    }
}
