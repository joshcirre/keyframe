import AudioToolbox
@testable import KeyframeKit
import XCTest

final class SetlistConverterTests: XCTestCase {
    private typealias Plugin = DeviceInventory.Plugin

    private let pad = Plugin(id: "aumu/pad1/Test", name: "Dreamy Pad", manufacturer: "Test", kind: .instrument)
    private let reverb = Plugin(id: "aufx/rvb1/Test", name: "Big Hall", manufacturer: "Test", kind: .effect)

    private let keys = ChannelConfiguration(
        name: "Keys", instrument: .hosting("aumu/keys/Test"), volume: 0.6, midiSourceName: "Keystation"
    )
    private let strings = ChannelConfiguration(name: "Strings", instrument: .hosting("aumu/str1/Test"), volume: 0.5, isMuted: true)
    private let guitar = ChannelConfiguration(kind: .audioInput, name: "Guitar", volume: 0.7)
    private let quietMic = ChannelConfiguration(kind: .audioInput, name: "Mic", volume: 0.4, isMuted: true)

    private var template: Session {
        Session(name: "Now", channels: [keys, strings, guitar, quietMic], masterVolume: 0.8, songs: [PerformanceSong(name: "Old")])
    }

    // MARK: - Helpers

    private func convert(
        _ songs: [LibrarySong],
        items: [SetlistItem]? = nil,
        date: String? = nil,
        template: Session? = nil
    ) -> SetlistConverter.Result {
        SetlistConverter.convert(
            LibrarySetlist(name: "Sunday", date: date, items: items ?? songs.map { SetlistItem(songID: $0.id) }),
            songs: songs, template: template ?? self.template, plugins: [pad, reverb]
        )
    }

    private func song(_ title: String = "Song", key: String? = "G", played: String? = nil, bpm: Double? = 72,
                      elements: [KeyframeKit.Element]? = nil, sections: [SongSection]? = nil) throws -> LibrarySong {
        LibrarySong(title: title, key: try key.map(MusicalKey.init), playedKey: try played.map(MusicalKey.init),
                    bpm: bpm, elements: elements, sections: sections)
    }

    private func section(_ name: String, _ levels: [String: Double]?) -> SongSection {
        SongSection(name: name, elements: levels?.map { ElementLevel(element: $0.key, level: $0.value) })
    }

    private func state(_ channel: ChannelConfiguration, in song: PerformanceSong) throws -> ChannelPresetState {
        try XCTUnwrap(song.channelStates.first { $0.channelId == channel.id })
    }

    private func assertState(_ channel: ChannelConfiguration, in song: PerformanceSong, volume: Float, muted: Bool, line: UInt = #line) throws {
        let state = try state(channel, in: song)
        XCTAssertEqual(try XCTUnwrap(state.volume), volume, accuracy: 0.001, "volume of \(channel.name)", line: line)
        XCTAssertEqual(state.muted, muted, "mute of \(channel.name)", line: line)
    }

    // MARK: - Structure

    func testEverySectionBecomesAPresetInOrder() throws {
        let first = try song("One", sections: [section("Verse", nil), section("Chorus", nil)])
        let second = try song("Two")
        let session = convert([first, second], date: "2027-01-03").session

        XCTAssertEqual(session.songs.map(\.name), ["Verse", "Chorus", "Two"])
        XCTAssertEqual(session.songs.map(\.songName), ["One", "One", nil])
        XCTAssertEqual(session.songs.map(\.order), [0, 1, 2])
        XCTAssertEqual(session.activeSongId, session.songs[0].id)
        XCTAssertEqual(session.channels, template.channels)
        XCTAssertEqual(session.masterVolume, 0.8)
        XCTAssertTrue(session.name.hasPrefix("Sunday · ") && session.name.contains("3"), session.name)
        XCTAssertNotEqual(session.id, template.id)
    }

