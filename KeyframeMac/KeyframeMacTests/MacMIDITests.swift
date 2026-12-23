import AVFoundation
import CoreMIDI
import XCTest

final class MacMIDITests: MacEngineTestCase {
    private var midiEngine: MacMIDIEngine!

    override func setUpWithError() throws {
        try super.setUpWithError()
        midiEngine = MacMIDIEngine(defaults: defaults, connectsHardware: false)
        midiEngine.setAudioEngine(audioEngine)
    }

    override func tearDownWithError() throws {
        midiEngine = nil
        try super.tearDownWithError()
    }

    // MARK: - Helpers

    private func word(_ status: UInt8, _ data1: UInt8, _ data2: UInt8) -> UInt32 {
        0x2000_0000 | UInt32(status) << 16 | UInt32(data1) << 8 | UInt32(data2)
    }

    /// Deliver a message the way CoreMIDI does
    private func send(_ status: UInt8, _ data1: UInt8, _ data2: UInt8, from source: String? = "Keyboard") {
        send(words: [word(status, data1, data2)], from: source)
    }

    private func send(words: [UInt32], from source: String?) {
        let size = 1024
        let memory = UnsafeMutableRawPointer.allocate(byteCount: size, alignment: 8)
        defer { memory.deallocate() }
        let list = memory.assumingMemoryBound(to: MIDIEventList.self)
        let packet = MIDIEventListInit(list, ._1_0)
        XCTAssertNotNil(MIDIEventListAdd(list, size, packet, 0, words.count, words))
        midiEngine.handleMIDIEventList(list, sourceName: source)
    }

    private func received(_ index: Int = 0) throws -> [[UInt8]] {
        try testUnit(audioEngine.channelStrips[index].instrument).receivedMIDI
    }

    private func playable(_ change: (inout MacChannelConfiguration) -> Void = { _ in }) -> MacChannelConfiguration {
        var channel = MacChannelConfiguration(instrument: TestAudioUnit.instrument())
        change(&channel)
        return channel
    }

    func testSectionDraftCapturesMIDIWithoutChangingLiveMappings() throws {
        let store = makeStore()
        midiEngine.setSessionStore(store)
        let other = MacSong(name: "Other")
        let existing = SongTriggerMapping(triggerType: .controlChange, channel: 1,
            sourceName: "Keyboard", data1: 11, targetSongId: other.id)
        store.currentSession.songs = [other]
        store.currentSession.songTriggerMappings = [existing]
        midiEngine.songTriggerMappings = [existing]

        let song = MacSong(name: "New", sections: [SongSection(name: "Intro")])
        var draft = SongDraft(song: song, mappings: [existing], isNew: true)
        midiEngine.startSongTriggerLearn(songId: song.id, songName: song.name, sectionIndex: 0,
            sectionName: "Intro") { draft.learn($0) }
        send(0xB0, 11, 127)
        drainMainQueue()
        XCTAssertNil(midiEngine.songTriggerLearnTarget)
        XCTAssertEqual(draft.assignments(at: 0).map(\.data1), [11])
        XCTAssertEqual(midiEngine.songTriggerMappings, [existing])
        XCTAssertEqual(store.currentSession.songTriggerMappings, [existing])
        draft.save(to: store, midi: midiEngine)
        XCTAssertEqual(store.currentSession.songs.last?.id, song.id)
        XCTAssertEqual(midiEngine.songTriggerMappings.map(\.targetSongId), [song.id])
        XCTAssertEqual(store.currentSession.songTriggerMappings, midiEngine.songTriggerMappings)

        // Leaving a sheet cancels a pending learn. Subsequent live learns
        // should still persist immediately, exactly once.
        midiEngine.startSongTriggerLearn(songId: song.id, songName: song.name, sectionIndex: 0) { _ in
            XCTFail("Cancelled learn completed")
        }
        midiEngine.cancelSongTriggerLearn()
        midiEngine.startSongTriggerLearn(songId: other.id, songName: other.name)
        send(0xC0, 9, 0)
        drainMainQueue()
        XCTAssertEqual(midiEngine.songTriggerMappings.map(\.data1), [11, 9])
        XCTAssertEqual(store.currentSession.songTriggerMappings, midiEngine.songTriggerMappings)
        let last = try XCTUnwrap(midiEngine.songTriggerMappings.last)
        midiEngine.removeSongTriggerMapping(last)
        XCTAssertEqual(midiEngine.songTriggerMappings.map(\.data1), [11])
        XCTAssertEqual(store.currentSession.songTriggerMappings, midiEngine.songTriggerMappings)
    }

