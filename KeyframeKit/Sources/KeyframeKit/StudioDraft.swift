import Foundation

/// One occurrence in the running order. Two visits to the same song may have
/// different keys, tempi and notes. The row ID is never sent to the iPad.
public struct StudioEntry: Equatable, Identifiable, Sendable {
    public let id = UUID()
    public var song: LibrarySong
    public var stageTitle: String?
    public var key: MusicalKey?
    public var bpm: Double?
    public var notes: String?

    public init(_ song: LibrarySong, item: SetlistItem? = nil) {
        self.song = song
        stageTitle = item?.stageTitle
        key = item?.key
        bpm = item?.bpm
        notes = item?.notes
    }

    public init(title: String) {
        self.init(LibrarySong(title: title))
    }

    public var title: String { stageTitle ?? song.title }
    public var soundingKey: MusicalKey? { key ?? song.key }
    public var tempo: Double? { bpm ?? song.bpm }
    public var item: SetlistItem {
        SetlistItem(songID: song.id, stageTitle: stageTitle, key: key, bpm: bpm, notes: notes)
    }

    public func copy() -> Self {
        var copy = StudioEntry(song, item: item)
        copy.song.id = UUID()
        return copy
    }
}

/// A working copy. Editing, switching songs and auditioning never publish a package.
public struct StudioDraft: Equatable, Identifiable, Sendable {
    public let id: UUID
    public var name: String
    public var date: String?
    public var notes: String?
    public var guitar: GuitarSetup?
    public var entries: [StudioEntry]

    public init(name: String, date: String? = nil, entries: [StudioEntry] = []) {
        id = UUID()
        self.name = name
        self.date = date
        self.entries = entries
    }

    public init(setlist: LibrarySetlist, songs: [LibrarySong]) throws {
        id = setlist.id
        name = setlist.name
        date = setlist.date
        notes = setlist.notes
        guitar = setlist.guitar
        let lookup = Dictionary(songs.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        entries = try setlist.items.enumerated().map { index, item in
            guard let song = lookup[item.songID] else {
                throw LibraryError("Song \(index + 1) is missing from the library. Restore it before opening this setlist.")
            }
            return StudioEntry(song, item: item)
        }
    }

    public var setlist: LibrarySetlist {
        LibrarySetlist(id: id, name: name, date: date, notes: notes, guitar: guitar, items: entries.map(\.item))
    }

    public var cueCount: Int { entries.reduce(0) { $0 + max(1, $1.song.sections?.count ?? 0) } }

    /// A different rig for the same service, independent even when the CLI later edits its songs.
    public func arrangement(named name: String) -> Self {
        var copy = StudioDraft(name: name, date: date, entries: entries.map { $0.copy() })
        copy.notes = notes
        copy.guitar = guitar
        return copy
    }

    public func validate() throws {
        let show = setlist
        try show.validate()
        guard cueCount <= LibrarySetlist.maximumPresetCount else {
            throw LibraryError("A setlist can have at most \(LibrarySetlist.maximumPresetCount) cues.")
        }
        for (index, entry) in entries.enumerated() {
            do { try entry.song.validate() }
            catch { throw LibraryError("Song \(index + 1) · \(entry.title) — \(error.localizedDescription)") }
        }
    }

    /// A draft may contain different edits to two occurrences of the same source song.
    /// Each needs its own check even before the new file IDs are assigned.
    public func check(on device: DeviceInventory?, now: Date = Date(), unsaved: Bool = false) -> Readiness {
        var inventory = device
        var copy = self
        if unsaved {
            inventory?.receipts?.removeAll { $0.setlistID == id }
            for i in copy.entries.indices { copy.entries[i].song.id = copy.entries[i].id }
        }
        return Readiness(copy.setlist, songs: copy.entries.map(\.song), device: inventory, now: now,
                         conciseWarnings: true)
    }
}

extension Element {
    public static func instrument(_ plugin: String, name: String, patch: SoundPatch? = nil) -> Self {
        Self(name: name, plugin: plugin, patch: patch)
    }

    public static func existingChannel(_ channel: String) -> Self {
        Self(name: channel, channel: channel)
    }

