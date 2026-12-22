import Foundation
import KeyframeKit

/// Turns a setlist from a Mac into a session, with one preset for each section.
///
/// Fades, chords and notes cannot be played yet, so they are left out.
struct SetlistConverter {

    struct Result {
        var session: Session
        /// What will not work, in words for the performer.
        var problems: [String]
    }

    private struct AddedChannel: Hashable {
        let plugin: String
        /// Kept apart, or the performer's keys would also play the part of Bloom.
        let isForBloom: Bool
    }

    private let template: Session
    private let plugins: [DeviceInventory.Plugin]
    private var channels: [ChannelConfiguration]
    private var added: [AddedChannel: UUID] = [:]
    private var problems: [String] = []

    private init(template: Session, plugins: [DeviceInventory.Plugin]) {
        self.template = template
        self.plugins = plugins
        channels = template.channels
    }

    /// - Parameter template: Provides the channels with their sounds.
    static func convert(
        _ setlist: LibrarySetlist,
        songs: [LibrarySong],
        template: Session,
        plugins: [DeviceInventory.Plugin]
    ) -> Result {
        var converter = SetlistConverter(template: template, plugins: plugins)

        // All channels first, because every preset has to mute the ones that other songs add
        var parts: [(item: SetlistItem, song: LibrarySong, channelIDs: [String: UUID])] = []
        for item in setlist.items {
            guard let song = songs.first(where: { $0.id == item.songID }) else {
                converter.report("A song in the setlist is missing, so it was left out.")
                continue
            }
            parts.append((item, song, converter.mapElements(of: song)))
        }

        var presets: [PerformanceSong] = []
        for part in parts {
            presets += converter.presets(for: part.song, item: part.item, channelIDs: part.channelIDs)
        }
        for index in presets.indices { presets[index].order = index }

        let session = Session(
            name: name(for: setlist),
            channels: converter.channels,
            masterVolume: template.masterVolume,
            songs: presets,
            activeSongId: presets.first?.id,
            controlBindings: template.controlBindings ?? []
        )
        return Result(session: session, problems: converter.problems)
    }

    /// Such as "Sunday · Jan 3".
    static func name(for setlist: LibrarySetlist) -> String {
        guard let text = setlist.date,
              let date = try? Date.ISO8601FormatStyle(timeZone: .gmt).year().month().day().parse(text) else { return setlist.name }
        var style = Date.FormatStyle.dateTime.month(.abbreviated).day()
        style.timeZone = .gmt
        return "\(setlist.name) · \(date.formatted(style))"
    }

    private mutating func report(_ problem: String) {
        // A song can be in the setlist twice
        if !problems.contains(problem) { problems.append(problem) }
    }

    // MARK: - Channels

    /// The channel of each element, by element name.
    private mutating func mapElements(of song: LibrarySong) -> [String: UUID] {
        var channelIDs: [String: UUID] = [:]
        for element in song.elements ?? [] {
            guard let id = channel(for: element, in: song) else { continue }
            if let other = channelIDs.first(where: { $0.value == id })?.key {
                report("\"\(other)\" and \"\(element.name)\" in \(song.title) use the same channel. It plays at the louder of their levels.")
            }
            channelIDs[element.name] = id
        }
        return channelIDs
    }