    func testRemovingASectionPreservesFollowingAssignmentsAndSelectionByIdentity() throws {
        let store = makeStore()
        let song = MacSong(name: "One", externalMIDIMessages: [.helixPreset(63)],
            sections: [SongSection(name: "Intro"), SongSection(name: "Verse", order: 1), SongSection(name: "Solo", order: 2)])
        let values: [Int?] = [nil, 0, 1, 2]
        let triggers = values.enumerated().map {
            SongTriggerMapping(triggerType: .programChange, data1: $0.offset + 10, targetSongId: song.id,
                               targetSectionIndex: $0.element)
        }
        store.currentSession.songs = [song]
        store.currentSongId = song.id
        store.currentSectionIndex = 2
        store.currentSession.songTriggerMappings = triggers
        midiEngine.songTriggerMappings = triggers
        var draft = SongDraft(song: song, mappings: triggers)
        draft.song.name = "Renamed"
        draft.removeSection(at: 1)
        XCTAssertEqual(store.currentSession.songs, [song])
        XCTAssertEqual(store.currentSession.songTriggerMappings, triggers)
        draft.save(to: store, midi: midiEngine)
        let saved = try XCTUnwrap(store.currentSession.songs.first)
        XCTAssertEqual(saved.sections.map(\.order), [0, 1])
        XCTAssertEqual(saved.externalMIDIMessages, song.externalMIDIMessages)
        XCTAssertEqual(store.currentSectionIndex, 1)
        XCTAssertEqual(saved.sections[1].id, song.sections[2].id)
        XCTAssertEqual(midiEngine.songTriggerMappings.map(\.data1), [10, 11, 13])
        XCTAssertEqual(midiEngine.songTriggerMappings.map(\.targetSectionIndex), [nil, 0, 1])
        XCTAssertEqual(midiEngine.songTriggerMappings.last?.displayName, "Renamed / Solo")
        XCTAssertEqual(store.currentSession.songTriggerMappings, midiEngine.songTriggerMappings)

        var next = SongDraft(song: saved, mappings: midiEngine.songTriggerMappings)
        next.clear(try XCTUnwrap(next.assignments(at: 0).first))
        next.removeSection(at: 1)
        next.removeSection(at: 0)
        next.save(to: store, midi: midiEngine)
        XCTAssertNil(store.currentSectionIndex)
        XCTAssertEqual(store.currentSession.songTriggerMappings, [triggers[0]])
        XCTAssertEqual(midiEngine.songTriggerMappings, [triggers[0]])
    }

    // MARK: - Scales and Chords

    func testEveryNoteSnapsToANearestScaleNote() {
        for scale in ScaleType.allCases {
            for root in 0..<12 {
                let inScale = (0...127).filter { ScaleEngine.isInScale(note: UInt8($0), root: root, scale: scale) }
                for note in 0...127 {
                    let snapped = Int(ScaleEngine.snapToScale(note: UInt8(note), root: root, scale: scale))
                    XCTAssertTrue(inScale.contains(snapped), "\(scale) root \(root) note \(note)")
                    XCTAssertEqual(abs(snapped - note), inScale.map { abs($0 - note) }.min(), "\(scale) root \(root) note \(note)")
                }
            }
        }
    }

    func testEveryChordPadDegreeIsSafeInEveryScale() {
        for scale in ScaleType.allCases {
            for root in 0..<12 {
                for degree in 0...8 {
                    let chord = ChordEngine.generateChord(degree: degree, rootNote: root, scaleType: scale, baseOctave: 4)
                    let exists = degree >= 1 && degree <= min(7, scale.intervals.count)
                    XCTAssertEqual(chord.isEmpty, !exists, "\(scale) degree \(degree)")
                    let name = ChordEngine.chordName(degree: degree, rootNote: root, scaleType: scale)
                    XCTAssertEqual(name == "?", !exists, "\(scale) degree \(degree)")
                }
            }
        }
    }

    func testChordPadPastTheEndOfAShortScaleIsSilent() throws {
        midiEngine.chordPadSourceName = "Pad"
        midiEngine.currentScaleType = .pentatonicMajor
        restore([playable { $0.isChordPadTarget = true }])

        send(0x99, 42, 100, from: "Pad")  // Degree 7
        XCTAssertEqual(try received(), [])
        send(0x99, 36, 100, from: "Pad")  // Degree 1
        XCTAssertEqual(try received().count, 3)
        send(0x89, 36, 0, from: "Pad")
        XCTAssertTrue(midiEngine.isNoteLedgerEmpty)
    }

    // MARK: - Event Parsing

    func testAPacketOfSixtyFourWordsIsReadToTheEnd() throws {
        restore([playable()])
        send(words: (0..<64).map { word(0x90, UInt8($0), 100) }, from: nil)
        XCTAssertEqual(try received().map { $0[1] }, Array(0..<64))
    }

    func testLongerMessagesAreSkippedWhole() {
        let words: [UInt32] = [
            0x3016_2090, 0x2090_3C64,              // SysEx7: its second word looks like a note
            word(0x90, 60, 100),
            0x5000_0000, 0x2090_3D64, 0x2090_3D64, 0x2090_3D64,
            0x1000_0000,                           // System
            word(0x80, 60, 0),
            0x3000_0000,                           // Cut short
        ]
        var messages: [UInt32] = []
        words.withUnsafeBufferPointer { MacMIDIEngine.forEachChannelVoiceMessage(in: $0) { messages.append($0) } }
        XCTAssertEqual(messages, [word(0x90, 60, 100), word(0x80, 60, 0)])
    }

    // MARK: - Sustain

