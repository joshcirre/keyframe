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

    public init(setlistID: UUID, revision: String, receivedAt: Date, sessionName: String, problems: [String]? = nil) {
        self.setlistID = setlistID
        self.revision = revision
        self.receivedAt = receivedAt
        self.sessionName = sessionName
        self.problems = problems
    }
}

extension LibrarySetlist {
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

extension Library {
    private struct Mac: Codable {
        var formatVersion = libraryFormatVersion
        var id = UUID()
    }

    /// Identifies this library to an iPad. Made on first use.
    public func macID() throws -> UUID {
        let file = directory.appending(path: "Mac.json")
        if let data = try? Data(contentsOf: file) {
            let mac: Mac = try Self.decode(data)
            return mac.id
        }
        let mac = Mac()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        do {
            try Self.encode(mac).write(to: file, options: .withoutOverwriting)
            return mac.id
        } catch CocoaError.fileWriteFileExists {
            // Another process was first
            let mac: Mac = try Self.decode(Data(contentsOf: file))
            return mac.id
        }
    }

    /// Fails if any file cannot be read, so that an iPad never takes part of a library for all of it.
    public func package(macName: String) throws -> SetlistPackage {
        let songs = try songs(), setlists = try setlists()
        let problems = songs.problems + setlists.problems
        guard problems.isEmpty else {
            throw LibraryError("Some files cannot be read: \(problems.joined(separator: "; "))")
        }
        return SetlistPackage(macID: try macID(), macName: macName, songs: songs.items, setlists: setlists.items)
    }

    /// Keeps the newest report of each iPad, whichever way it came.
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

    private func write(_ item: some Encodable, to path: String) throws {
        let file = directory.appending(path: path)
        let data = try Library.encode(item)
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
                // Coordinating downloads the file first if it is only in iCloud
                let data = try coordinate { coordinator, error in
                    coordinator.coordinate(readingItemAt: file, options: [], error: error) { url in
                        Result { try Data(contentsOf: url) }
                    }
                }
                contents.items.append(try Library.decode(data))
            } catch {
                contents.problems.append("\(folder)/\(file.lastPathComponent): \(Library.describe(error))")
            }
        }
        return contents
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
