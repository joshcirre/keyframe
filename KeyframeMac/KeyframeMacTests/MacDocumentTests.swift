import AVFoundation
import XCTest

final class MacDocumentTests: MacEngineTestCase {
    private let currentKey = "mac.currentSession"
    private let savedKey = "mac.savedSessions"

    private var store: MacSessionStore!
    private var midiEngine: MacMIDIEngine!
    private var controller: MacShowController!

    // How the user answers
    private var unsavedChoice = MacShowDialogs.UnsavedChoice.cancel
    private var saveURL: URL?
    private var openURL: URL?
    private var questions: [String] = []
    private var problems: [String] = []
    private var messages: [String] = []

    override func tearDownWithError() throws {
        controller = nil
        midiEngine = nil
        store = nil
        try super.tearDownWithError()
    }

    private func launch() {
        store = makeStore()
        midiEngine = MacMIDIEngine(defaults: defaults, connectsHardware: false)
        controller = MacShowController(store: store, audioEngine: audioEngine, midiEngine: midiEngine, dialogs: MacShowDialogs(
            confirmUnsavedChanges: { [unowned self] action in
                questions.append(action)
                return unsavedChoice
            },
            chooseSaveURL: { [unowned self] _ in saveURL },
            chooseOpenURL: { [unowned self] in openURL },
            reportProblem: { [unowned self] title, message, _ in
                problems.append(title)
                messages.append(message)
            }
        ))
        controller.restoreAtLaunch()
    }