    func testMacSamplerFollowsInputMuteSustainAndPanic() throws {
        let sampler = MacPluginConfiguration(
            name: "Sampler", manufacturerName: "Apple",
            audioComponentDescription: AudioComponentDescription(
                componentType: kAudioUnitType_MusicDevice, componentSubType: kAudioUnitSubType_Sampler,
                componentManufacturer: kAudioUnitManufacturer_Apple, componentFlags: 0, componentFlagsMask: 0
            )
        )
        let config = MacChannelConfiguration(name: "Piano", instrument: sampler, midiSourceName: "Keyboard")
        restore([config])
        let strip = try XCTUnwrap(audioEngine.channelStrips.first)
        let unit = try XCTUnwrap(strip.instrument)
        XCTAssertEqual(unit.auAudioUnit.componentDescription.componentManufacturer, kAudioUnitManufacturer_Apple)
        let other = MacMIDISourceInfo(endpoint: 2, name: "Pedals", isConnected: true)
        midiEngine.setConnectedSources([MacMIDISourceInfo(endpoint: 1, name: "Keyboard", isConnected: true), other])
        drainMainQueue()
        XCTAssertFalse(midiEngine.isSourceMissing("Keyboard"))
        audioEngine.start()
        XCTAssertTrue(engine.isRunning)
        send(0x90, 60, 110, from: "Pedals")
        XCTAssertLessThan(try renderedPeak(), 0.0001)
        send(0x80, 60, 0, from: "Pedals")

        send(0x90, 60, 110)
        let full = try renderedPeak()
        XCTAssertGreaterThan(full, 0.01)
        send(0xB0, 64, 127)
        send(0x80, 60, 0)
        let sustained = try renderedPeak(buffers: 24)
        XCTAssertGreaterThan(sustained, 0.01)
        strip.isMuted = true
        let muted = try renderedPeak()
        XCTAssertLessThan(muted, 0.0001)
        strip.isMuted = false
        XCTAssertGreaterThan(try renderedPeak(), 0.01)
        audioEngine.panicAllNotesOff()
        let quiet = try renderedPeak(buffers: 36)
        XCTAssertLessThan(quiet, 0.0001)
        XCTAssertTrue(midiEngine.isNoteLedgerEmpty)
        send(0x90, 64, 110)
        let next = try renderedPeak()
        XCTAssertGreaterThan(next, 0.01)
        send(0x80, 64, 0)
        XCTAssertLessThan(try renderedPeak(buffers: 36), 0.0001)
        // A missing named Mac source falls back to unmatched events on this
        // channel. Verify what the inspector warns about using audible output.
        midiEngine.setConnectedSources([other])
        drainMainQueue()
        XCTAssertTrue(midiEngine.isSourceMissing("Keyboard"))
        send(0x90, 60, 110, from: "Pedals")
        let fallback = try renderedPeak()
        XCTAssertGreaterThan(fallback, 0.01)
        send(0x80, 60, 0, from: "Pedals")
        XCTAssertLessThan(try renderedPeak(buffers: 36), 0.0001)
        print("Mac sampler. Note \(full), sustain \(sustained), mute \(muted), Panic \(quiet), next \(next), fallback \(fallback)")
    }

    func testRepeatedNotesUnderSustainAreReleasedOnce() throws {
        restore([playable()])
        send(0xB0, 64, 127)
        for _ in 0..<3 {
            send(0x90, 60, 100)
            send(0x80, 60, 0)
        }
        send(0x90, 64, 100)
        send(0x80, 64, 0)
        XCTAssertFalse(try received().contains { $0[0] == 0x80 })

        send(0xB0, 64, 0)
        XCTAssertEqual(try received().filter { $0[0] == 0x80 }.map { $0[1] }.sorted(), [60, 64])
        XCTAssertTrue(midiEngine.isNoteLedgerEmpty)
        XCTAssertFalse(audioEngine.channelStrips[0].hasActiveNotes)
    }

    func testASecondNoteOnReleasesTheFirst() throws {
        restore([playable()])
        send(0x90, 60, 100)
        send(0x90, 60, 90)
        XCTAssertEqual(try received(), [[0x90, 60, 100], [0x80, 60, 0], [0x90, 60, 90]])
        send(0x80, 60, 0)
        XCTAssertEqual(try received().last, [0x80, 60, 0])
        XCTAssertTrue(midiEngine.isNoteLedgerEmpty)
    }

    func testANoteHeldByTwoKeysSoundsUntilBothLetGo() {
        let output = NoteLedger.Output(channelId: UUID(), note: 60)
        let first = NoteLedger.Input(sourceName: "A", channel: 0, note: 60)
        let second = NoteLedger.Input(sourceName: "B", channel: 0, note: 60)
        var ledger = NoteLedger()
        XCTAssertEqual(ledger.noteOn(first, outputs: [output]), [])
        XCTAssertEqual(ledger.noteOn(second, outputs: [output]), [])
        XCTAssertEqual(ledger.noteOff(first, isFrozen: false), [])
        XCTAssertEqual(ledger.noteOff(second, isFrozen: false), [output])
        XCTAssertTrue(ledger.isEmpty)
    }

    func testANoteOffAfterRoutingChangedStillReachesTheNote() throws {
        restore([playable()])
        send(0x90, 60, 100)
        audioEngine.channelStrips[0].midiChannel = 5
        midiEngine.currentRootNote = 3
        send(0x80, 60, 0)
        XCTAssertEqual(try received().last, [0x80, 60, 0])
    }

