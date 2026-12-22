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
        Thread.detachNewThread { [self] in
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

    // MARK: - Control Bindings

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