    func testSwitchboardKeepsChartsAndConsecutiveRepeatOccurrences() throws {
        var part = section("Intro", nil)
        part.chords = try [Chord("G"), Chord("D/F#")]
        part.bars = 4
        part.fadeSeconds = 1.5
        var first = try song("One", sections: [part, section("Ending", nil)])
        first.timeSignature = "3/4"
        let repeatItem = SetlistItem(songID: first.id, key: try MusicalKey("A"))
        let session = convert([first], items: [repeatItem, repeatItem]).session
        let saved = try JSONDecoder().decode(Session.self, from: JSONEncoder().encode(session))
        XCTAssertEqual(saved.songs, session.songs)
        let chart = try XCTUnwrap(saved.songs[0].chart)
        XCTAssertEqual(chart.meter, "3/4")
        XCTAssertEqual(chart.bars, 4)
        XCTAssertEqual(chart.fade, 1.5)
        XCTAssertEqual(chart.symbols(in: saved.songs[0].rootNote), ["A", "E/G#"])
        XCTAssertEqual(chart.occurrence, saved.songs[1].chart?.occurrence)
        XCTAssertNotEqual(chart.occurrence, saved.songs[2].chart?.occurrence)
        let index = SetupOrder(songs: saved.songs, focusedID: saved.songs[3].id, activeID: saved.activeSongId)
        XCTAssertEqual(index.rows.map(\.indices), [0..<2, 2..<4])
        XCTAssertEqual(index.focused, 3)
        XCTAssertEqual(index.row, 1)
        var variant = saved.songs[0]
        variant.chart = nil
        XCTAssertFalse(variant.needsRecall(after: saved.songs[0]))
    }

    func testSwitchboardSupportsOldSessionsAndUsesPedalOrder() throws {
        let songs = [PerformanceSong(name: "Part A", songName: "Song"),
                     PerformanceSong(name: "Part B", songName: "Song"),
                     PerformanceSong(name: "Cue"), PerformanceSong(name: "End", songName: "Song")]
        let data = try JSONEncoder().encode(songs)
        XCTAssertFalse(String(decoding: data, as: UTF8.self).contains("\"chart\""))
        let saved = try JSONDecoder().decode([PerformanceSong].self, from: data)
        XCTAssertTrue(saved.allSatisfy { $0.chart == nil })
        let index = SetupOrder(songs: saved, focusedID: UUID(), activeID: saved[1].id)
        XCTAssertEqual(index.rows.map(\.indices), [0..<2, 2..<3, 3..<4])
        XCTAssertEqual(index.rows.map(\.title), ["Song", "Cue", "Song"])
        XCTAssertEqual(index.focused, 1)
        XCTAssertEqual(index.row, 0)
        XCTAssertEqual(SetupOrder(songs: [], focusedID: UUID(), activeID: nil).rows, [])
        XCTAssertNil(SetupOrder(songs: [], focusedID: nil, activeID: UUID()).focused)
        XCTAssertEqual(SetupOrder(songs: saved, focusedID: nil, activeID: nil).focused, 0)
    }

    func testGridDistinguishesUnchangedSilentAndMutedChannels() throws {
        let dry = ChannelPresetState(channelId: guitar.id)
        var instrument = ChannelPresetState(channelId: keys.id, volume: 0.5, pan: 0.25, muted: false, effectBypasses: [true])
        XCTAssertFalse(dry.recallsSettings)
        XCTAssertTrue(instrument.recallsSettings)
        XCTAssertTrue(ChannelPresetState(channelId: keys.id, pan: 0).recallsSettings)
        XCTAssertTrue(ChannelPresetState(channelId: keys.id, muted: false).recallsSettings)
        XCTAssertTrue(ChannelPresetState(channelId: keys.id, effectBypasses: [false]).recallsSettings)
        var preset = PerformanceSong(name: "Verse", channelStates: [dry, instrument])
        XCTAssertEqual(preset.mixValue(for: strings.id), .unchanged)
        XCTAssertEqual(preset.mixValue(for: guitar.id), .unchanged)
        XCTAssertEqual(preset.mixValue(for: keys.id), .level(0.5))
        instrument.volume = 0
        preset.setMixState(instrument, for: keys.id)
        XCTAssertEqual(preset.mixValue(for: keys.id), .level(0))
        instrument.muted = true
        preset.setMixState(instrument, for: keys.id)
        XCTAssertEqual(preset.mixValue(for: keys.id), .off)
        XCTAssertEqual(preset.channelStates, [dry, instrument])
        preset.setMixState(instrument, for: guitar.id)
        XCTAssertEqual(preset.channelStates, [dry, instrument])
        preset.setMixState(nil, for: keys.id)
        XCTAssertEqual(preset.channelStates, [dry])
        preset.setMixState(instrument, for: keys.id)
        XCTAssertEqual(preset.channelStates, [dry, instrument])
    }

