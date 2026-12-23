import CryptoKit
import Foundation

/// Everything one Mac has prepared. An iPad gets the same package over iCloud or nearby.
public struct SetlistPackage: Codable, Equatable, Sendable {
    public var formatVersion = libraryFormatVersion
    public var macID: UUID
    public var macName: String
    public var sentAt: Date
    public var songs: [LibrarySong]
    public var setlists: [LibrarySetlist]

    // Older iPads must still receive their existing shows. They ignore this
    // extra key instead of opening a guitar show as silent keyboard channels.
    private enum CodingKeys: CodingKey { case formatVersion, macID, macName, sentAt, songs, setlists, preparedSetlists }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        formatVersion = try c.decode(Int.self, forKey: .formatVersion)
        macID = try c.decode(UUID.self, forKey: .macID)
        macName = try c.decode(String.self, forKey: .macName)
        sentAt = try c.decode(Date.self, forKey: .sentAt)
        songs = try c.decode([LibrarySong].self, forKey: .songs)
        let legacy = try c.decode([LibrarySetlist].self, forKey: .setlists)
        setlists = try c.decodeIfPresent([LibrarySetlist].self, forKey: .preparedSetlists) ?? legacy
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(formatVersion, forKey: .formatVersion)
        try c.encode(macID, forKey: .macID)
        try c.encode(macName, forKey: .macName)
        try c.encode(sentAt, forKey: .sentAt)
        try c.encode(songs, forKey: .songs)
        let enhanced = Set(songs.filter(\.usesSoundDesign).map(\.id))
        let legacy = setlists.filter { set in
            set.guitar == nil && !set.items.contains { enhanced.contains($0.songID) }
        }
        try c.encode(legacy, forKey: .setlists)
        if legacy.count != setlists.count { try c.encode(setlists, forKey: .preparedSetlists) }
    }

    public init(macID: UUID, macName: String, sentAt: Date = Date(), songs: [LibrarySong], setlists: [LibrarySetlist]) {
        self.macID = macID
        self.macName = macName
        self.sentAt = sentAt
        self.songs = songs
        self.setlists = setlists
    }
}

/// An iPad's word that it has a setlist and can play it.
public struct SetlistReceipt: Codable, Equatable, Sendable {
    public var setlistID: UUID
    /// Which version of the setlist and its songs it has.
    public var revision: String
    public var receivedAt: Date
    /// What the performer should open.
    public var sessionName: String
    /// What the iPad could not set up, such as a plugin that was missing when it arrived.
    public var problems: [String]?
    /// How many presets the performer removed since it arrived.
    public var removedPresets: Int?
    /// The performer deleted the session, and this version will not come back.
    public var isDeleted: Bool?

    public init(setlistID: UUID, revision: String, receivedAt: Date, sessionName: String, problems: [String]? = nil) {
        self.setlistID = setlistID
        self.revision = revision
        self.receivedAt = receivedAt
        self.sessionName = sessionName
        self.problems = problems
    }
}

extension LibrarySetlist {
    /// Far more than a show needs, and few enough for an iPad to handle.
    public static let maximumPresetCount = 2000

    /// An iPad makes a preset for every section, each time the song is in the setlist.
    public func presetCount(songs: [LibrarySong]) -> Int {
        let counts = Dictionary(songs.map { ($0.id, max($0.sections?.count ?? 0, 1)) }, uniquingKeysWith: { first, _ in first })
        return items.reduce(0) { $0 + (counts[$1.songID] ?? 0) }
    }

    /// Checks a setlist that came from elsewhere, with the songs it uses.
    public func validate(songs: [LibrarySong]) throws {
        try validate()
        let songIDs = Set(items.map(\.songID))
        for song in songs where songIDs.contains(song.id) { try song.validate() }
        guard presetCount(songs: songs) <= Self.maximumPresetCount else {
            throw LibraryError("It has more than \(Self.maximumPresetCount) sections.")
        }
    }