    /// Encode, change the JSON as an older version or damage would have it, and return it
    private func json<T: Encodable>(_ value: T, _ change: (inout [String: Any]) -> Void) throws -> Data {
        var object = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(value)) as? [String: Any])
        change(&object)
        return try JSONSerialization.data(withJSONObject: object)
    }

    private func write(_ session: MacSession, to name: String) throws -> URL {
        let url = directory.appending(path: name)
        try JSONEncoder().encode(session).write(to: url)
        return url
    }

    private func session(_ name: String, channels: [MacChannelConfiguration] = []) -> MacSession {
        var session = MacSession()
        session.name = name
        session.channels = channels
        return session
    }

    // MARK: - Reading Older Files

    func testAFileFromBeforeSetlistsAndSongsOpens() throws {
        let original = session("Old", channels: [MacChannelConfiguration(name: "Keys")])
        let data = try json(original) { object in
            for key in ["formatVersion", "setlists", "songs", "songTriggerMappings", "presetTriggerMappings",
                        "midiMappings", "spilloverEnabled", "controlBindings"] {
                object[key] = nil
            }
        }
        let decoded = try JSONDecoder().decode(MacSession.self, from: data)
        XCTAssertEqual(decoded.id, original.id)
        XCTAssertEqual(decoded.channels, original.channels)
        XCTAssertTrue(decoded.songs.isEmpty)
        XCTAssertTrue(decoded.spilloverEnabled)
    }

    func testNestedTypesDefaultMissingFields() throws {
        let id = UUID().uuidString
        let description: [String: Any] = ["componentType": 1, "componentSubType": 2, "componentManufacturer": 3]
        let data = try json(session("Sparse")) { object in
            object["channels"] = [[
                "name": "Keys",
                "instrument": ["name": "Synth", "audioComponentDescription": description],
                "keyboardZones": [["lowNote": 10]],
            ]]
            object["presets"] = [["name": "Verse", "channelStates": [["channelId": id]]]]
            object["songs"] = [["name": "Song", "sections": [["name": "Intro"]]]]
            object["setlists"] = [["name": "Sunday", "entries": [["presetId": id]]]]
            object["midiMappings"] = [["cc": 7, "target": "channelVolume"]]
            object["presetTriggerMappings"] = [["triggerType": "Note On", "data1": 1, "presetIndex": 0]]
            object["songTriggerMappings"] = [["triggerType": "Note On", "data1": 1, "targetSongId": id]]
            object["controlBindings"] = [["input": ["messageType": "noteOn", "number": 1], "actions": [["kind": "channelMute", "channelId": id]]]]
        }
        let decoded = try JSONDecoder().decode(MacSession.self, from: data)
        XCTAssertEqual(decoded.channels[0].instrument?.name, "Synth")
        XCTAssertEqual(decoded.channels[0].keyboardZones[0].highNote, 127)
        XCTAssertEqual(decoded.presets[0].channelStates[0].volume, 1)
        XCTAssertEqual(decoded.songs[0].sections[0].name, "Intro")
        XCTAssertEqual(decoded.setlists[0].entries.count, 1)
        XCTAssertEqual(decoded.controlBindings?[0].actions.count, 1)
    }

    func testUnrelatedOrDamagedJSONIsNotAnEmptyShow() throws {
        XCTAssertThrowsError(try JSONDecoder().decode(MacSession.self, from: Data(#"{"name":"package"}"#.utf8)))
        XCTAssertThrowsError(try JSONDecoder().decode(MacSession.self, from: json(session("Bad")) { $0["songs"] = "gone" }))
    }

    func testANewSessionRoundTripsEverything() throws {
        var original = session("Full", channels: [
            MacChannelConfiguration(instrument: TestAudioUnit.instrument(sound: "a"), effects: [TestAudioUnit.plugin("Verb", 10)]),
        ])
        original.songs = [MacSong(sections: [SongSection(channelStates: [MacChannelState(channelId: UUID(), isSoloed: true)])])]
        let decoded = try JSONDecoder().decode(MacSession.self, from: JSONEncoder().encode(original)).migrated()
        XCTAssertEqual(decoded.channels, original.channels)
        XCTAssertEqual(decoded.songs, original.songs)
    }

    // MARK: - Unreadable Data

    func testAnUnreadableSessionIsKeptAndReported() throws {
        let damaged = Data(#"{"channels": 5}"#.utf8)
        defaults.set(damaged, forKey: currentKey)

        launch()
        store.saveCurrentSession()  // Overwrites the stored copy, as the next edit will
        XCTAssertNotEqual(defaults.data(forKey: currentKey), damaged)

        XCTAssertEqual(problems.count, 1)
        let kept = try XCTUnwrap(store.unreadableData.first?.fileURL)
        XCTAssertEqual(try Data(contentsOf: kept), damaged)

        // The same data again keeps one copy; different data gets its own
        defaults.set(damaged, forKey: currentKey)
        XCTAssertEqual(makeStore().unreadableData.first?.fileURL, kept)
        defaults.set(Data("other".utf8), forKey: currentKey)
        XCTAssertNotEqual(makeStore().unreadableData.first?.fileURL, kept)
        XCTAssertEqual(try Data(contentsOf: kept), damaged)
    }

    func testRestoringDoesNotRewriteAnUnreadableSession() {
        let damaged = Data("damaged".utf8)
        defaults.set(damaged, forKey: currentKey)
        launch()
        XCTAssertEqual(defaults.data(forKey: currentKey), damaged)
    }

    func testUnreadableDataIsKeptWhenTheDiskCannotBeWritten() throws {
        try Data().write(to: unreadableDirectory.deletingLastPathComponent().appending(path: "Unreadable"))
        let damaged = Data("damaged".utf8)
        defaults.set(damaged, forKey: currentKey)
        let kept = try XCTUnwrap(makeStore().unreadableData.first)
        XCTAssertNil(kept.fileURL)
        XCTAssertEqual(defaults.data(forKey: try XCTUnwrap(kept.defaultsKey)), damaged)
    }

    func testOneBadSavedSessionDoesNotHideTheOthers() throws {
        let good = [session("One"), session("Three")]
        let elements: [Any] = [
            try JSONSerialization.jsonObject(with: JSONEncoder().encode(good[0])),
            ["name": "Two", "channels": "damaged"],
            try JSONSerialization.jsonObject(with: JSONEncoder().encode(good[1])),
        ]
        let data = try JSONSerialization.data(withJSONObject: elements)
        defaults.set(data, forKey: savedKey)

        let store = makeStore()
        XCTAssertEqual(store.savedSessions.map(\.id), good.map(\.id))
        store.saveSessions()
        XCTAssertEqual(try Data(contentsOf: XCTUnwrap(store.unreadableData.first?.fileURL)), data)
    }

    // MARK: - Newer Versions

    /// A show as a later version could write it, including a field this one cannot decode
    private func newer(_ session: MacSession, isDecodable: Bool = true) throws -> Data {
        try json(session) { object in
            object["formatVersion"] = MacSession.currentFormatVersion + 1
            object["future"] = "kept"
            if !isDecodable { object["channels"] = ["format": "changed"] }
        }
    }

    func testAFileFromANewerVersionIsRefusedAndLeftAlone() throws {
        launch()
        store.addChannel(MacChannelConfiguration(name: "Keys"))
        unsavedChoice = .discard
        let id = store.currentSession.id

        for isDecodable in [true, false] {
            let data = try newer(session("Future"), isDecodable: isDecodable)
            let url = directory.appending(path: "Future.keyframe")
            try data.write(to: url)
            controller.openRecentShow(url)

            XCTAssertTrue(try XCTUnwrap(messages.last).contains("made with a newer version of Keyframe"))
            XCTAssertEqual(store.currentSession.id, id)
            XCTAssertNil(store.currentFileURL)
            XCTAssertTrue(store.isDocumentDirty)
            XCTAssertEqual(try Data(contentsOf: url), data)
        }
        XCTAssertEqual(problems.count, 2)
    }

    func testAStoredSessionFromANewerVersionIsKeptAndReported() throws {
        let data = try newer(session("Future", channels: [MacChannelConfiguration()]))
        defaults.set(data, forKey: currentKey)
        launch()
        XCTAssertEqual(defaults.data(forKey: currentKey), data)
        store.saveCurrentSession()

        XCTAssertTrue(store.currentSession.channels.isEmpty)
        XCTAssertTrue(try XCTUnwrap(messages.first).contains("made with a newer version of Keyframe"))
        XCTAssertEqual(try Data(contentsOf: XCTUnwrap(store.unreadableData.first?.fileURL)), data)
    }

    func testANewerSavedSessionIsKeptWithoutHidingTheOthers() throws {
        let good = session("Now")
        for isDecodable in [true, false] {
            let data = try JSONSerialization.data(withJSONObject: [
                JSONSerialization.jsonObject(with: newer(session("Future"), isDecodable: isDecodable)),
                JSONSerialization.jsonObject(with: JSONEncoder().encode(good)),
            ])
            defaults.set(data, forKey: savedKey)

            let store = makeStore()
            XCTAssertEqual(store.savedSessions.map(\.id), [good.id])
            store.saveSessions()
            let kept = try XCTUnwrap(store.unreadableData.first)
            XCTAssertTrue(kept.isFromNewerVersion)
            XCTAssertEqual(try Data(contentsOf: XCTUnwrap(kept.fileURL)), data)
        }
    }

    // MARK: - Migration

    func testOldChannelReferencesAreRepairedOnlyFromTheirIndex() throws {
        let channels = [MacChannelConfiguration(name: "Keys"), MacChannelConfiguration(name: "Pad")]
        let oldKeys = UUID(), oldPad = UUID(), reused = UUID(), unknown = UUID()
        var old = session("Old", channels: channels)
        old.songs = [MacSong(sections: [
            SongSection(channelStates: [
                MacChannelState(channelId: oldKeys, channelIndex: 0, volume: 0.1, isSoloed: true),
                MacChannelState(channelId: oldPad, channelIndex: 1, volume: 0.2),
            ]),
            SongSection(channelStates: [
                MacChannelState(channelId: unknown, volume: 0.3),
                MacChannelState(channelId: channels[1].id, channelIndex: 0, volume: 0.4),
                MacChannelState(channelId: reused, channelIndex: 9, volume: 0.5),
            ]),
            SongSection(channelStates: [MacChannelState(channelId: reused, channelIndex: 0)]),
            SongSection(channelStates: [MacChannelState(channelId: reused, channelIndex: 1)]),
        ])]
        old.midiMappings = [oldPad, unknown, reused, channels[0].id].enumerated().map { index, id in
            MIDICCMapping(cc: index, target: .channelVolume, targetChannelId: id)
        }
        old.formatVersion = 1

        let migrated = old.migrated()
        let sections = migrated.songs[0].sections
        XCTAssertEqual(sections[0].channelStates.map(\.channelId), channels.map(\.id))
        XCTAssertEqual(sections[0].channelStates.map(\.volume), [0.1, 0.2])
        XCTAssertEqual(sections[1].channelStates.map(\.channelId), [unknown, channels[1].id, reused], "No index, a known id, or an index past the end is left alone")
        XCTAssertEqual(migrated.midiMappings.map(\.targetChannelId), [channels[1].id, unknown, reused, channels[0].id])
        XCTAssertFalse(sections.flatMap(\.channelStates).contains(where: \.isSoloed))
        XCTAssertEqual(migrated.formatVersion, MacSession.currentFormatVersion)
    }

    func testACurrentSessionIsNotMigrated() {
        let unknown = UUID()
        var current = session("New", channels: [MacChannelConfiguration()])
        current.songs = [MacSong(sections: [
            SongSection(channelStates: [MacChannelState(channelId: unknown, channelIndex: 0, isSoloed: true)]),
        ])]
        let state = current.migrated().songs[0].sections[0].channelStates[0]
        XCTAssertEqual(state.channelId, unknown)
        XCTAssertTrue(state.isSoloed)
    }

    // MARK: - Dirty State

    func testAnUntitledSessionBecomesDirtyAndStaysSoAfterRelaunch() {
        launch()
        XCTAssertFalse(store.isDocumentDirty)
        store.addChannel(MacChannelConfiguration())
        XCTAssertNil(store.currentFileURL)
        XCTAssertTrue(store.isDocumentDirty)
        XCTAssertTrue(makeStore().isDocumentDirty)
    }

    // MARK: - Saving

    func testQuitContinuesOnlyWhenTheShowIsSafe() throws {
        launch()
        XCTAssertTrue(controller.resolveUnsavedChanges(before: "quit"))
        XCTAssertEqual(questions, [])

        store.addChannel(MacChannelConfiguration(name: "Keys"))
        unsavedChoice = .cancel
        XCTAssertFalse(controller.resolveUnsavedChanges(before: "quit"))

        unsavedChoice = .save
        saveURL = nil  // Cancelled in the save panel
        XCTAssertFalse(controller.resolveUnsavedChanges(before: "quit"))
        XCTAssertTrue(store.isDocumentDirty)

        saveURL = directory.appending(path: "missing folder/show.keyframe")
        XCTAssertFalse(controller.resolveUnsavedChanges(before: "quit"))
        XCTAssertEqual(problems.count, 1)
        XCTAssertTrue(store.isDocumentDirty)
        XCTAssertNil(store.currentFileURL)
        XCTAssertEqual(store.currentSession.name, "Untitled Session")

        let url = directory.appending(path: "Sunday.keyframe")
        saveURL = url
        XCTAssertTrue(controller.resolveUnsavedChanges(before: "quit"))
        XCTAssertFalse(store.isDocumentDirty)
        let saved = try MacSessionStore.readSession(from: url)
        XCTAssertEqual(saved.name, "Sunday")
        XCTAssertEqual(saved.channels.map(\.name), ["Keys"])

        store.addChannel(MacChannelConfiguration())
        unsavedChoice = .discard
        XCTAssertTrue(controller.resolveUnsavedChanges(before: "quit"))
    }

    func testAFailedSaveStopsNewAndOpen() throws {
        launch()
        store.addChannel(MacChannelConfiguration(name: "Keys"))
        unsavedChoice = .save
        saveURL = directory.appending(path: "missing folder/show.keyframe")
        openURL = try write(session("Other"), to: "Other.keyframe")

        controller.newShow()
        controller.openShow()
        controller.openRecentShow(try XCTUnwrap(openURL))
        XCTAssertEqual(store.currentSession.channels.map(\.name), ["Keys"])
        XCTAssertEqual(questions.count, 3)
    }

    func testSavingKeepsPluginsThisMacDoesNotHave() throws {
        loader.unavailable = [1, 10]
        let channel = MacChannelConfiguration(
            instrument: TestAudioUnit.instrument(sound: "ipad"),
            effects: [TestAudioUnit.plugin("iPad Effect", 10, sound: "ipad")]
        )
        let url = try write(session("iPad Show", channels: [channel]), to: "iPad.keyframe")
        launch()
        openURL = url
        controller.openShow()
        XCTAssertTrue(controller.save(), "While loading")
        drainMainQueue(for: 0.3)
        XCTAssertTrue(controller.save(), "After loading failed")
        XCTAssertEqual(try MacSessionStore.readSession(from: url).channels, [channel])

        controller.removeInstrument(from: audioEngine.channelStrips[0])
        XCTAssertTrue(controller.save())
        let saved = try MacSessionStore.readSession(from: url).channels[0]
        XCTAssertNil(saved.instrument, "Removing it on purpose does remove it")
        XCTAssertEqual(saved.effects, channel.effects)
    }

    // MARK: - Plugin Editors

    // Marked as shown without a window, which would appear on the screen running the tests

    func testEditsInAnOpenEditorAreNotDiscardedSilently() throws {
        let channel = MacChannelConfiguration(instrument: TestAudioUnit.instrument(sound: "saved"))
        let url = try write(session("Show", channels: [channel]), to: "Show.keyframe")
        launch()
        controller.openRecentShow(url)
        drainMainQueue(for: 0.3)
        XCTAssertTrue(controller.resolveUnsavedChanges(before: "quit"))
        XCTAssertEqual(questions, [], "No editor was opened")

        PluginWindowManager.shared.editorWasShown(id: "instrument-\(channel.id)")
        let unit = try testUnit(audioEngine.channelStrips[0].instrument)
        unit.sound = "edited"
        unsavedChoice = .save
        XCTAssertTrue(controller.resolveUnsavedChanges(before: "quit"))
        XCTAssertEqual(questions.count, 1)
        XCTAssertEqual(try TestAudioUnit.sound(in: MacSessionStore.readSession(from: url).channels[0].instrument?.presetData), "edited")
        XCTAssertFalse(store.isDocumentDirty)

        // Still open after that save
        unit.sound = "edited again"
        unsavedChoice = .cancel
        XCTAssertFalse(controller.resolveUnsavedChanges(before: "quit"))
        XCTAssertEqual(questions.count, 2)
        XCTAssertEqual(try TestAudioUnit.sound(in: store.currentSession.channels[0].instrument?.presetData), "edited again")

        // Replacing the show closes its editors
        unsavedChoice = .discard
        controller.openRecentShow(url)
        XCTAssertEqual(questions.count, 3)
        XCTAssertTrue(controller.resolveUnsavedChanges(before: "quit"))
        XCTAssertEqual(questions.count, 3)
    }

    func testHidingAnEditorKeepsItsEdits() throws {
        let channel = MacChannelConfiguration(instrument: TestAudioUnit.instrument(sound: "saved"))
        let url = try write(session("Show", channels: [channel]), to: "Show.keyframe")
        launch()
        controller.openRecentShow(url)
        drainMainQueue(for: 0.3)
        let id = "instrument-\(channel.id)"

        PluginWindowManager.shared.hideWindow(id: id)
        XCTAssertFalse(store.isDocumentDirty, "It was not showing")

        PluginWindowManager.shared.editorWasShown(id: id)
        try testUnit(audioEngine.channelStrips[0].instrument).sound = "edited"
        PluginWindowManager.shared.hideWindow(id: id)
        XCTAssertTrue(store.isDocumentDirty)
        XCTAssertEqual(try TestAudioUnit.sound(in: store.currentSession.channels[0].instrument?.presetData), "edited")

        // Saved while hidden: nothing can have changed since
        XCTAssertTrue(controller.save())
        XCTAssertTrue(controller.resolveUnsavedChanges(before: "quit"))
        XCTAssertEqual(questions, [])
    }

    // MARK: - Opening

    func testAFileThatCannotBeReadLeavesTheShowAlone() throws {
        launch()
        store.addChannel(MacChannelConfiguration(name: "Keys"))
        audioEngine.addChannel(id: store.currentSession.channels[0].id)
        let strip = audioEngine.channelStrips[0]
        let id = store.currentSession.id
        unsavedChoice = .discard

        let damaged = directory.appending(path: "Damaged.keyframe")
        try Data("{".utf8).write(to: damaged)
        openURL = damaged
        controller.openShow()
        controller.openRecentShow(damaged)
        controller.openRecentShow(directory.appending(path: "Gone.keyframe"))

        XCTAssertEqual(problems.count, 3)
        XCTAssertEqual(store.currentSession.id, id)
        XCTAssertTrue(store.isDocumentDirty)
        XCTAssertTrue(audioEngine.channelStrips.first === strip)
    }

    func testOpenRecentAsksFirstAndReplacesTheShowOnce() throws {
        var other = session("Other", channels: [MacChannelConfiguration(name: "Pad", volume: 0.3)])
        other.masterVolume = 0.4
        other.presetTriggerMappings = [PresetTriggerMapping(triggerType: .noteOn, data1: 1, presetIndex: 0)]
        let url = try write(other, to: "Other.keyframe")

        launch()
        var restores = 0
        controller.onShowRestored = { restores += 1 }
        store.addChannel(MacChannelConfiguration(name: "Keys"))
        let old = audioEngine.addChannel(id: store.currentSession.channels[0].id)

        unsavedChoice = .cancel
        controller.openRecentShow(url)
        XCTAssertEqual(store.currentSession.channels.map(\.name), ["Keys"])

        unsavedChoice = .discard
        controller.openRecentShow(url)
        XCTAssertEqual(questions.count, 2)
        XCTAssertEqual(restores, 1)
        XCTAssertEqual(store.currentSession.id, other.id)
        XCTAssertEqual(store.currentFileURL, url)
        XCTAssertFalse(store.isDocumentDirty)
        XCTAssertEqual(audioEngine.channelStrips.map(\.id), other.channels.map(\.id))
        XCTAssertEqual(audioEngine.channelStrips.map(\.volume), [0.3])
        XCTAssertEqual(audioEngine.masterVolume, 0.4)
        XCTAssertEqual(midiEngine.presetTriggerMappings, other.presetTriggerMappings)

        // Nothing from the old show may reach the new one
        old.volume = 0.9
        XCTAssertEqual(store.currentSession.channels[0].volume, 0.3)
    }

    func testRestoringAtLaunchHappensOnce() {
        defaults.set(try? JSONEncoder().encode(session("Kept", channels: [MacChannelConfiguration()])), forKey: currentKey)
        launch()
        let strip = audioEngine.channelStrips[0]
        controller.restoreAtLaunch()
        XCTAssertTrue(audioEngine.channelStrips[0] === strip)
        XCTAssertEqual(audioEngine.channelStrips.count, 1)
    }

    // MARK: - Mixer

    func testMixerChangesAreStoredOnTheirOwnChannel() {
        launch()
        let channels = [MacChannelConfiguration(name: "Keys"), MacChannelConfiguration(name: "Pad")]
        store.currentSession.channels = channels
        channels.reversed().forEach { audioEngine.addChannel(id: $0.id) }
        audioEngine.channelStrips[0].volume = 0.2
        XCTAssertEqual(store.currentSession.channels.map(\.volume), [1, 0.2])
        XCTAssertTrue(store.isDocumentDirty)
    }

    func testBypassingAnEffectIsAnEditThatIsSaved() throws {
        let channel = MacChannelConfiguration(effects: [TestAudioUnit.plugin("Verb", 10, sound: "saved")])
        let url = try write(session("Show", channels: [channel]), to: "Show.keyframe")
        launch()
        controller.openRecentShow(url)
        drainMainQueue(for: 0.3)
        XCTAssertFalse(store.isDocumentDirty)

        audioEngine.channelStrips[0].setEffectBypassed(true, at: 0)
        XCTAssertTrue(store.isDocumentDirty)
        XCTAssertTrue(store.currentSession.channels[0].effects[0].isBypassed)
        XCTAssertTrue(controller.save())

        controller.openRecentShow(url)
        drainMainQueue(for: 0.3)
        XCTAssertTrue(try testUnit(audioEngine.channelStrips[0].effectSlots[0].unit).shouldBypassEffect)
    }
}