    func testMissingSongIsReported() throws {
        let result = convert([try song()], items: [SetlistItem(songID: UUID())])
        XCTAssertEqual(result.session.songs, [])
        XCTAssertEqual(result.problems.count, 1)
    }

    // MARK: - Levels

    func testLevelsAndMutes() throws {
        let song = try song(
            elements: [Element(name: "Piano", channel: "KEYS"), Element(name: "Bed", channel: "strings")],
            sections: [section("Verse", ["Piano": 0.25]), section("Chorus", ["Piano": 1, "Bed": 0.9]), section("End", nil)]
        )
        let result = convert([song])
        let (verse, chorus, end) = (result.session.songs[0], result.session.songs[1], result.session.songs[2])

        XCTAssertEqual(result.problems, [])
        try assertState(keys, in: verse, volume: 0.25, muted: false)
        try assertState(strings, in: verse, volume: 0.5, muted: true)
        try assertState(keys, in: chorus, volume: 1, muted: false)
        try assertState(strings, in: chorus, volume: 0.9, muted: false)
        XCTAssertEqual(try state(keys, in: end).muted, true)
        XCTAssertEqual(try state(strings, in: end).muted, true)
        // Never named, so they stay as they are
        for preset in result.session.songs {
            try assertState(guitar, in: preset, volume: 0.7, muted: false)
            try assertState(quietMic, in: preset, volume: 0.4, muted: true)
        }
    }

    func testSongWithoutElementsKeepsTheTemplate() throws {
        let preset = convert([try song()]).session.songs[0]
        try assertState(keys, in: preset, volume: 0.6, muted: false)
        try assertState(strings, in: preset, volume: 0.5, muted: true)
    }

    func testElementsWithoutAnyLevelsSound() throws {
        let elements = [Element(name: "Bed", channel: "Strings")]
        for sections in [nil, [section("Verse", nil)]] {
            let preset = convert([try song(elements: elements, sections: sections)]).session.songs[0]
            try assertState(strings, in: preset, volume: 0.5, muted: false)
            XCTAssertEqual(try state(keys, in: preset).muted, true)
        }
    }

    func testNothingLeaksBetweenPresets() throws {
        let plain = try song("Plain")
        let padded = try song("Padded", elements: [Element(name: "Pad", plugin: pad.id)], sections: [section("Verse", ["Pad": 0.5])])
        let session = convert([plain, padded, plain]).session

        XCTAssertEqual(session.channels.count, 5)
        for preset in session.songs {
            XCTAssertEqual(preset.channelStates.map(\.channelId), session.channels.map(\.id))
            XCTAssertTrue(preset.channelStates.allSatisfy { $0.volume != nil && $0.muted != nil })
        }
        // Also in the song before the one that adds it
        XCTAssertEqual(try session.songs.map { try state(session.channels[4], in: $0).muted }, [true, false, true])
    }

    // MARK: - Channels

