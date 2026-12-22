import Foundation

/// Whether a setlist can be played on an iPad.
public struct Readiness: Codable, Equatable {
    public struct SongReport: Codable, Equatable {
        public var title: String
        /// These must be fixed before the song will work.
        public var problems: [String]
        /// The song works, but something may have been forgotten.
        public var warnings: [String]
    }

    public enum Delivery: String, Codable {
        case notReceived = "not received"
        case outdated = "has an older version"
        case upToDate = "up to date"
    }

    /// The iPad has the latest version, and every song will work.
    public var isReady: Bool
    /// Whether the iPad has this setlist.
    public var delivery: Delivery
    /// What to open on the iPad.
    public var sessionName: String?
    public var summary: String
    public var problems: [String]
    public var songs: [SongReport]

    public init(_ setlist: LibrarySetlist, songs: [LibrarySong], device: DeviceInventory?, now: Date = Date()) {
        var problems: [String] = []
        if setlist.items.isEmpty {
            problems.append("The setlist has no songs.")
        }
        if let device {
            let days = Int(now.timeIntervalSince(device.publishedAt) / 86400)
            if days >= 7 {
                problems.append("\(device.name) last sent its plugin list \(days) days ago. Open Keyframe on it.")
            }
        } else {
            problems.append("No iPad has sent its plugin list, so plugins and channels cannot be checked.")
        }

        let reports = setlist.items.map { item in
            guard let song = songs.first(where: { $0.id == item.songID }) else {
                return SongReport(title: "Missing song", problems: ["This song was deleted or cannot be read."], warnings: [])
            }
            return Self.check(song, item: item, device: device)
        }

        let ready = reports.filter(\.problems.isEmpty).count
        let receipt = device?.receipts?.first { $0.setlistID == setlist.id }
        if let receipt {
            delivery = receipt.revision == (try? setlist.revision(songs: songs)) ? .upToDate : .outdated
        } else {
            delivery = .notReceived
        }
        sessionName = receipt?.sessionName
        if delivery == .upToDate { problems += (receipt?.problems ?? []).map { "On the iPad: \($0)" } }
        self.problems = problems
        self.songs = reports
        isReady = problems.isEmpty && ready == reports.count && delivery == .upToDate
        summary = "\(ready) of \(reports.count) songs ready. iPad: \(delivery.rawValue)."
    }

    private static func check(_ song: LibrarySong, item: SetlistItem, device: DeviceInventory?) -> SongReport {
        var problems: [String] = []
        var warnings: [String] = []

        if item.key == nil && song.key == nil { problems.append("No key.") }
        if item.bpm == nil && song.bpm == nil { problems.append("No BPM.") }

        let elements = song.elements ?? []
        for element in elements {
            if element.plugin == nil && element.channel == nil {
                problems.append("\"\(element.name)\" has no plugin or channel.")
            }
            guard let device else { continue }
            if let plugin = element.plugin, !device.plugins.contains(where: { $0.id == plugin }) {
                problems.append("\"\(element.name)\" needs \(plugin), which is not on \(device.name).")
            }
            if let channel = element.channel {
                let matches = device.channels.filter { $0.name.caseInsensitiveCompare(channel) == .orderedSame }
                if matches.count != 1 {
                    let reason = matches.isEmpty ? "does not exist" : "is the name of \(matches.count) channels"
                    problems.append("\"\(element.name)\" uses the channel \"\(channel)\", which \(reason) on \(device.name).")
                }
            }
        }

        let sections = song.sections ?? []
        if sections.isEmpty { warnings.append("No sections.") }
        let hasBloom = elements.contains { $0.bloomPart != nil }
        for section in sections where hasBloom && (section.chords ?? []).isEmpty {
            warnings.append("Section \"\(section.name)\" has no chords for Bloom.")
        }
        let used = Set(sections.flatMap { ($0.elements ?? []).map(\.element) })
        for element in elements where !sections.isEmpty && !used.contains(element.name) {
            warnings.append("\"\(element.name)\" is not used in any section.")
        }
        return SongReport(title: song.title, problems: problems, warnings: warnings)
    }
}