    /// Changes whenever something that is played or shown changes, in the setlist or its songs.
    public func revision(songs: [LibrarySong]) throws -> String {
        var hash = SHA256()
        func add(_ item: some Encodable) throws {
            hash.update(data: try Library.encode(item))
        }
        var setlist = self
        setlist.modifiedAt = .distantPast
        try add(setlist)
        for item in items {
            var song = songs.first { $0.id == item.songID }
            song?.modifiedAt = .distantPast
            try add(song)
        }
        return hash.finalize().prefix(12).map { String(format: "%02x", $0) }.joined()
    }
}

extension Date {
    /// This date, or just after `previous` if that is later.
    public func after(_ previous: Date?) -> Date {
        // More than the thousandths of a second that are kept
        previous.map { max(self, $0 + 0.002) } ?? self
    }
}

extension Library {
    private struct Mac: Codable {
        var formatVersion = libraryFormatVersion
        var id = UUID()
        var lastSentAt: Date?
    }

    private var macFile: URL { directory.appending(path: "Mac.json") }

    /// Identifies this library to an iPad. Made on first use.
    public func macID() throws -> UUID {
        try mac().id
    }

    private func mac() throws -> Mac {
        let file = macFile
        if let data = try? Data(contentsOf: file) { return try Self.decode(data) }
        let mac = Mac()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        do {
            try Self.encode(mac).write(to: file, options: .withoutOverwriting)
            return mac
        } catch CocoaError.fileWriteFileExists {
            // Another process was first
            return try Self.decode(Data(contentsOf: file))
        }
    }

    /// Fails if any file cannot be read, so that an iPad never takes part of a library for all of it.
    /// Call it inside `locked`, or it could mix songs from before and after a change.
    public func package(macName: String) throws -> SetlistPackage {
        let songs = try songs(), setlists = try setlists()
        let problems = songs.problems + setlists.problems
        guard problems.isEmpty else {
            throw LibraryError("Some files cannot be read: \(problems.joined(separator: "; "))")
        }
        // Always later than the one before, also after the clock was set back, so that an iPad
        // can tell which is newer when they come in different ways
        var mac = try mac()
        let sentAt = Date().after(mac.lastSentAt)
        mac.lastSentAt = sentAt
        try Self.encode(mac).write(to: macFile, options: .atomic)
        return SetlistPackage(macID: mac.id, macName: macName, sentAt: sentAt, songs: songs.items, setlists: setlists.items)
    }

    /// Takes a report from iCloud, unless a newer one is here already.
    public func receive(_ device: DeviceInventory) throws {
        if let known = try devices().items.first(where: { $0.id == device.id }), known.publishedAt >= device.publishedAt { return }
        try save(device)
    }
}

/// The Keyframe folder in iCloud Drive. Every file has a single writer, so there is nothing to
/// merge: a Mac writes its own package, and an iPad writes its own inventory.
public struct CloudFolder: Sendable {
    public let directory: URL

    public init(directory: URL) {
        self.directory = directory
    }

    #if os(macOS)
    /// Nil until Keyframe has used iCloud on an iPad with the same Apple account.
    /// `KEYFRAME_ICLOUD` replaces the usual folder.
    public static var standard: CloudFolder? {
        let environment = ProcessInfo.processInfo.environment
        // A library somewhere else is a trial, and must not reach the real iPad
        let usual = environment["KEYFRAME_LIBRARY"] == nil
            ? NSString("~/Library/Mobile Documents/iCloud~com~keyframe~mki/Documents").expandingTildeInPath : ""
        let path = environment["KEYFRAME_ICLOUD"] ?? usual
        guard !path.isEmpty, FileManager.default.fileExists(atPath: path) else { return nil }
        return CloudFolder(directory: URL(filePath: path, directoryHint: .isDirectory))
    }
    #endif

