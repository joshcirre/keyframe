import Foundation

/// The records that were actually opened. They are also the comparison point
/// for a later save, since the CLI and the MCP server share this library.
public struct StudioLibrary: Sendable, Equatable {
    public let setlists: [LibrarySetlist]
    public let songs: [LibrarySong]

    public init(setlists: [LibrarySetlist] = [], songs: [LibrarySong] = []) {
        self.setlists = setlists
        self.songs = songs
    }

    public func open(_ id: UUID) throws -> StudioDraft {
        guard let set = setlists.first(where: { $0.id == id }) else {
            throw LibraryError("This setlist is no longer in the library. Reload the library.")
        }
        return try StudioDraft(setlist: set, songs: songs)
    }

    private func matching(_ title: String, _ other: String) -> Bool {
        title.compare(other, options: [.caseInsensitive, .diacriticInsensitive]) == .orderedSame
    }

    /// A song shared with another set or repeated in this set is forked on
    /// edit. Overrides on the setlist item never require a copy of the song.
    fileprivate func changes(to draft: StudioDraft, since baseline: StudioLibrary) throws -> (LibrarySetlist, [LibrarySong]) {
        try draft.validate()
        let conflict = LibraryError("This setlist or one of its songs changed in another app. Save a new arrangement or reload the library.")
        let original = baseline.setlists.first { $0.id == draft.id }
        guard original == setlists.first(where: { $0.id == draft.id }) else { throw conflict }
        guard !setlists.contains(where: { $0.id != draft.id && matching($0.name, draft.name) && $0.date == draft.date }) else {
            throw LibraryError("Another setlist has this name and date. Give the arrangement its own name.")
        }
        var set = draft.setlist
        let otherShows = Set(setlists.filter { $0.id != draft.id }.flatMap { $0.items.map(\.songID) })
        let counts = Dictionary(grouping: draft.entries, by: \.song.id).mapValues(\.count)
        let previous = Dictionary(baseline.songs.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let current = Dictionary(songs.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        var writes: [LibrarySong] = []
        for (index, entry) in draft.entries.enumerated() {
            var song = entry.song
            let old = previous[song.id]
            guard current[song.id] == old else { throw conflict }
            if song == old { continue }
            if otherShows.contains(song.id) || (counts[song.id] ?? 0) > 1 {
                song.id = UUID()
                set.items[index].songID = song.id
            }
            let others = (songs + writes).filter { $0.id != song.id && matching($0.artist ?? "", song.artist ?? "") }
            if others.contains(where: { matching($0.title, song.title) }) {
                // Keep the name on the performer's pad, even if the library
                // needs a different title for command-line lookup.
                let title = song.title
                set.items[index].stageTitle = entry.stageTitle ?? title
                song.title = "\(title) · \(draft.name)".uniqueStudioName(among: others.map(\.title))
            }
            song.modifiedAt = Date().after(old?.modifiedAt)
            writes.append(song)
        }
        set.modifiedAt = Date().after(original?.modifiedAt)
        return (set, writes)
    }
}

extension Library {
    private func readStudio() throws -> StudioLibrary {
        let sets = try setlists(), songs = try songs()
        if let problem = (sets.problems + songs.problems).first {
            throw LibraryError("Couldn’t open the full library. \(problem)")
        }
        guard Set(sets.items.map(\.id)).count == sets.items.count, Set(songs.items.map(\.id)).count == songs.items.count else {
            throw LibraryError("Two files have the same ID. Resolve the duplicate in the library folder.")
        }
        return StudioLibrary(setlists: sets.items, songs: songs.items)
    }

    public func studioLibrary() throws -> StudioLibrary {
        try locked { try readStudio() }
    }

    /// Hold the same lock as the tools. Validate and encode everything before
    /// replacing any records. The setlist is written last. Preserve original
    /// bytes if a later write fails. Read back the on-disk timestamp precision.
    public func saveStudio(_ draft: StudioDraft, comparedTo baseline: StudioLibrary) throws -> StudioLibrary {
        try saveStudio(draft, comparedTo: baseline) { try $0.write(to: $1, options: .atomic) }
    }

    func saveStudio(_ draft: StudioDraft, comparedTo baseline: StudioLibrary,
                    writeFile: (Data, URL) throws -> Void) throws -> StudioLibrary {
        try locked {
            let current = try readStudio()
            let (set, edits) = try current.changes(to: draft, since: baseline)
            var files = try edits.map { (directory.appending(path: "Songs/\($0.id.uuidString).json"), try Self.encode($0)) }
            files.append((directory.appending(path: "Setlists/\(set.id.uuidString).json"), try Self.encode(set)))
            let fm = FileManager.default
            var undo: [(URL, Data?)] = []
            do {
                for (file, data) in files {
                    try fm.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
                    let original = fm.fileExists(atPath: file.path) ? try Data(contentsOf: file) : nil
                    try writeFile(data, file)
                    undo.append((file, original))
                }
                return try readStudio()
            } catch {
                var failures: [String] = []
                for (file, bytes) in undo.reversed() {
                    do {
                        if let bytes { try bytes.write(to: file, options: .atomic) }
                        else { try fm.removeItem(at: file) }
                    } catch { failures.append(file.lastPathComponent) }
                }
                if !failures.isEmpty {
                    throw LibraryError("Save failed. Check these library files before continuing: " + failures.joined(separator: ", "))
                }
                throw error
            }
        }
    }

    /// No network I/O on Save. Only a deliberate send publishes the library.
    /// The receiver expects the complete set of shows from this Mac.
    public func publishStudio(_ baseline: StudioLibrary, to cloud: CloudFolder, macName: String) throws {
        try locked {
            try verifyStudio(baseline)
            let package = try package(macName: macName)
            guard try Self.encode(package).count <= maximumMessageSize else {
                throw LibraryError("The library is too large for the iPad. Reduce it before sending.")
            }
            try cloud.send(package)
        }
    }

    func verifyStudio(_ baseline: StudioLibrary) throws {
        let live = try readStudio()
        guard live == baseline else {
            throw LibraryError("The library changed since you opened it. Reload before sending.")
        }
        guard !live.setlists.isEmpty else { throw LibraryError("Save a setlist before sending.") }
        let ids = Set(live.songs.map(\.id))
        for set in live.setlists {
            try set.validate(songs: live.songs)
            guard set.items.allSatisfy({ ids.contains($0.songID) }) else {
                throw LibraryError("“\(set.name)” is missing a song. Restore it before sending the library.")
            }
        }
    }

    public func updateStudioDevices(from cloud: CloudFolder?) throws -> Contents<DeviceInventory> {
        let reports = try cloud?.devices()
        return try locked {
            for report in reports?.items ?? [] { try receive(report) }
            var contents = try devices()
            contents.problems += reports?.problems ?? []
            return contents
        }
    }
}

extension LibrarySetlist {
    /// Match the iPad receiver's one-day allowance for sets ending after midnight.
    public func isPastForImport(now: Date = Date(), timeZone: TimeZone = .current) -> Bool {
        guard let date else { return false }
        return date < now.addingTimeInterval(-86400).formatted(Date.ISO8601FormatStyle(timeZone: timeZone).year().month().day())
    }
}