    func testPanicForgetsHeldAndFrozenNotes() throws {
        restore([playable()])
        send(0xB0, 64, 127)
        send(0x90, 60, 100)
        send(0x80, 60, 0)
        send(0x90, 62, 100)
        audioEngine.panicAllNotesOff()

        XCTAssertTrue(midiEngine.isNoteLedgerEmpty)
        XCTAssertFalse(audioEngine.channelStrips[0].hasActiveNotes)

        // The pedal was reset too, so the next note is not left ringing
        send(0x90, 65, 100)
        send(0x80, 65, 0)
        XCTAssertTrue(midiEngine.isNoteLedgerEmpty)
    }

    // MARK: - Threads

    func testNotesPlayWhileTheMainThreadIsBusy() throws {
        restore([playable()])
        let finished = DispatchSemaphore(value: 0)
        // Match an interactive callback while the main thread is busy.
        DispatchQueue.global(qos: .userInteractive).async { [self] in
            for note in UInt8(0)..<100 {
                send(0x90, note, 100)
                send(0x80, note, 0)
            }
            finished.signal()
        }
        // This blocks the main thread, as long UI work would
        XCTAssertEqual(finished.wait(timeout: .now() + 5), .success)
        XCTAssertEqual(try received().count, 200)
    }

    func testRoutingChangesWhileNotesArriveLeaveNothingHeld() throws {
        restore([playable(), playable()])
        let finished = expectation(description: "played")
        Thread.detachNewThread { [self] in
            for round in 0..<20 {
                for note in UInt8(40)..<90 {
                    send(0x90, note, 100)
                    send(0x80, note, UInt8(round))
                }
            }
            finished.fulfill()
        }
        for step in 0..<400 {
            audioEngine.channelStrips[step % 2].midiChannel = step % 3
            midiEngine.currentRootNote = step % 12
            midiEngine.setConnectedSources([])
        }
        wait(for: [finished], timeout: 20)
        XCTAssertTrue(midiEngine.isNoteLedgerEmpty)
        XCTAssertFalse(audioEngine.channelStrips.contains(where: \.hasActiveNotes))
    }

    // MARK: - Settings

    func testOutputConnectionAndSavedDestinationAreSeparate() {
        let rack = MacMIDIDestinationInfo(endpoint: 3, name: "Stage rack")
        let returned = MacMIDIDestinationInfo(endpoint: 19, name: rack.name)
        let different = MacMIDIDestinationInfo(endpoint: 3, name: "Helix Floor")
        midiEngine.setAvailableDestinations([rack])
        midiEngine.destination = .port(3)
        XCTAssertEqual(midiEngine.selectedDestinationEndpoint, 3)
        midiEngine.setAvailableDestinations([different])
        XCTAssertNil(midiEngine.selectedDestinationEndpoint)
        XCTAssertEqual(midiEngine.destination, .offline("Stage rack"))
        midiEngine.externalMIDIChannel = 6

        let loaded = MacMIDIEngine(defaults: defaults, connectsHardware: false)
        loaded.setAvailableDestinations([different])
        XCTAssertEqual(loaded.destination, .offline("Stage rack"))
        XCTAssertFalse(loaded.isConnectedToHelix)
        loaded.setAvailableDestinations([different, returned])
        XCTAssertEqual(loaded.destination, .port(19))
        XCTAssertEqual(loaded.selectedDestinationEndpoint, 19)
        loaded.setAvailableDestinations([])
        loaded.destination = .none
        XCTAssertNil(defaults.string(forKey: "mac.midiOutputDestination"))
        let cleared = MacMIDIEngine(defaults: defaults, connectsHardware: false)
        cleared.setAvailableDestinations([returned])
        XCTAssertEqual(cleared.destination, .none)
        XCTAssertNil(cleared.selectedDestinationEndpoint)
    }

    func testAutomaticAndManualHelixSelectionStillWork() {
        let helix = MacMIDIDestinationInfo(endpoint: 4, name: "HX Stomp XL")
        midiEngine.setAvailableDestinations([helix])
        XCTAssertTrue(midiEngine.isConnectedToHelix)
        midiEngine.autoConnectHelix = false
        midiEngine.destination = .none
        midiEngine.setAvailableDestinations([helix])
        XCTAssertEqual(midiEngine.destination, .none)
        XCTAssertFalse(midiEngine.isConnectedToHelix)
        midiEngine.connectToHelix()
        XCTAssertEqual(midiEngine.destination, .port(4))
        let loaded = MacMIDIEngine(defaults: defaults, connectsHardware: false)
        loaded.setAvailableDestinations([helix])
        XCTAssertEqual(loaded.destination, .port(4))
    }

