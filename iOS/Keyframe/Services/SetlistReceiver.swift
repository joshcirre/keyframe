import Foundation
import KeyframeKit

/// Saves setlists from a Mac as sessions. It never touches the open session or the audio.
@Observable
@MainActor
final class SetlistReceiver {

    enum Route: String, Codable {
        case cloud = "ICLOUD"
        case nearby = "NEARBY"
    }

    struct Received: Codable, Identifiable {
        var receipt: SetlistReceipt
        var sessionID: UUID
        /// Differs from the session's own date once the performer saved a change to it.
        var sessionModifiedAt: Date
        var problems: [String]
        var presetIDs: [UUID]
        /// Names of the channels that were heard, by id.
        var channelNames: [UUID: String]

        var id: UUID { sessionID }
    }

    private struct State: Codable {
        /// The last one for a setlist is its receipt. Earlier ones are sessions that were kept.
        var received: [Received] = []
        /// When each Mac sent the newest package seen here.
        var packageDates: [UUID: Date] = [:]
        var lastSync: Date?
        var lastRoute: Route?
    }

    /// Names of new sessions the performer has not been shown in the settings yet.
    var arrivals: [String] = []

    var lastSync: Date? { state.lastSync }
    var lastRoute: Route? { state.lastRoute }

    /// Newest first, without sessions that were deleted.
    var received: [Received] {
        let sessionIDs = Set(store.savedSessions.map(\.id))
        return state.received.reversed().filter { sessionIDs.contains($0.sessionID) }
    }

    /// What cannot be heard in each session as it is now. Set by `checkedReceipts`.
    private(set) var sessionProblems: [UUID: [String]] = [:]

    /// The receipts, with what is wrong with the sessions now.
    func checkedReceipts(plugins: [DeviceInventory.Plugin]) async -> [SetlistReceipt] {
        let work = latest.values.compactMap { received in session(of: received).map { (received, $0) } }
        let problems = try? await queue.run {
            let installed = Set(plugins.map(\.id))
            return Dictionary(uniqueKeysWithValues: work.map { received, session in
                (received.sessionID, SetlistConverter.problems(in: session, expected: received.channelNames, installed: installed))
            })
        }
        sessionProblems = problems ?? [:]
        let sessionIDs = latest.mapValues(\.sessionID)
        return receipts.map { receipt in
            var receipt = receipt
            let found = sessionIDs[receipt.setlistID].flatMap { sessionProblems[$0] } ?? []
            receipt.problems = (receipt.problems ?? []) + found
            return receipt
        }
    }

    /// As it is now, also if it is open and was not saved yet.
    private func session(of received: Received) -> Session? {
        guard let saved = store.savedSessions.first(where: { $0.id == received.sessionID }) else { return nil }
        return saved.id == store.currentSession.id ? store.currentSession : saved
    }

    /// With what the performer did to the sessions since they arrived.
    var receipts: [SetlistReceipt] {
        latest.values.map { received in
            var receipt = received.receipt
            if let session = session(of: received) {
                receipt.removedPresets = Set(received.presetIDs).subtracting(session.songs.map(\.id)).count
            } else {
                receipt.isDeleted = true
            }
            return receipt
        }
        .sorted { $0.receivedAt < $1.receivedAt }
    }

    private var latest: [UUID: Received] {
        Dictionary(state.received.map { ($0.receipt.setlistID, $0) }, uniquingKeysWith: { $1 })
    }

    private var state: State
    @ObservationIgnored private let store: SessionStore
    @ObservationIgnored private let directory: URL
    /// MIDI arrives on the main queue, so everything slow happens here.
    @ObservationIgnored private let queue = DispatchQueue(label: "com.keyframe.setlist-receiver", qos: .utility)
    @ObservationIgnored private var lastImport: Task<Void, Never>?

    private var stateFile: URL { directory.appending(path: "Received.json") }

    init(directory: URL, store: SessionStore) {
        self.directory = directory
        self.store = store
        let data = try? Data(contentsOf: directory.appending(path: "Received.json"))
        state = data.flatMap { try? JSONDecoder().decode(State.self, from: $0) } ?? State()
    }

    /// Packages are taken in one at a time. Throws if a setlist could not be saved.
    /// - Parameter plugins: Only called when there is something new.
    func receive(
        _ package: SetlistPackage,
        over route: Route,
        now: Date = Date(),
        plugins: @escaping @MainActor () async -> [DeviceInventory.Plugin]
    ) async throws {
        let previous = lastImport
        let work = Task {
            await previous?.value
            try await self.importSetlists(of: package, over: route, now: now, plugins: plugins)
        }
        lastImport = Task { _ = await work.result }
        try await work.value
    }