    public func send(_ package: SetlistPackage) throws {
        try write(package, to: "Macs/\(package.macID.uuidString).json")
    }

    public func packages() throws -> Library.Contents<SetlistPackage> {
        try read("Macs")
    }

    public func publish(_ device: DeviceInventory) throws {
        try write(device, to: "Devices/\(device.id.uuidString).json")
    }

    public func devices() throws -> Library.Contents<DeviceInventory> {
        try read("Devices")
    }

    func write(_ item: some Encodable, to path: String) throws {
        try writeData(Library.encode(item), to: directory.appending(path: path))
    }

    func writeData(_ data: Data, to file: URL) throws {
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try coordinate { coordinator, error in
            coordinator.coordinate(writingItemAt: file, options: .forReplacing, error: error) { url in
                Result { try data.write(to: url, options: .atomic) }
            }
        }
    }

    private func read<Item: Decodable>(_ folder: String) throws -> Library.Contents<Item> {
        let url = directory.appending(path: folder, directoryHint: .isDirectory)
        guard FileManager.default.fileExists(atPath: url.path) else { return .init() }

        var contents = Library.Contents<Item>()
        for entry in try FileManager.default.contentsOfDirectory(at: url, includingPropertiesForKeys: nil) {
            var file = entry
            if entry.pathExtension == "icloud" {
                // An iPad can list a file that is only in iCloud as ".name.json.icloud"
                file = url.appending(path: String(entry.deletingPathExtension().lastPathComponent.dropFirst()))
            }
            guard file.pathExtension == "json" else { continue }
            do {
                contents.items.append(try Library.decode(try data(of: file)))
            } catch {
                contents.problems.append("\(folder)/\(file.lastPathComponent): \(Library.describe(error))")
            }
        }
        return contents
    }

    #if os(macOS)
    /// Never waits for a download, because every tool reads this first and may be offline.
    func data(of file: URL) throws -> Data {
        let values = try file.resourceValues(forKeys: [.ubiquitousItemDownloadingStatusKey])
        // Nil for a file that is not in iCloud
        if let status = values.ubiquitousItemDownloadingStatus, status != .current {
            try? FileManager.default.startDownloadingUbiquitousItem(at: file)
            guard status == .downloaded else { throw LibraryError("still downloading from iCloud") }
        }
        return try Self.contents(of: file)
    }
    #else
    func data(of file: URL) throws -> Data {
        // Coordinating downloads the file first if it is only in iCloud
        try coordinate { coordinator, error in
            coordinator.coordinate(readingItemAt: file, options: [], error: error) { url in
                Result { try Self.contents(of: url) }
            }
        }
    }
    #endif

    private static func contents(of file: URL) throws -> Data {
        guard try file.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0 <= maximumMessageSize else {
            throw LibraryError("too large")
        }
        return try Data(contentsOf: file)
    }

    private func coordinate<Value>(_ body: (NSFileCoordinator, NSErrorPointer) -> Result<Value, Error>?) throws -> Value {
        var error: NSError?
        let result = body(NSFileCoordinator(), &error)
        if let error { throw error }
        guard let result else { throw LibraryError("iCloud did not give access to the file.") }
        return try result.get()
    }
}

private extension NSFileCoordinator {
    func coordinate<Value>(writingItemAt url: URL, options: WritingOptions, error: NSErrorPointer, _ body: (URL) -> Result<Value, Error>) -> Result<Value, Error>? {
        var result: Result<Value, Error>?
        coordinate(writingItemAt: url, options: options, error: error, byAccessor: { result = body($0) })
        return result
    }

    func coordinate<Value>(readingItemAt url: URL, options: ReadingOptions, error: NSErrorPointer, _ body: (URL) -> Result<Value, Error>) -> Result<Value, Error>? {
        var result: Result<Value, Error>?
        coordinate(readingItemAt: url, options: options, error: error, byAccessor: { result = body($0) })
        return result
    }
}