    func testMatchingOutputNameKeepsTheSelectedPortAcrossRefreshes() {
        let a = MacMIDIDestinationInfo(endpoint: 2, name: "Rack")
        let b = MacMIDIDestinationInfo(endpoint: 9, name: "Rack")
        midiEngine.setAvailableDestinations([a, b])
        midiEngine.destination = .port(9)
        midiEngine.setAvailableDestinations([a, b])
        XCTAssertEqual(midiEngine.selectedDestinationEndpoint, 9)
        midiEngine.destination = .port(12)
        XCTAssertEqual(midiEngine.destination, .port(9))
        midiEngine.destination = .none
        midiEngine.setAvailableDestinations([a, b])
        XCTAssertEqual(midiEngine.destination, .none)
    }

    func testLoadingSettingsDoesNotResetThem() {
        midiEngine.chordPadChannel = 4
        midiEngine.chordPadSourceName = "Pad"
        midiEngine.chordMapping = ChordMapping(chordPadChannel: 4, buttonMap: [50: 3], baseOctave: 2)
        midiEngine.isNetworkSessionEnabled = false
        midiEngine.externalMIDIChannel = 7
        midiEngine.isExternalTempoSyncEnabled = true
        midiEngine.tapTempoCC = 80
        midiEngine.isExternalPresetTriggerEnabled = true
        midiEngine.externalPresetTriggerChannel = 9
        midiEngine.externalPresetTriggerSource = "Pedal"
        midiEngine.autoConnectHelix = false

        // Twice: loading used to write defaults over the settings it had not read yet
        for _ in 0..<2 {
            let loaded = MacMIDIEngine(defaults: defaults, connectsHardware: false)
            XCTAssertEqual(loaded.chordPadChannel, 4)
            XCTAssertEqual(loaded.chordPadSourceName, "Pad")
            XCTAssertEqual(loaded.chordMapping.buttonMap, [50: 3])
            XCTAssertFalse(loaded.isNetworkSessionEnabled)
            XCTAssertEqual(loaded.externalMIDIChannel, 7)
            XCTAssertTrue(loaded.isExternalTempoSyncEnabled)
            XCTAssertEqual(loaded.tapTempoCC, 80)
            XCTAssertTrue(loaded.isExternalPresetTriggerEnabled)
            XCTAssertEqual(loaded.externalPresetTriggerChannel, 9)
            XCTAssertEqual(loaded.externalPresetTriggerSource, "Pedal")
            XCTAssertFalse(loaded.autoConnectHelix)
        }
    }

    // MARK: - Triggers

    func testTriggersLoadWithTheSessionAndConsumeTheirNote() throws {
        let songId = UUID()
        let store = makeStore()
        store.currentSession.presetTriggerMappings = [PresetTriggerMapping(triggerType: .noteOn, data1: 36, presetIndex: 2)]
        store.currentSession.songTriggerMappings = [
            SongTriggerMapping(triggerType: .noteOn, data1: 37, targetSongId: songId, targetSectionIndex: 1),
        ]
        midiEngine.setSessionStore(store)
        restore([playable()])

        var presets: [Int] = []
        var songs: [UUID] = []
        midiEngine.onExternalPresetTrigger = { presets.append($0) }
        midiEngine.onSongTriggerFired = { id, _ in songs.append(id) }

        for note in [UInt8(36), 37, 38] {
            send(0x90, note, 100)
            send(0x80, note, 0)
        }
        drainMainQueue()

        XCTAssertEqual(presets, [2])
        XCTAssertEqual(songs, [songId])
        XCTAssertEqual(try received(), [[0x90, 38, 100], [0x80, 38, 0]])
    }

    func testKeyboardZonesFromTheSessionFilterNotes() throws {
        let store = makeStore()
        store.currentSession.channels = [
            playable { $0.keyboardZones = [KeyboardZone(lowNote: 60, highNote: 72, transpose: -12)] },
        ]
        midiEngine.setSessionStore(store)
        restore(store.currentSession.channels)

        send(0x90, 50, 100)
        send(0x90, 60, 100)
        send(0x80, 60, 0)
        XCTAssertEqual(try received(), [[0x90, 48, 100], [0x80, 48, 0]])
    }

    // MARK: - Learning and switching shows