    public mutating func setPart(_ part: BloomPart?) {
        bloomPart = part
        if part == nil {
            bloomSlot = nil
            bloomVelocity = nil
            bloomStyle = nil
        } else if let style = bloomStyle, !availableStyles.contains(style) {
            bloomStyle = nil
        }
    }

    public var availableStyles: [BloomStyle] {
        switch bloomPart {
        case nil: []
        case .steel: [.simple]
        case .strings, .pad: BloomStyle.allCases
        default: BloomStyle.allCases.filter { $0 != .movingLine }
        }
    }
}

extension SongSection {
    public static func cue(_ name: String) -> Self { Self(name: name) }
}

extension LibrarySong {
    /// A show without explicit levels recalls each channel's own fader. Once
    /// any section has levels, omissions mean silence throughout the song.
    public var usesSectionMix: Bool { sections?.contains { $0.elements != nil } == true }

    public func level(_ name: String, in section: Int) -> Double? {
        guard let sections, sections.indices.contains(section) else { return nil }
        return sections[section].elements?.first { $0.element == name }?.level
    }

    public mutating func addSection(_ name: String, copying index: Int? = nil) {
        var cue = SongSection.cue(name)
        if let index, let sections, sections.indices.contains(index) {
            cue = sections[index]
            cue.name = name
        } else if usesSectionMix {
            cue.elements = []
        }
        sections = (sections ?? []) + [cue]
    }

    /// Give every existing part an explicit starting value before the first
    /// per-cue edit. Otherwise the iPad would mute every other cue.
    public mutating func startSectionMix(defaultLevel: Double = 0.7) {
        guard !usesSectionMix, let sections else { return }
        let levels = (elements ?? []).map { ElementLevel(element: $0.name, level: defaultLevel) }
        self.sections = sections.map { cue in
            var copy = cue
            copy.elements = levels
            return copy
        }
    }

    public mutating func setLevel(_ level: Double?, for name: String, in section: Int) {
        guard sections?.indices.contains(section) == true, elements?.contains(where: { $0.name == name }) == true else { return }
        startSectionMix()
        var levels = sections?[section].elements ?? []
        levels.removeAll { $0.element == name }
        if let level { levels.append(ElementLevel(element: name, level: max(0, min(1, level)))) }
        sections?[section].elements = levels
    }

    /// Dropping into a section affects that cue only. A song with no cues
    /// becomes a one-cue song, which also makes its level editable.
    @discardableResult
    public mutating func addLayer(_ layer: Element, in section: Int, level: Double = 0.7) throws -> String {
        var song = self
        if song.sections?.isEmpty != false { song.addSection("Full song") }
        guard song.sections?.indices.contains(section) == true else { throw LibraryError("Select a cue first.") }
        var layer = layer
        layer.name = layer.name.uniqueStudioName(among: (elements ?? []).map(\.name))
        song.startSectionMix()
        song.elements = (song.elements ?? []) + [layer]
        song.setLevel(level, for: layer.name, in: section)
        _ = try song.bloomSlots()
        try layer.patch?.validate(plugin: layer.plugin)
        self = song
        return layer.name
    }

    /// Names are the stable link from the section mixer to a layer.
    public mutating func renameLayer(_ name: String, to newName: String) throws {
        let clean = newName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let i = elements?.firstIndex(where: { $0.name == name }), name != clean else { return }
        guard !clean.isEmpty, elements?.contains(where: { $0.name == clean }) == false else {
            throw LibraryError("Choose a unique name for this layer.")
        }
        elements?[i].name = clean
        for s in sections?.indices ?? 0..<0 {
            if let j = sections?[s].elements?.firstIndex(where: { $0.element == name }) {
                sections?[s].elements?[j].element = clean
            }
        }
    }

    public mutating func removeLayer(_ name: String) {
        elements?.removeAll { $0.name == name }
        for s in sections?.indices ?? 0..<0 { sections?[s].elements?.removeAll { $0.element == name } }
    }
}

extension String {
    public func uniqueStudioName(among others: [String]) -> String {
        let base = trimmingCharacters(in: .whitespacesAndNewlines)
        let names = Set(others.map { $0.lowercased() })
        var result = base, count = 2
        while names.contains(result.lowercased()) {
            result = "\(base) \(count)"
            count += 1
        }
        return result
    }
}
