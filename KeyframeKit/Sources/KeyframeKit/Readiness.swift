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
        case deleted = "was deleted there"
    }

    /// The iPad has the latest version, and every song will work.
    public var isReady: Bool
    /// Whether the iPad has this setlist.
    public var delivery: Delivery
    /// What to open on the iPad.
    public var sessionName: String?
    public var summary: String
    public var problems: [String]
    /// It can be played, but something may not be as expected.
    public var warnings: [String]
    public var songs: [SongReport]

    public init(_ setlist: LibrarySetlist, songs: [LibrarySong], device: DeviceInventory?, now: Date = Date(),
                conciseWarnings: Bool = false) {
        var problems: [String] = []
        if setlist.items.isEmpty {
            problems.append("The setlist has no songs.")
        }
        if setlist.presetCount(songs: songs) > LibrarySetlist.maximumPresetCount {
            problems.append("The setlist has more than \(LibrarySetlist.maximumPresetCount) sections, so an iPad does not take it.")
        }
        if let device {
            let days = Int(now.timeIntervalSince(device.publishedAt) / 86400)
            if days >= 7 {
                problems.append("\(device.name) last sent its plugin list \(days) days ago. Open Keyframe on it.")
            }
        } else {
            problems.append("No iPad has sent its plugin list, so plugins and channels cannot be checked.")
        }

        let receipt = device?.receipts?.first { $0.setlistID == setlist.id }
        let hasArrived = receipt != nil && receipt?.isDeleted != true && receipt?.revision == (try? setlist.revision(songs: songs))
        let wanted = Set(setlist.items.map(\.songID))
        let hasBloom = songs.contains { wanted.contains($0.id) && $0.usesBloom }
        if setlist.guitar != nil && !hasBloom {
            problems.append("This guitar setup needs at least one Bloom part.")
        }
        if hasBloom, let device, !hasArrived {
            let inputs = device.channels.filter { $0.kind == .audioInput }
            if let name = setlist.guitar?.channel {
                if inputs.filter({ $0.name.caseInsensitiveCompare(name) == .orderedSame }).count != 1 {
                    problems.append("Choose one existing audio input for Bloom. Check the guitar channel \"\(name)\".")
                }
            } else if inputs.count > 1 {
                problems.append("Choose which audio input feeds Bloom in guitar.channel.")
            }
        }
        let reports = setlist.items.map { item in
            guard let song = songs.first(where: { $0.id == item.songID }) else {
                return SongReport(title: "Missing song", problems: ["This song was deleted or cannot be read."], warnings: [])
            }
            return Self.check(song, item: item, device: device, hasArrived: hasArrived, conciseWarnings: conciseWarnings)
        }

        let ready = reports.filter(\.problems.isEmpty).count
        if receipt?.isDeleted == true {
            delivery = .deleted
            problems.append("Its session was deleted on the iPad. To send it again, change something in the setlist, such as its notes.")
        } else if receipt != nil {
            delivery = hasArrived ? .upToDate : .outdated
        } else {
            delivery = .notReceived
        }
        sessionName = receipt?.sessionName
        if delivery == .upToDate { problems += (receipt?.problems ?? []).map { "On the iPad: \($0)" } }
        self.problems = problems
        if let count = receipt?.removedPresets, count > 0 {
            warnings = ["\(count) of its presets \(count == 1 ? "was" : "were") removed on the iPad since it arrived."]
        } else {
            warnings = []
        }
        self.songs = reports
        isReady = problems.isEmpty && ready == reports.count && delivery == .upToDate
        summary = "\(ready) of \(reports.count) songs ready. iPad: \(delivery.rawValue)."
    }

    private static func hasNoInstrument(_ channel: DeviceInventory.Channel, on device: DeviceInventory) -> Bool {
        guard channel.kind == .instrument else { return false }
        guard let first = channel.plugins.first else { return true }
        // Only effects
        return device.plugins.first { $0.id == first }?.kind == .effect
    }

    /// - Parameter hasArrived: The iPad has its own session for this version, and its receipt says
    ///   what is wrong with the channels there. The ones that are open now may be others.
    private static func check(_ song: LibrarySong, item: SetlistItem, device: DeviceInventory?, hasArrived: Bool,
                              conciseWarnings: Bool) -> SongReport {
        var problems: [String] = []
        var warnings: [String] = []

        if item.key == nil && song.key == nil { problems.append("No key.") }
        if item.bpm == nil && song.bpm == nil { problems.append("No BPM.") }

        if let device, song.usesSoundDesign && (device.soundDesignVersion ?? 0) < 1 {
            problems.append("Update Keyframe on the iPad for Bloom and patch recall, then open Mac setlists.")
        }
        if song.usesBloom, let device, !device.plugins.contains(where: { $0.id == GuitarSetup.bloomID && $0.kind == .effect }) {
            problems.append("Install the Bloom audio effect on \(device.name).")
        }
        let elements = song.elements ?? []
        for element in elements {
            if element.plugin == nil && element.channel == nil {
                problems.append("\"\(element.name)\" has no plugin or channel.")
            }
            guard let device else { continue }
            if let plugin = element.plugin, let kind = device.plugins.first(where: { $0.id == plugin })?.kind,
               element.channel == nil && kind != .instrument {
                problems.append("\"\(element.name)\" needs an instrument, not an effect or MIDI processor.")
            }
            if let patch = element.patch, patch.voice == nil, let plugin = element.plugin {
                if let scan = device.sounds?.first(where: { $0.plugin == plugin }), scan.separate != true, (scan.issue == nil || !scan.presets.isEmpty || !scan.parameters.isEmpty) {
                    do { try scan.validate(patch) }
                    catch { problems.append("\(element.name): \(error.localizedDescription)") }
                } else if !hasArrived {
                    warnings.append("Check \(element.name) on the iPad. The AU patch could not be verified from this inventory.")
                }
            }
            if let plugin = element.plugin, !device.plugins.contains(where: { $0.id == plugin }) {
                problems.append("\"\(element.name)\" needs \(plugin), which is not on \(device.name).")
            }
            if let channel = element.channel, !hasArrived {
                let matches = device.channels.filter { $0.name.caseInsensitiveCompare(channel) == .orderedSame }
                if matches.count != 1 {
                    let reason = matches.isEmpty ? "does not exist" : "is the name of \(matches.count) channels"
                    problems.append("\"\(element.name)\" uses the channel \"\(channel)\", which \(reason) on \(device.name).")
                } else if let plugin = element.plugin, !matches[0].plugins.contains(plugin) {
                    problems.append("\"\(element.name)\" uses the channel \"\(channel)\", but \(plugin) is not on that channel. Give only the plugin or only the channel.")
                } else if element.bloomPart != nil && matches[0].kind != .instrument {
                    problems.append("\(element.name) needs an instrument for Bloom to play.")
                } else if hasNoInstrument(matches[0], on: device) {
                    problems.append("\"\(element.name)\" uses the channel \"\(channel)\", which has no instrument on \(device.name).")
                }
            }
        }
        if let device, !elements.isEmpty {
            let silent = device.channels.filter { channel in
                channel.kind == .instrument && !elements.contains { element in
                    if let name = element.channel { return name.caseInsensitiveCompare(channel.name) == .orderedSame }
                    // With the plugin on several channels, the iPad adds a new one
                    return element.plugin != nil && element.plugin == channel.plugins.first
                        && device.channels.filter { $0.kind == .instrument && $0.plugins.first == element.plugin }.count == 1
                }
            }
            if !silent.isEmpty {
                let names = silent.map(\.name).joined(separator: ", ")
                warnings.append(conciseWarnings ? "Unused iPad channels stay muted · \(names)"
                    : "Silent in this song, because it has elements and none of them uses: \(names).")
            }
        }

        let sections = song.sections ?? []
        if sections.isEmpty, !conciseWarnings { warnings.append("No sections.") }
        let used = Set(sections.flatMap { ($0.elements ?? []).filter { $0.level > 0 }.map(\.element) })
        for element in elements where song.usesSectionMix && !used.contains(element.name) {
            warnings.append("\"\(element.name)\" is not heard in any section.")
        }
        return SongReport(title: song.title, problems: problems, warnings: warnings)
    }
}
