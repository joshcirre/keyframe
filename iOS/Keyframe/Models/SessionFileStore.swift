import Foundation

/// Stores every session as its own JSON file, so one damaged or oversized show cannot affect the rest.
///
/// Layout inside the base directory: `CurrentSession.json`, `Sessions/<id>.json`, the previous
/// version of each in `Backups/`, and anything that could not be read in `Recovery/`.
///
/// All file access runs on one serial queue, so writes land in the order they were requested.
final class SessionFileStore: @unchecked Sendable {

    enum Slot: Hashable, Sendable {
        case current
        case saved(UUID)

        fileprivate var fileName: String {
            switch self {
            case .current: return "CurrentSession.json"
            case .saved(let id): return "\(id.uuidString).json"
            }
        }
    }

    struct Contents {
        var current: Session?
        var saved: [Session] = []
        /// User-facing descriptions of anything that could not be read or migrated.
        var problems: [String] = []
    }

    static let legacyCurrentSessionKey = "currentSession"
    static let legacySavedSessionsKey = "savedSessions"

    let directory: URL

    private let queue = DispatchQueue(label: "com.keyframe.session-files", qos: .utility)
    private let fileManager = FileManager.default

    /// Unreadable files that could not be moved aside yet. They must not be written over.
    private var protectedFiles: Set<URL> = []

    init(directory: URL) {
        self.directory = directory
    }

    static var defaultDirectory: URL {
        URL.applicationSupportDirectory.appending(path: "KeyframeSessions", directoryHint: .isDirectory)
    }

    // MARK: - Locations

    private var savedDirectory: URL { directory.appending(path: "Sessions", directoryHint: .isDirectory) }
    private var backupDirectory: URL { directory.appending(path: "Backups", directoryHint: .isDirectory) }
    private var recoveryDirectory: URL { directory.appending(path: "Recovery", directoryHint: .isDirectory) }
    private var migrationMarker: URL { directory.appending(path: "MigratedFromUserDefaults") }

    private func fileURL(for slot: Slot) -> URL {
        switch slot {
        case .current: return directory.appending(path: slot.fileName)
        case .saved: return savedDirectory.appending(path: slot.fileName)
        }
    }

    private func backupURL(for slot: Slot) -> URL {
        backupDirectory.appending(path: slot.fileName)
    }

    private func exists(_ url: URL) -> Bool {
        fileManager.fileExists(atPath: url.path)
    }

    // MARK: - Loading

    func load(migratingFrom defaults: UserDefaults?) -> Contents {
        queue.sync {
            // Migrated sessions are also kept in memory, in case the disk is too full to hold them.
            let migrated = defaults.map(migrateIfNeeded) ?? Contents()
            var contents = Contents(problems: migrated.problems)

            contents.current = read(.current, problems: &contents.problems) ?? migrated.current

            for id in storedSessionIDs() {
                if let session = read(.saved(id), problems: &contents.problems) {
                    contents.saved.append(session)
                }
            }
            let loadedIDs = Set(contents.saved.map(\.id))
            contents.saved += migrated.saved.filter { !loadedIDs.contains($0.id) }
            contents.saved.sort { ($0.createdAt, $0.name) < ($1.createdAt, $1.name) }
            return contents
        }
    }

    private func storedSessionIDs() -> Set<UUID> {
        let files = [savedDirectory, backupDirectory].flatMap {
            (try? fileManager.contentsOfDirectory(at: $0, includingPropertiesForKeys: nil)) ?? []
        }
        return Set(files.filter { $0.pathExtension == "json" }.compactMap {
            UUID(uuidString: $0.deletingPathExtension().lastPathComponent)
        })
    }

    private func read(_ slot: Slot, problems: inout [String]) -> Session? {
        let file = fileURL(for: slot)
        let backup = backupURL(for: slot)
        let fileExists = exists(file)

        if fileExists, let session = decode(file) {
            return session
        }

        guard fileExists || exists(backup) else { return nil }
        let label = displayName(for: slot, files: [file, backup])

        if fileExists {
            setAside(file)
        }

        guard exists(backup) else {
            problems.append("\(label) could not be read. The unreadable data was kept.")
            return nil
        }

        guard let session = decode(backup) else {
            setAside(backup, prefix: "Backup-")
            problems.append("\(label) and its backup could not be read. The unreadable data was kept.")
            return nil
        }

        // Does nothing if the unreadable file is still in place.
        try? fileManager.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? fileManager.copyItem(at: backup, to: file)
        problems.append("\(label) could not be read, so the previous version was restored.")
        return session
    }