    func testPluginGetsOneChannelThatLaterSongsShare() throws {
        let first = try song("One", elements: [Element(name: "Pad", plugin: pad.id)])
        let second = try song("Two", elements: [Element(name: "Warmth", plugin: pad.id)])
        let result = convert([first, second])
        let added = try XCTUnwrap(result.session.channels.last)

        XCTAssertEqual(result.problems, [])
        XCTAssertEqual(result.session.channels.count, 5)
        XCTAssertEqual(added.name, "Dreamy Pad")
        XCTAssertEqual(added.instrument?.inventoryID, pad.id)
        XCTAssertNil(added.midiSourceName, "Listens to every keyboard")
        XCTAssertEqual(try result.session.songs.map { try state(added, in: $0).muted }, [false, false])
    }

    func testBloomPartDoesNotListenToTheKeyboard() throws {
        let song = try song(elements: [Element(name: "Mine", plugin: pad.id), Element(name: "Bloom", plugin: pad.id, bloomPart: .pad)])
        let channels = convert([song]).session.channels.suffix(2)
        XCTAssertEqual(channels.map(\.midiSourceName), [nil, "__none__"])
        XCTAssertEqual(channels.map(\.name), ["Dreamy Pad", "Dreamy Pad (2)"])
    }

    func testChannelThatAlreadyHasThePluginIsUsed() throws {
        var template = template
        template.channels[1].instrument = .hosting(pad.id)
        let song = try song(elements: [Element(name: "Pad", plugin: pad.id)])
        XCTAssertEqual(convert([song], template: template).session.channels, template.channels)

        // Two of them: no way to tell which one is meant
        template.channels[0].instrument = .hosting(pad.id)
        XCTAssertEqual(convert([song], template: template).session.channels.count, 5)
    }

    func testWhatCannotBeMappedIsReported() throws {
        var template = template
        template.channels.append(ChannelConfiguration(name: "keys", instrument: .hosting("aumu/key2/Test")))
        let song = try song("Way Maker", elements: [
            Element(name: "Gone", plugin: "aumu/gone/Test"),
            Element(name: "Hall", plugin: reverb.id),
            Element(name: "Piano", channel: "Keys"),
            Element(name: "Organ", channel: "Organ"),
            Element(name: "Nothing")
        ])
        let result = convert([song, song], template: template)

        XCTAssertEqual(result.session.channels, template.channels)
        let expected = ["not on this device", "not an instrument", "2 channels have that name", "did not have", "no plugin or channel"]
        XCTAssertEqual(result.problems.count, expected.count, "\(result.problems)")
        for (problem, text) in zip(result.problems, expected) {
            XCTAssertTrue(problem.contains(text) && problem.contains("Way Maker"), problem)
        }
    }

    func testChannelWithoutTheRightSoundIsReported() throws {
        var template = template
        template.channels.append(ChannelConfiguration(name: "Empty"))
        func problems(_ element: KeyframeKit.Element) throws -> [String] {
            convert([try song(elements: [element])], template: template).problems
        }
        XCTAssertEqual(try problems(Element(name: "A", plugin: "aumu/keys/Test", channel: "Keys")), [])
        XCTAssertEqual(try problems(Element(name: "A", channel: "Guitar")), [], "An input has no instrument")
        XCTAssertTrue(try problems(Element(name: "A", plugin: pad.id, channel: "Keys")).first?.contains("does not have the plugin") == true)
        XCTAssertTrue(try problems(Element(name: "A", channel: "Empty")).first?.contains("no instrument") == true)
    }

    func testSilenceIsReported() throws {
        func problems(_ songs: [LibrarySong], _ template: Session? = nil) -> [String] {
            SetlistConverter.problems(in: convert(songs, template: template).session, expected: [:], installed: ["aumu/keys/Test", "aumu/str1/Test"])
        }
        var template = template
        XCTAssertEqual(problems([try song()]), [])
        template.channels = [keys]
        let piano = [Element(name: "Piano", channel: "Keys")]
        // One silent section is a choice, but a silent song is not
        let one = try song(elements: piano, sections: [section("Verse", ["Piano": 1]), section("End", [:])])
        XCTAssertEqual(problems([one], template), [])
        let none = try song(elements: piano, sections: [section("Verse", ["Piano": 0])])
        XCTAssertEqual(problems([none], template).count, 1)
        template.channels = []
        XCTAssertEqual(problems([try song()], template).count, 1)
    }