    func testMixerLearnFollowsTheSourceAndChannelAndCanBeReassigned() throws {
        let store = makeStore()
        let channels = [playable(), playable()]
        store.currentSession.channels = channels
        midiEngine.setSessionStore(store)
        restore(channels)
        let strip = audioEngine.channelStrips[1]
        let initial = strip.volume

        midiEngine.startMIDILearn(for: .channelVolume(channelId: strip.id, name: "Piano"))
        send(words: [word(0xB2, 11, 20), word(0xB2, 12, 127)], from: "Pedal")
        drainMainQueue()
        XCTAssertNil(midiEngine.learningTarget)
        XCTAssertEqual(midiEngine.midiMappings.count, 1)
        let learned = try XCTUnwrap(midiEngine.midiMappings.first)
        XCTAssertEqual(learned.cc, 11)
        XCTAssertEqual(learned.channel, 3)
        XCTAssertEqual(learned.sourceName, "Pedal")
        XCTAssertEqual(learned.targetChannelId, strip.id)
        XCTAssertEqual(store.currentSession.midiMappings, [learned])

        send(0xB2, 11, 0, from: "Keyboard")
        send(0xB1, 11, 0, from: "Pedal")
        drainMainQueue()
        XCTAssertEqual(strip.volume, initial)
        send(0xB2, 11, 40, from: "Pedal")
        drainMainQueue()
        XCTAssertEqual(strip.volume, 40.0 / 127, accuracy: 0.001)
        XCTAssertEqual(audioEngine.channelStrips[0].volume, channels[0].volume)

        midiEngine.startMIDILearn(for: .channelMute(channelId: strip.id, name: "Piano"))
        send(0xB2, 11, 127, from: "Pedal")
        drainMainQueue()
        let data = try JSONEncoder().encode(store.currentSession)
        midiEngine.loadMappings(from: try JSONDecoder().decode(MacSession.self, from: data))
        XCTAssertEqual(midiEngine.midiMappings.map(\.target), [.channelMute])
        send(0xB2, 11, 64, from: "Pedal")
        drainMainQueue()
        XCTAssertTrue(strip.isMuted)
        XCTAssertEqual(strip.volume, 40.0 / 127, accuracy: 0.001)
        send(0xB2, 11, 63, from: "Pedal")
        drainMainQueue()
        XCTAssertFalse(strip.isMuted)
        midiEngine.removeMapping(try XCTUnwrap(midiEngine.midiMappings.first))
        send(0xB2, 11, 127, from: "Pedal")
        drainMainQueue()
        XCTAssertFalse(strip.isMuted)
        XCTAssertTrue(store.currentSession.midiMappings.isEmpty)
    }

    func testOnlyTheCurrentLearnControlListens() {
        let store = makeStore()
        let song = MacSong(name: "River")
        store.currentSession.songs = [song]
        store.currentSession.presets = [MacPreset(name: "Intro")]
        midiEngine.setSessionStore(store)
        midiEngine.startMIDILearn(for: .masterVolume)
        midiEngine.startPresetTriggerLearn(forPresetIndex: 0, presetName: "Intro")
        XCTAssertNil(midiEngine.learningTarget)
        midiEngine.startSongTriggerLearn(songId: song.id, songName: song.name)
        XCTAssertNil(midiEngine.presetTriggerLearnTarget)
        midiEngine.startControlBindingLearn { _ in XCTFail("An earlier editor received the pedal") }
        XCTAssertNil(midiEngine.songTriggerLearnTarget)
        midiEngine.startMIDILearn(for: .masterVolume)
        XCTAssertFalse(midiEngine.isControlBindingLearning)
        send(0xB2, 11, 90)
        drainMainQueue()
        XCTAssertEqual(store.currentSession.midiMappings.map(\.target), [.masterVolume])
        XCTAssertTrue(store.currentSession.presetTriggerMappings.isEmpty)
        XCTAssertTrue(store.currentSession.songTriggerMappings.isEmpty)
        XCTAssertNil(midiEngine.learningTarget)
    }

    func testQueuedLearnDoesNotFollowADeletedChannelOrAReopenedEditor() {
        let store = makeStore()
        let piano = playable()
        store.currentSession.channels = [piano]
        midiEngine.setSessionStore(store)
        midiEngine.startMIDILearn(for: .channelMute(channelId: piano.id, name: "Piano"))
        send(0xB2, 11, 100)
        store.removeChannel(at: 0)
        midiEngine.loadMappings(from: store.currentSession, removingChannel: piano.id)
        drainMainQueue()
        XCTAssertTrue(store.currentSession.midiMappings.isEmpty)
        XCTAssertNil(midiEngine.learningTarget)

        var captured: [Int] = []
        midiEngine.startControlBindingLearn { _ in XCTFail("Canceled effect editor") }
        send(0xB2, 12, 100)
        midiEngine.cancelControlBindingLearn()
        midiEngine.startControlBindingLearn { captured.append($0.number) }
        send(0xB2, 13, 100)
        drainMainQueue()
        XCTAssertEqual(captured, [13])

        midiEngine.startMIDILearn(for: .masterVolume)
        send(0xB2, 14, 100)
        store.currentSession = MacSession()
        midiEngine.loadMappings(from: store.currentSession)
        midiEngine.startMIDILearn(for: .masterVolume)
        send(0xB2, 15, 100)
        drainMainQueue()
        XCTAssertEqual(store.currentSession.midiMappings.map(\.cc), [15])
    }

    func testRestartedPresetAndSongLearnIgnoreEarlierReplies() {
        let store = makeStore()
        let song = MacSong(name: "River")
        store.currentSession.songs = [song]
        store.currentSession.presets = [MacPreset(name: "Intro")]
        midiEngine.setSessionStore(store)
        midiEngine.startPresetTriggerLearn(forPresetIndex: 0, presetName: "Intro")
        send(0xC2, 21, 0)
        midiEngine.cancelPresetTriggerLearn()
        midiEngine.startPresetTriggerLearn(forPresetIndex: 0, presetName: "Intro")
        send(0xC2, 22, 0)
        drainMainQueue()
        XCTAssertEqual(store.currentSession.presetTriggerMappings.map(\.data1), [22])

        midiEngine.startSongTriggerLearn(songId: song.id, songName: song.name)
        send(0x92, 45, 100)
        midiEngine.cancelSongTriggerLearn()
        midiEngine.startSongTriggerLearn(songId: song.id, songName: song.name)
        send(0x92, 46, 100)
        drainMainQueue()
        XCTAssertEqual(store.currentSession.songTriggerMappings.map(\.data1), [46])
    }