    private mutating func channel(for element: KeyframeKit.Element, in song: LibrarySong) -> UUID? {
        let label = "\"\(element.name)\" in \(song.title)"

        if let name = element.channel {
            let matches = template.channels.filter { $0.name.caseInsensitiveCompare(name) == .orderedSame }
            if matches.count == 1 {
                let channel = matches[0]
                let plugins = ([channel.instrument].compactMap { $0 } + channel.effects).map(\.inventoryID)
                if let plugin = element.plugin, !plugins.contains(plugin) {
                    report("\(label) uses the channel \"\(name)\", which does not have the plugin \(plugin).")
                } else if channel.kind == .instrument && channel.instrument == nil {
                    report("\(label) uses the channel \"\(name)\", which has no instrument.")
                }
                return channel.id
            }
            report(matches.isEmpty
                ? "\(label) uses the channel \"\(name)\", which this iPad did not have."
                : "\(label) uses the channel \"\(name)\", but \(matches.count) channels have that name.")
        }

        guard let id = element.plugin else {
            if element.channel == nil { report("\(label) has no plugin or channel.") }
            return nil
        }
        let plugin = plugins.first { $0.id == id }
        if plugin == nil { report("\(label) needs the plugin \(id), which is not on this iPad.") }

        let hosts = template.channels.filter { $0.kind == .instrument && $0.instrument?.inventoryID == id }
        if hosts.count == 1 { return hosts[0].id }

        guard let plugin, let codes = DeviceInventory.Plugin.Codes(id: id) else { return nil }
        guard plugin.kind == .instrument else {
            report("\(label) uses \(plugin.name), which is not an instrument.")
            return nil
        }
        return addChannel(for: plugin, codes: codes, isForBloom: element.bloomPart != nil)
    }

    private mutating func addChannel(for plugin: DeviceInventory.Plugin, codes: DeviceInventory.Plugin.Codes, isForBloom: Bool) -> UUID {
        let key = AddedChannel(plugin: plugin.id, isForBloom: isForBloom)
        if let id = added[key] { return id }

        let channel = ChannelConfiguration(
            // A Mac finds channels by name
            name: plugin.name.unique(among: channels.map(\.name)),
            instrument: PluginConfiguration(
                name: plugin.name,
                manufacturerName: plugin.manufacturer,
                componentType: codes.type,
                componentSubType: codes.subtype,
                componentManufacturer: codes.manufacturer
            ),
            // Silent in every song that does not ask for it
            isMuted: true,
            midiSourceName: isForBloom ? "__none__" : nil
        )
        channels.append(channel)
        added[key] = channel.id
        return channel.id
    }

    // MARK: - Presets

    private mutating func presets(for song: LibrarySong, item: SetlistItem, channelIDs: [String: UUID]) -> [PerformanceSong] {
        var preset = PerformanceSong(name: song.title)

        if let key = item.key ?? song.key {
            preset.rootNote = key.pitchClass
            preset.scaleType = key.isMinor ? .minor : .major
            preset.transposeBaseNote = song.playedKey.map { Self.root(of: $0, asMinor: key.isMinor) } ?? key.pitchClass
            preset.transposeEnabled = preset.transposeBaseNote != preset.rootNote
        } else {
            // A preset needs a root note, but nothing may be moved to a key nobody chose
            preset.filterMode = .off
            report("\(song.title) has no key, so notes are played as they are.")
        }

        if let bpm = item.bpm ?? song.bpm {
            preset.bpm = Int(min(max(bpm, 20), 300).rounded())
        } else {
            report("\(song.title) has no tempo, so it keeps the tempo of the song before it.")
        }

        let sections = song.sections ?? []
        guard !sections.isEmpty else {
            preset.channelStates = channelStates(for: song, channelIDs: channelIDs, levels: nil)
            return [preset]
        }
        // Levels that nobody wrote down are not silence
        let hasLevels = sections.contains { $0.elements != nil }
        return sections.map { section in
            let levels = Dictionary((section.elements ?? []).map { ($0.element, $0.level) }, uniquingKeysWith: max)
            var copy = PerformanceSong(
                name: section.name,
                songName: song.title,
                rootNote: preset.rootNote,
                scaleType: preset.scaleType,
                filterMode: preset.filterMode,
                transposeEnabled: preset.transposeEnabled,
                transposeBaseNote: preset.transposeBaseNote,
                bpm: preset.bpm
            )
            copy.channelStates = channelStates(for: song, channelIDs: channelIDs, levels: hasLevels ? levels : nil)
            return copy
        }
    }