    func testElementsOnOneChannelUseTheLouderLevel() throws {
        let song = try song(
            elements: [Element(name: "Soft", channel: "Keys"), Element(name: "Loud", channel: "Keys")],
            sections: [section("Verse", ["Soft": 0.2, "Loud": 0.9])]
        )
        let result = convert([song])
        try assertState(keys, in: result.session.songs[0], volume: 0.9, muted: false)
        XCTAssertEqual(result.problems.count, 1)
    }

    // MARK: - Key and tempo

    func testSetlistOverridesKeyAndTempo() throws {
        let song = try song(key: "G", bpm: 72)
        let items = [SetlistItem(songID: song.id), SetlistItem(songID: song.id, key: try MusicalKey("F#m"), bpm: 73.6)]
        let presets = convert([song], items: items).session.songs
        XCTAssertEqual(presets.map(\.rootNote), [7, 6])
        XCTAssertEqual(presets.map(\.scaleType), [.major, .minor])
        XCTAssertEqual(presets.map(\.bpm), [72, 74])
        XCTAssertEqual(presets.map(\.transposeEnabled), [false, false])
        XCTAssertEqual(presets.map(\.transposeBaseNote), [7, 6])
    }

    func testPlayedKeyTransposesAndStaysWhenTheKeyIsOverridden() throws {
        let song = try song(key: "Bb", played: "G")
        let items = [SetlistItem(songID: song.id), SetlistItem(songID: song.id, key: try MusicalKey("A")), SetlistItem(songID: song.id, key: try MusicalKey("G"))]
        let presets = convert([song], items: items).session.songs
        XCTAssertEqual(presets.map(\.rootNote), [10, 9, 7])
        XCTAssertEqual(presets.map(\.playedRootNote), [7, 7, 7])
        XCTAssertEqual(presets.map(\.transposeSemitones), [3, 2, 0])
        XCTAssertEqual(presets.map(\.transposeEnabled), [true, true, false])
    }

    func testPlayedKeyInTheRelativeMode() throws {
        // Am has the notes of C, and Bb the notes of Gm
        let major = convert([try song(key: "Bb", played: "Am")]).session.songs[0]
        XCTAssertEqual([major.playedRootNote, major.transposeSemitones], [0, -2])
        let minor = convert([try song(key: "Gm", played: "C")]).session.songs[0]
        XCTAssertEqual([minor.playedRootNote, minor.transposeSemitones], [9, -2])
    }

    func testNoKeyLeavesNotesAlone() throws {
        let result = convert([try song(key: nil, played: "G", sections: [section("Verse", nil)])])
        XCTAssertEqual(result.session.songs[0].filterMode, .off)
        XCTAssertFalse(result.session.songs[0].transposeEnabled)
        XCTAssertEqual(result.problems.count, 1)
        XCTAssertEqual(convert([try song()]).session.songs[0].filterMode, .snap)
    }

    // MARK: - Plugin ids

    func testInstalledPluginsHaveIDsThatLeadBackToThem() throws {
        let plugins = Plugin.installed()
        XCTAssertTrue(plugins.contains { $0.kind == .instrument } && plugins.contains { $0.kind == .effect })
        for plugin in plugins {
            XCTAssertEqual(try XCTUnwrap(Plugin.Codes(id: plugin.id)).id, plugin.id)
            XCTAssertEqual(PluginConfiguration.hosting(plugin.id).inventoryID, plugin.id)
        }
    }
}

private extension PluginConfiguration {
    static func hosting(_ id: String) -> PluginConfiguration {
        let codes = DeviceInventory.Plugin.Codes(id: id)!
        return PluginConfiguration(
            name: "Plugin", manufacturerName: "Test",
            componentType: codes.type, componentSubType: codes.subtype, componentManufacturer: codes.manufacturer
        )
    }
}