    private func decode(_ url: URL) -> Session? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        return try? JSONDecoder().decode(Session.self, from: data)
    }

    private func displayName(for slot: Slot, files: [URL]) -> String {
        if slot == .current { return "The current session" }
        for file in files {
            if let data = try? Data(contentsOf: file),
               let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
               let name = object["name"] as? String {
                return "Saved session \"\(name)\""
            }
        }
        return "A saved session"
    }

    // MARK: - Recovery

    private func recoveryURL(named name: String) -> URL {
        let stamp = Int(Date().timeIntervalSince1970)
        return recoveryDirectory.appending(path: "\(stamp)-\(UUID().uuidString.prefix(8))-\(name)")
    }

    private func setAside(_ url: URL, prefix: String = "") {
        do {
            try moveToRecovery(url, prefix: prefix)
        } catch {
            protectedFiles.insert(url)
            print("SessionFileStore: Could not move \(url.lastPathComponent) aside: \(error)")
        }
    }

    private func moveToRecovery(_ url: URL, prefix: String = "") throws {
        try fileManager.createDirectory(at: recoveryDirectory, withIntermediateDirectories: true)
        try fileManager.moveItem(at: url, to: recoveryURL(named: prefix + url.lastPathComponent))
    }

    /// Keep data that is about to be replaced and that nothing here can read.
    func keepForRecovery(_ data: Data, named name: String, completion: @escaping @Sendable (Error?) -> Void) {
        queue.async { [self] in
            do {
                try writeToRecovery(data, named: name)
                completion(nil)
            } catch {
                completion(error)
            }
        }
    }

    private func writeToRecovery(_ data: Data, named name: String) throws {
        try fileManager.createDirectory(at: recoveryDirectory, withIntermediateDirectories: true)
        try data.write(to: recoveryURL(named: name), options: .atomic)
    }

    /// Throws rather than letting a write destroy an unreadable file that is still in place.
    private func releaseProtection(of url: URL) throws {
        guard protectedFiles.contains(url) else { return }
        if exists(url) {
            try moveToRecovery(url)
        }
        protectedFiles.remove(url)
    }

    // MARK: - Writing

    func save(_ session: Session, to slot: Slot, completion: @escaping @Sendable (Error?) -> Void) {
        queue.async { [self] in
            do {
                try write(session, to: slot)
                completion(nil)
            } catch {
                print("SessionFileStore: Could not save \(slot.fileName): \(error)")
                completion(error)
            }
        }
    }

    func deleteSavedSession(id: UUID) {
        queue.async { [self] in
            // Backup first: a backup without its file would bring the session back on next launch.
            try? fileManager.removeItem(at: backupURL(for: .saved(id)))
            try? fileManager.removeItem(at: fileURL(for: .saved(id)))
        }
    }

    func waitForPendingWrites() {
        queue.sync {}
    }

    func afterPendingWrites(_ completion: @escaping @Sendable () -> Void) {
        queue.async(execute: completion)
    }

    private func write(_ session: Session, to slot: Slot) throws {
        let data = try JSONEncoder().encode(session)
        let file = fileURL(for: slot)
        let backup = backupURL(for: slot)

        try releaseProtection(of: file)
        try releaseProtection(of: backup)
        try fileManager.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)

        if exists(file) {
            try fileManager.createDirectory(at: backupDirectory, withIntermediateDirectories: true)
            // Copy, then rename, so there is a complete backup at every moment.
            let temporary = backup.appendingPathExtension("tmp")
            try? fileManager.removeItem(at: temporary)
            try fileManager.copyItem(at: file, to: temporary)
            guard rename(temporary.path, backup.path) == 0 else {
                throw CocoaError(.fileWriteUnknown)
            }
        }

        try data.write(to: file, options: .atomic)
    }

    // MARK: - Migration from UserDefaults

    /// Lets one bad element fail without failing the array around it.
    private struct Lenient: Decodable {
        let session: Session?

        init(from decoder: Decoder) throws {
            session = try? Session(from: decoder)
        }
    }

    /// The old keys are left in place, so going back to an earlier version still works.
    private func migrateIfNeeded(from defaults: UserDefaults) -> Contents {
        var migrated = Contents()
        guard !exists(migrationMarker) else { return migrated }
        var succeeded = true

        func preserve(_ data: Data, named name: String) {
            do {
                try writeToRecovery(data, named: name)
            } catch {
                succeeded = false
            }
        }

        func store(_ session: Session, in slot: Slot) {
            // A file that already exists is newer than UserDefaults.
            guard !exists(fileURL(for: slot)) else { return }
            do {
                try write(session, to: slot)
            } catch {
                succeeded = false
            }
        }

        if let data = defaults.data(forKey: Self.legacyCurrentSessionKey) {
            if let session = try? JSONDecoder().decode(Session.self, from: data) {
                migrated.current = session
                store(session, in: .current)
            } else {
                preserve(data, named: "UserDefaults-currentSession.json")
                migrated.problems.append("The current session from the previous version could not be read. The unreadable data was kept.")
            }
        }

        if let data = defaults.data(forKey: Self.legacySavedSessionsKey) {
            let elements = try? JSONDecoder().decode([Lenient].self, from: data)
            var seenIDs: Set<UUID> = []

            for session in (elements ?? []).compactMap(\.session) {
                // Files are named by ID, so a repeated ID needs a new one to survive.
                let unique = seenIDs.contains(session.id) ? session.withNewID() : session
                seenIDs.insert(unique.id)
                migrated.saved.append(unique)
                store(unique, in: .saved(unique.id))
            }

            let unreadable = elements.map { list in list.filter { $0.session == nil }.count }
            if unreadable != 0 {
                preserve(data, named: "UserDefaults-savedSessions.json")
                let subject = unreadable.map { $0 == 1 ? "1 saved session" : "\($0) saved sessions" } ?? "The saved sessions"
                migrated.problems.append("\(subject) from the previous version could not be read. The unreadable data was kept.")
            }
        }

        if succeeded {
            do {
                try fileManager.createDirectory(at: directory, withIntermediateDirectories: true)
                try Data().write(to: migrationMarker)
            } catch {
                succeeded = false
            }
        }
        if !succeeded {
            print("SessionFileStore: Migration was incomplete and will be tried again on next launch")
        }
        return migrated
    }
}

private extension Session {
    func withNewID() -> Session {
        var copy = Session(
            name: name,
            channels: channels,
            masterVolume: masterVolume,
            songs: songs,
            activeSongId: activeSongId,
            controlBindings: controlBindings ?? []
        )
        copy.createdAt = createdAt
        copy.modifiedAt = modifiedAt
        return copy
    }
}