    private func importSetlists(
        of package: SetlistPackage,
        over route: Route,
        now: Date,
        plugins: @MainActor () async -> [DeviceInventory.Plugin]
    ) async throws {
        // iCloud can still have an older version of what already came from nearby
        guard package.sentAt >= state.packageDates[package.macID] ?? .distantPast else { return }

        // An incomplete one is tried again: the missing plugin may be installed now
        let known = latest.filter { $0.value.problems.isEmpty }.mapValues(\.receipt.revision)
        // One day extra, for a show that ends after midnight
        let firstDay = now.addingTimeInterval(-86400).formatted(Date.ISO8601FormatStyle(timeZone: .current).year().month().day())
        let changed = try await queue.run {
            try package.setlists
                .filter { ($0.date ?? firstDay) >= firstDay }
                .map { setlist in
                    // One that is too large is refused below, and takes long to go through
                    let isTooLarge = setlist.presetCount(songs: package.songs) > LibrarySetlist.maximumPresetCount
                    return (setlist: setlist, revision: isTooLarge ? "" : try setlist.revision(songs: package.songs))
                }
                .filter { known[$0.setlist.id] != $0.revision }
        }

        var failures: [String] = []
        if !changed.isEmpty {
            let plugins = await plugins()
            for (setlist, revision) in changed {
                do {
                    try await save(setlist, revision: revision, from: package, plugins: plugins, now: now)
                } catch {
                    failures.append("\"\(setlist.name)\" could not be saved: \(error.localizedDescription)")
                }
            }
        }

        // A Mac makes every date later than the one before, even if its clock is wrong
        state.packageDates[package.macID] = package.sentAt
        if failures.isEmpty {
            state.lastSync = now
            state.lastRoute = route
        }
        do {
            try await saveState()
        } catch {
            failures.append("The list of received setlists could not be saved: \(error.localizedDescription)")
        }
        guard failures.isEmpty else { throw LibraryError(failures.joined(separator: "\n")) }
    }

    private func save(
        _ setlist: LibrarySetlist,
        revision: String,
        from package: SetlistPackage,
        plugins: [DeviceInventory.Plugin],
        now: Date
    ) async throws {
        let template = store.currentSession
        let file = packageFile(setlistID: setlist.id, revision: revision)
        let (result, heard) = try await queue.run {
            try setlist.validate(songs: package.songs)
            // Chords, fades and notes are not in the session, so keep them for when they can be used
            let songIDs = Set(setlist.items.map(\.songID))
            var source = package
            source.setlists = [setlist]
            source.songs.removeAll { !songIDs.contains($0.id) }
            try Self.write(source, to: file)

            let result = SetlistConverter.convert(setlist, songs: package.songs, template: template, plugins: plugins)
            let heard = SetlistConverter.heardChannels(in: result.session).reduce(into: Set<UUID>()) { $0.formUnion($1.channelIDs) }
            return (result, heard)
        }

        // Nothing may wait between this choice and the import, or the performer could open the old session
        let previous = latest[setlist.id]
        if let previous, previous.receipt.revision == revision, previous.problems == result.problems { return }
        let replaced = previous.flatMap { previous in
            store.savedSessions.first {
                $0.id == previous.sessionID && $0.modifiedAt == previous.sessionModifiedAt && $0.id != store.currentSession.id
            }
        }
        let otherNames = store.savedSessions.filter { $0.id != replaced?.id }.map(\.name) + [store.currentSession.name]
        let session = Session(
            id: replaced?.id ?? UUID(),
            name: result.session.name.unique(among: otherNames),
            channels: result.session.channels,
            masterVolume: result.session.masterVolume,
            songs: result.session.songs,
            activeSongId: result.session.activeSongId,
            controlBindings: result.session.controlBindings ?? []
        )
        try await store.importSession(session)

        if let previous, replaced != nil {
            state.received.removeAll { $0.sessionID == previous.sessionID }
            let oldFile = packageFile(setlistID: setlist.id, revision: previous.receipt.revision)
            if oldFile != file { queue.async { try? FileManager.default.removeItem(at: oldFile) } }
        }
        state.received.append(Received(
            receipt: SetlistReceipt(setlistID: setlist.id, revision: revision, receivedAt: now, sessionName: session.name, problems: result.problems),
            sessionID: session.id,
            sessionModifiedAt: session.modifiedAt,
            problems: result.problems,
            presetIDs: session.songs.map(\.id),
            channelNames: Dictionary(uniqueKeysWithValues: session.channels.filter { heard.contains($0.id) }.map { ($0.id, $0.name) })
        ))
        arrivals.removeAll { $0 == session.name }
        arrivals.append(session.name)
        try await saveState()
    }

    // MARK: - Files

    private func packageFile(setlistID: UUID, revision: String) -> URL {
        directory.appending(path: "Packages/\(setlistID.uuidString)-\(revision).json")
    }

    private func saveState() async throws {
        let state = state, file = stateFile
        try await queue.run { try Self.write(state, to: file) }
    }

    nonisolated private static func write(_ item: some Encodable, to file: URL) throws {
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try JSONEncoder().encode(item).write(to: file, options: .atomic)
    }
}

extension DispatchQueue {
    /// For work that blocks, which the threads of Swift concurrency must not do.
    func run<Value>(_ work: @escaping () throws -> Value) async throws -> Value {
        try await withCheckedThrowingContinuation { continuation in
            async { continuation.resume(with: Result(catching: work)) }
        }
    }
}