    func testDeletingAnotherChannelKeepsLearnAndRemovingABindingDropsPendingInput() {
        let store = makeStore()
        let first = playable(), second = playable()
        store.currentSession.channels = [first, second]
        midiEngine.setSessionStore(store)
        restore([first, second])
        midiEngine.startMIDILearn(for: .channelVolume(channelId: first.id, name: "Piano"))
        audioEngine.removeChannel(at: 1)
        store.removeChannel(at: 1)
        midiEngine.loadMappings(from: store.currentSession, removingChannel: second.id)
        send(0xB2, 11, 100)
        drainMainQueue()
        XCTAssertEqual(store.currentSession.midiMappings.map(\.targetChannelId), [first.id])

        let binding = ControlBinding(
            name: "Mute",
            input: ControlMIDIInput(messageType: .controlChange, number: 20, channel: nil, sourceName: nil),
            behavior: .momentary,
            actions: [ControlAction(kind: .channelMute, channelId: first.id, displayName: "Mute")]
        )
        midiEngine.upsertControlBinding(binding)
        send(0xB2, 20, 127)
        midiEngine.removeControlBinding(id: binding.id)
        drainMainQueue()
        XCTAssertFalse(audioEngine.channelStrips[0].isMuted)
        XCTAssertFalse(store.currentSession.channels[0].isMuted)
    }

    func testReplacementShowIgnoresQueuedMixerAndTriggerMessages() {
        let store = makeStore()
        store.currentSession.midiMappings = [MIDICCMapping(cc: 11, target: .masterVolume)]
        store.currentSession.presetTriggerMappings = [
            PresetTriggerMapping(triggerType: .noteOn, data1: 36, presetIndex: 0)
        ]
        store.currentSession.songTriggerMappings = [
            SongTriggerMapping(triggerType: .noteOn, data1: 37, targetSongId: UUID())
        ]
        midiEngine.setSessionStore(store)
        midiEngine.onExternalPresetTrigger = { _ in XCTFail("The previous show recalled a preset") }
        midiEngine.onSongTriggerFired = { _, _ in XCTFail("The previous show recalled a song") }
        send(0xB2, 11, 0)
        send(0x92, 36, 100)
        send(0x92, 37, 100)
        store.currentSession = MacSession()
        midiEngine.loadMappings(from: store.currentSession)
        audioEngine.masterVolume = 0.63
        drainMainQueue()
        XCTAssertEqual(audioEngine.masterVolume, 0.63, accuracy: 0.001)
    }

    // MARK: - Control Bindings

    func testLearnedDelayPedalChangesTheAudioAfterReopeningAShow() throws {
        try feedInput(0.25)
        let plugin = MacPluginConfiguration(name: "Delay", manufacturerName: "Apple",
            audioComponentDescription: AVAudioUnitDelay().auAudioUnit.componentDescription)
        let config = MacChannelConfiguration(kind: .audioInput, effects: [plugin])
        let store = makeStore()
        store.currentSession.channels = [config]
        restore([config])
        let first = try XCTUnwrap(audioEngine.channelStrips.first?.effectSlots.first?.unit)
        let tree = try XCTUnwrap(first.auAudioUnit.parameterTree)
        let address = AUParameterAddress(kDelayParam_WetDryMix)
        let mix = try XCTUnwrap(tree.parameter(withAddress: address))
        mix.value = 100
        try XCTUnwrap(tree.parameter(withAddress: AUParameterAddress(kDelayParam_DelayTime))).value = 1
        try XCTUnwrap(tree.parameter(withAddress: AUParameterAddress(kDelayParam_Feedback))).value = 0
        midiEngine.setSessionStore(store)
        var learned: ControlMIDIInput?
        midiEngine.startControlBindingLearn { learned = $0 }
        send(0xB2, 11, 95, from: "Pedal")
        drainMainQueue()
        let input = try XCTUnwrap(learned)
        XCTAssertEqual(input, ControlMIDIInput(messageType: .controlChange, number: 11, channel: 3, sourceName: "Pedal"))
        let action = ControlAction(kind: .pluginParameter, channelId: config.id, pluginId: plugin.id,
                                   parameterKeyPath: mix.keyPath, parameterAddress: address, displayName: "Mix")
        midiEngine.upsertControlBinding(ControlBinding(name: "Delay · Mix", input: input, behavior: .continuous, actions: [action]))
        store.currentSession.captureLiveState(from: audioEngine.channelStrips)
        store.saveCurrentSession()
        audioEngine.removeAllChannels()

        let reopened = makeStore()
        midiEngine = MacMIDIEngine(defaults: defaults, connectsHardware: false)
        midiEngine.setAudioEngine(audioEngine)
        midiEngine.setSessionStore(reopened)
        restore(reopened.currentSession.channels)
        let strip = try XCTUnwrap(audioEngine.channelStrips.first)
        let unit = try XCTUnwrap(strip.effectSlots.first?.unit)
        let value = try XCTUnwrap(unit.auAudioUnit.parameterTree?.parameter(withAddress: address))
        XCTAssertEqual(value.value, 100, accuracy: 0.01)
        audioEngine.start()

        // Finish these four measurements before the one-second echo returns.
        send(0xB2, 11, 0, from: "Other pedal")
        send(0xB1, 11, 0, from: "Pedal")
        drainMainQueue()
        let ignored = try renderedPeak()
        func apply(_ ccValue: UInt8) throws -> Float {
            send(0xB2, 11, ccValue, from: "Pedal")
            drainMainQueue()
            XCTAssertEqual(value.value, Float(ccValue) * 100 / 127, accuracy: 0.1)
            return try renderedPeak()
        }
        let dry = try apply(0)
        let middle = try apply(64)
        let wet = try apply(127)
        XCTAssertLessThan(ignored, 0.0001)
        XCTAssertEqual(dry, 0.25, accuracy: 0.01)
        XCTAssertTrue(middle > 0.01 && middle < dry)
        XCTAssertLessThan(wet, 0.0001)
        print("Mac delay after reopening. Wrong pedal or channel \(ignored), dry \(dry), value 64 \(middle), wet \(wet)")
    }

