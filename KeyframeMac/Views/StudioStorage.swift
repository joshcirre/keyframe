import AppKit
import KeyframeKit

/// Mac sandbox grants are scoped to two distinct folders. The first contains
/// editable records. The second contains iPad reports and outgoing packages.
/// Pairing data must always stay out of the iCloud distribution folder.
struct StudioStorage: Sendable {
    var root: URL?
    var cloud: URL?
    var local = Library.standard
    /// A grant can refer to the Keyframe folder or directly to its Library.
    /// Keep that decision fixed while the folder is in use.
    var directLibrary: Bool?
    private static let localKey = "KeyframeStudioLibrary"
    private static let cloudKey = "KeyframeStudioDelivery"

    struct Grant: Sendable {
        let location: StudioStorage
        let bookmark: Data?
    }

    private func scoped<T>(_ url: URL?, _ block: () throws -> T) rethrows -> T {
        let access = url?.startAccessingSecurityScopedResource() == true
        defer { if access { url?.stopAccessingSecurityScopedResource() } }
        return try block()
    }

    private func scoped<T>(_ url: URL?, _ block: () async throws -> T) async rethrows -> T {
        let access = url?.startAccessingSecurityScopedResource() == true
        defer { if access { url?.stopAccessingSecurityScopedResource() } }
        return try await block()
    }

    private var store: Library {
        guard let root else { return local }
        if directLibrary ?? Self.containsLibrary(root) { return Library(directory: root) }
        return Library(directory: root.appending(path: "Library", directoryHint: .isDirectory))
    }

    private static func containsLibrary(_ folder: URL) -> Bool {
        ["Songs","Setlists","Mac.json"].contains { FileManager.default.fileExists(atPath: folder.appending(path: $0).path) }
    }

    private var pairings: PairingStore {
        get throws {
            let library = store
            if library.directory == root {
                // The user granted the library itself, not its parent.
                let parent = local.directory.deletingLastPathComponent()
                try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)
                return PairingStore(file: parent.appending(path: "Studio-\(try library.macID()).json"))
            }
            return .standard(for: library)
        }
    }

    private var name: String { Host.current().localizedName ?? "Mac" }

    func open(_ url: URL, isCloud: Bool, remember: Bool = true) throws -> Grant {
        try scoped(url) {
            let fm = FileManager.default
            let files = try fm.contentsOfDirectory(atPath: url.path)
            var result = self
            if isCloud {
                guard !Self.containsLibrary(url), !files.contains("Library"),
                      files.contains("Devices") || files.contains("Macs") else {
                    throw LibraryError("In iCloud Drive, choose Keyframe. Open Mac setlists on the iPad first so its Devices folder appears.")
                }
                result.cloud = url
            } else {
                let nested = url.appending(path: "Library")
                let direct = Self.containsLibrary(url)
                // Opening an empty folder creates Library before there is a
                // first song. The user can quit here or receive an iPad report.
                let emptyLibrary = files.allSatisfy { $0.hasPrefix(".") || $0 == "Library" }
                    && (!files.contains("Library") || (try? fm.contentsOfDirectory(atPath: nested.path))?
                        .allSatisfy { $0.hasPrefix(".") || $0 == "Devices" } == true)
                guard !files.contains("Macs"), !files.contains("Sounds"),
                      direct || Self.containsLibrary(nested) || emptyLibrary else {
                    throw LibraryError("Choose the folder containing Songs and Setlists or an empty local folder for a new library.")
                }
                result.root = url
                result.directLibrary = direct
                _ = try result.store.studioLibrary()
            }
            let bookmark = remember ? try? url.bookmarkData(options: .withSecurityScope,
                includingResourceValuesForKeys: nil, relativeTo: nil) : nil
            return Grant(location: result, bookmark: bookmark)
        }
    }

    func restored(_ defaults: UserDefaults, isCloud: Bool) throws -> Grant? {
        guard let data = defaults.data(forKey: isCloud ? Self.cloudKey : Self.localKey) else { return nil }
        var stale = false
        let url = try URL(resolvingBookmarkData: data, options: [.withSecurityScope, .withoutUI],
                          relativeTo: nil, bookmarkDataIsStale: &stale)
        let grant = try open(url, isCloud: isCloud, remember: stale)
        return Grant(location: grant.location, bookmark: grant.bookmark ?? data)
    }

    static func remember(_ data: Data?, isCloud: Bool, in defaults: UserDefaults) {
        defaults.set(data, forKey: isCloud ? cloudKey : localKey)
    }

    func read() throws -> StudioLibrary { try scoped(root) { try store.studioLibrary() } }

    func save(_ draft: StudioDraft, baseline: StudioLibrary) throws -> StudioLibrary {
        try scoped(root) { try store.saveStudio(draft, comparedTo: baseline) }
    }

    struct Tablet: Identifiable, Equatable, Sendable {
        let id: UUID
        let name: String
    }

    struct Reports: Sendable {
        var devices: [DeviceInventory] = []
        var paired: [Tablet] = []
        var problem: String?
    }

    func reports() throws -> Reports {
        try scoped(root) {
            let library = store
            var output = Reports()
            do {
                let contents = try scoped(cloud) {
                    try library.updateStudioDevices(from: cloud.map(CloudFolder.init(directory:)))
                }
                output.devices = contents.items
                output.problem = contents.problems.first
            } catch {
                output.devices = try library.devices().items
                output.problem = error.localizedDescription
            }
            do {
                output.paired = try pairings.all().map { Tablet(id: $0.deviceID, name: $0.name) }
            } catch { output.problem = "Check nearby pairing. " + error.localizedDescription }
            return output
        }
    }

    func publish(_ library: StudioLibrary) throws {
        guard let cloud else { throw LibraryError("Choose the Keyframe folder in iCloud Drive first.") }
        try scoped(root) {
            try scoped(cloud) {
                try store.publishStudio(library, to: CloudFolder(directory: cloud), macName: name)
            }
        }
    }

    func send(_ library: StudioLibrary, to device: UUID) async throws {
        try await scoped(root) {
            let client = try NearbyClient(library: store, pairings: pairings, macName: name)
            try await client.sendStudio(library, to: device)
        }
    }

    func requestReport(from device: UUID) async throws {
        try await scoped(root) {
            let client = try NearbyClient(library: store, pairings: pairings, macName: name)
            try await client.requestReport(from: device)
        }
    }

    func requestProbe(_ probe: StudioProbe) async throws -> Data {
        try await scoped(root) {
            let client = try NearbyClient(library: store, pairings: pairings, macName: name)
            return try await client.requestProbe(probe)
        }
    }

    func requestSound(_ sound: NearbySoundRequest) async throws -> NearbySoundReply {
        try await scoped(root) {
            let client = try NearbyClient(library: store, pairings: pairings, macName: name)
            return try await client.requestSound(sound)
        }
    }

    func pair(_ code: String) async throws -> String {
        try await scoped(root) {
            let client = try NearbyClient(library: store, pairings: pairings, macName: name)
            return try await client.pair(code: PairingCode(code))
        }
    }
}