    /// Transposing cannot turn minor into major, so hands in Am for a song in Bb play in C.
    private static func root(of played: MusicalKey, asMinor isMinor: Bool) -> Int {
        guard played.isMinor != isMinor else { return played.pitchClass }
        return (played.pitchClass + (isMinor ? 9 : 3)) % 12
    }

    /// Covers every channel, because a channel that is left out keeps what the last preset did.
    /// - Parameter levels: By element name. Without it, elements sound at the channel's own level.
    private func channelStates(for song: LibrarySong, channelIDs: [String: UUID], levels: [String: Double]?) -> [ChannelPresetState] {
        let hasElements = !(song.elements ?? []).isEmpty
        return channels.map { channel in
            var state = ChannelPresetState(channelId: channel.id, volume: channel.volume, muted: channel.isMuted)
            let elements = channelIDs.filter { $0.value == channel.id }.keys
            if elements.isEmpty {
                // Audio inputs stay: a setlist that forgets the guitar must not silence it
                if hasElements && channel.kind == .instrument { state.muted = true }
            } else if let levels {
                let level = elements.compactMap { levels[$0] }.max()
                if let level { state.volume = Float(min(max(level, 0), 1)) }
                state.muted = level == nil
            } else {
                state.muted = false
            }
            return state
        }
    }
}

// MARK: - Checking

extension SetlistConverter {
    /// What cannot be heard in a received session as it is now. The performer may have changed it,
    /// or removed a plugin from the iPad, since it arrived.
    /// - Parameter expected: Names of the channels that were used when it arrived, by id.
    static func problems(in session: Session, expected: [UUID: String], installed: Set<String>) -> [String] {
        var problems: [String] = []
        let channelIDs = Set(session.channels.map(\.id))
        for (id, name) in expected.sorted(by: { $0.value < $1.value }) where !channelIDs.contains(id) {
            problems.append("The channel \"\(name)\" was removed.")
        }

        let heard = heardChannels(in: session)
        for channel in session.channels where channel.kind == .instrument && heard.contains(where: { $0.channelIDs.contains(channel.id) }) {
            if let instrument = channel.instrument {
                if !installed.contains(instrument.inventoryID) {
                    problems.append("The channel \"\(channel.name)\" needs \(instrument.name), which is not on this iPad.")
                }
            } else {
                problems.append("The channel \"\(channel.name)\" has no instrument.")
            }
            if channel.midiSourceName == "__none__" {
                problems.append("The channel \"\(channel.name)\" gets no notes, because its MIDI input is NONE.")
            }
        }
        for song in heard where song.channelIDs.isEmpty {
            problems.append("\(song.name) has no sound in any section.")
        }
        return problems
    }

    /// Channels that are on in at least one preset of each song.
    static func heardChannels(in session: Session) -> [(name: String, channelIDs: Set<UUID>)] {
        var songs: [(name: String, channelIDs: Set<UUID>)] = []
        for preset in session.songs {
            let states = Dictionary(preset.channelStates.map { ($0.channelId, $0) }, uniquingKeysWith: { $1 })
            let heard = session.channels.filter { channel in
                let state = states[channel.id]
                return !(state?.muted ?? channel.isMuted) && (state?.volume ?? channel.volume) > 0
            }.map(\.id)
            let name = preset.songName ?? preset.name
            if let index = songs.firstIndex(where: { $0.name == name }) {
                songs[index].channelIDs.formUnion(heard)
            } else {
                songs.append((name, Set(heard)))
            }
        }
        return songs
    }
}

extension PluginConfiguration {
    /// What a Mac calls this plugin.
    var inventoryID: String {
        DeviceInventory.Plugin.Codes(type: componentType, subtype: componentSubType, manufacturer: componentManufacturer).id
    }
}

extension String {
    /// Adds a number if the name is taken.
    func unique(among names: [String]) -> String {
        let candidates = sequence(first: 1) { $0 + 1 }.lazy.map { $0 == 1 ? self : "\(self) (\($0))" }
        return candidates.first { candidate in
            !names.contains { $0.caseInsensitiveCompare(candidate) == .orderedSame }
        } ?? self
    }
}