    func testHidingAnEffectCancelsItsDelayedEditor() throws {
        let store = makeStore()
        let effect = TestAudioUnit.plugin("Echo", 10)
        let config = MacChannelConfiguration(effects: [effect])
        restore([config])
        let strip = audioEngine.channelStrips[0]
        let echo = try testUnit(strip.effectSlots[0].unit)
        echo.holdEditors = true
        store.currentSession.channels = [config]
        midiEngine.setSessionStore(store)
        midiEngine.controlBindings = [ControlBinding(
            name: "Show Echo",
            input: ControlMIDIInput(messageType: .controlChange, number: 20, channel: nil, sourceName: nil),
            behavior: .momentary,
            actions: [ControlAction(kind: .pluginVisibility, channelId: config.id, pluginId: effect.id, displayName: "Echo")]
        )]

        // The inspector and the pedal refer to one pending window. A controller
        // can send several values above the threshold before coming back down.
        let windows = PluginWindowManager.shared
        var failures = 0
        windows.openEffectEditor(for: strip, effectIndex: 0, channelName: "Pad") { failures += 1 }
        send(0xB0, 20, 116)
        send(0xB0, 20, 127)
        drainMainQueue()
        XCTAssertEqual(echo.editorRequests.count, 1)
        send(0xB0, 20, 0)
        drainMainQueue()

        // An old nil reply must neither warn the user nor dismiss a newer request.
        windows.openEffectEditor(for: strip, effectIndex: 0, channelName: "Pad") { failures += 1 }
        let delayed = try XCTUnwrap(echo.editorRequests.first)
        let current = try XCTUnwrap(echo.editorRequests.last)
        delayed(nil)
        drainMainQueue()
        XCTAssertEqual(failures, 0)
        current(nil)
        drainMainQueue()
        XCTAssertEqual(failures, 1)
        XCTAssertFalse(windows.mayHaveUnsavedEdits)
    }

    func testABindingFollowsItsPluginNotItsPosition() throws {
        let store = makeStore()
        let first = TestAudioUnit.plugin("First", 10), second = TestAudioUnit.plugin("Second", 10)
        let channel = MacChannelConfiguration(effects: [first, second])
        restore([channel])
        store.currentSession.channels = [channel]
        store.currentSession.channels[0].effects.reverse()
        midiEngine.setSessionStore(store)
        midiEngine.controlBindings = [ControlBinding(
            name: "Second",
            input: ControlMIDIInput(messageType: .controlChange, number: 20, channel: nil, sourceName: nil),
            behavior: .momentary,
            actions: [ControlAction(kind: .pluginEnabled, channelId: channel.id, pluginId: second.id, displayName: "Second")]
        )]

        send(0xB0, 20, 0)
        drainMainQueue()
        let strip = audioEngine.channelStrips[0]
        XCTAssertEqual(try strip.effectSlots.map { try testUnit($0.unit).shouldBypassEffect }, [false, true])
    }

    // MARK: - Sources

    func testFallbackOnlyWhileTheSavedSourceIsNotConnected() throws {
        restore([playable { $0.midiSourceName = "Nord" }])

        midiEngine.setConnectedSources([
            MacMIDISourceInfo(endpoint: 1, name: "Nord", isConnected: true),
            MacMIDISourceInfo(endpoint: 2, name: "Launchkey", isConnected: true),
        ])
        drainMainQueue()
        XCTAssertFalse(midiEngine.isSourceMissing("Nord"))
        send(0x90, 60, 100, from: "Launchkey")
        XCTAssertEqual(try received(), [], "Another keyboard must not play a channel reserved for a connected one")

        midiEngine.setConnectedSources([MacMIDISourceInfo(endpoint: 3, name: "Nord MIDI 1", isConnected: true)])
        drainMainQueue()
        XCTAssertTrue(midiEngine.isSourceMissing("Nord"))
        XCTAssertFalse(midiEngine.isSourceMissing(nil))
        send(0x90, 62, 100, from: "Nord MIDI 1")
        XCTAssertEqual(try received(), [[0x90, 62, 100]])
    }
}
