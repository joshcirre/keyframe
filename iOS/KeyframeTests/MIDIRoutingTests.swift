import AVFoundation
import CoreMIDI
import XCTest

@MainActor
final class MIDIRoutingTests: XCTestCase {
    private struct Sent: Equatable {
        let strip: Int
        let bytes: [UInt8]
    }

    private var defaults: UserDefaults!
    private var suiteName: String!
    private var directory: URL!
    private var sessionStore: SessionStore!
    private let audioEngine = AVAudioEngine()
    private var sent: [Sent] = []

    override func setUp() async throws {
        suiteName = "MIDIRoutingTests-\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suiteName)
        directory = FileManager.default.temporaryDirectory.appending(path: suiteName)
        sessionStore = SessionStore(directory: directory)
        sent = []
    }

    override func tearDown() async throws {
        defaults.removePersistentDomain(forName: suiteName)
        try? FileManager.default.removeItem(at: directory)
    }

    // MARK: - Helpers

    private func makeStrips(_ count: Int) -> [ChannelStrip] {
        (0..<count).map { index in
            let strip = ChannelStrip(engine: audioEngine, index: index, pluginLoader: { _, _ in })
            strip.midiSourceName = nil
            strip.scaleFilterEnabled = false
            return strip
        }
    }

    private func makeEngine(_ strips: [ChannelStrip]) -> MIDIEngine {
        let engine = MIDIEngine(defaults: defaults, sessionStore: sessionStore)
        engine.testOutput = .init(strips: strips) { [unowned self] strip, bytes in
            sent.append(Sent(strip: strip.index, bytes: bytes))
        }
        engine.updateSourceNames([1: "Keys", 2: "Pads"])
        return engine
    }

    private func play(_ engine: MIDIEngine, _ status: UInt8, _ data1: UInt8, _ data2: UInt8 = 0, from endpoint: MIDIEndpointRef = 1) {
        engine.receive([.init(status: status, data1: data1, data2: data2)], from: endpoint)
    }

    /// Note-ons minus note-offs for each strip, channel and note. That is what stays sounding on
    /// a synth that starts a voice for every note-on.
    private var heldNotes: [[Int]: Int] {
        var held: [[Int]: Int] = [:]
        for message in sent {
            let key = [message.strip, Int(message.bytes[0] & 0x0F), Int(message.bytes[1])]
            switch message.bytes[0] & 0xF0 {
            case 0x90: held[key, default: 0] += 1
            case 0x80: held[key, default: 0] -= 1
            default: break
            }
        }
        return held.filter { $0.value != 0 }
    }

    private var pedals: [[UInt8]] {
        sent.filter { $0.bytes[0] == 0xB0 && [64, 66].contains($0.bytes[1]) }.map { Array($0.bytes.dropFirst()) }
    }

    private func noteOns(strip: Int = 0) -> [UInt8] {
        sent.filter { $0.strip == strip && $0.bytes[0] & 0xF0 == 0x90 }.map { $0.bytes[1] }
    }

    private func configureChordPad(_ engine: MIDIEngine, _ mode: ChordPadPerformanceMode) {
        engine.chordPadSourceName = "Pads"
        engine.chordZoneChannel = 0
        engine.singleNoteZoneChannel = 0
        engine.chordPadPerformanceMode = mode
    }

    // MARK: - Scale

    func testSnapToScaleForEveryNoteRootAndScale() {
        for scale in ScaleType.allCases {
            for root in 0..<12 {
                let candidates = ScaleEngine.scaleNotes(root: root, scale: scale).map(Int.init)
                for note in 0...127 {
                    let snapped = Int(ScaleEngine.snapToScale(note: UInt8(note), root: root, scale: scale))
                    let nearest = candidates.map { abs($0 - note) }.min()
                    XCTAssertTrue(candidates.contains(snapped), "\(note) in \(root) \(scale)")
                    XCTAssertEqual(abs(snapped - note), nearest, "\(note) in \(root) \(scale)")
                }
            }
        }
    }

    // MARK: - Settings

    func testSettingsSurviveReload() {
        defaults.set("Helix", forKey: "midiOutputDestination")
        defaults.set(5, forKey: "externalMIDIChannel")
        defaults.set(true, forKey: "externalTempoSyncEnabled")
        defaults.set(77, forKey: "tapTempoCC")

        for _ in 0..<2 {
            let engine = MIDIEngine(defaults: defaults, sessionStore: sessionStore)
            XCTAssertEqual(engine.externalMIDIChannel, 5)
            XCTAssertTrue(engine.isExternalTempoSyncEnabled)
            XCTAssertEqual(engine.tapTempoCC, 77)

            engine.flushPendingSettings()
            XCTAssertEqual(defaults.string(forKey: "midiOutputDestination"), "Helix")
            XCTAssertTrue(defaults.bool(forKey: "externalTempoSyncEnabled"))
            XCTAssertEqual(defaults.integer(forKey: "tapTempoCC"), 77)
        }
    }

    func testChangingAnotherSettingKeepsOfflineDestination() {
        defaults.set("Helix", forKey: "midiOutputDestination")
        let engine = MIDIEngine(defaults: defaults, sessionStore: sessionStore)
        XCTAssertEqual(engine.offlineDestinationName, "Helix")
        engine.tapTempoCC = 80
        engine.flushPendingSettings()
        XCTAssertEqual(engine.offlineDestinationName, "Helix")
        XCTAssertEqual(defaults.string(forKey: "midiOutputDestination"), "Helix")
        XCTAssertEqual(defaults.integer(forKey: "tapTempoCC"), 80)
    }

    func testChoosingNoDestinationIsRemembered() {
        defaults.set("Helix", forKey: "midiOutputDestination")
        let engine = MIDIEngine(defaults: defaults, sessionStore: sessionStore)
        engine.selectedDestinationEndpoint = nil
        XCTAssertNil(engine.offlineDestinationName)
        engine.flushPendingSettings()
        XCTAssertNil(defaults.string(forKey: "midiOutputDestination"))
    }

    func testSettingsAreSavedAfterADelay() async throws {
        let engine = MIDIEngine(defaults: defaults, sessionStore: sessionStore)
        engine.chordPadStrumIntervalMs = 40
        XCTAssertNil(defaults.object(forKey: "chordPadStrumIntervalMs"))
        try await Task.sleep(for: .seconds(1))
        XCTAssertEqual(defaults.double(forKey: "chordPadStrumIntervalMs"), 40)
    }

    // MARK: - Transpose

    func testNotesTransposedOutOfRangeAreDroppedAndBalanced() {
        let strips = makeStrips(2)
        strips[1].octaveTranspose = 1
        let engine = makeEngine(strips)

        play(engine, 0x90, 120, 100)
        XCTAssertEqual(sent, [Sent(strip: 0, bytes: [0x90, 120, 100])])
        play(engine, 0x80, 120)
        XCTAssertEqual(heldNotes, [:])
        XCTAssertFalse(engine.hasActiveNoteState)

        sent = []
        strips[1].octaveTranspose = -1
        play(engine, 0x90, 5, 100)
        XCTAssertEqual(noteOns(strip: 1), [])
        play(engine, 0x80, 5)
        XCTAssertEqual(heldNotes, [:])
        XCTAssertFalse(engine.hasActiveNoteState)
    }

    func testSongAndOctaveTransposeAreCombinedBeforeTheRangeCheck() {
        let strips = makeStrips(1)
        strips[0].octaveTranspose = -1
        let engine = makeEngine(strips)
        engine.currentTransposeSemitones = 5
        play(engine, 0x90, 125, 100)
        XCTAssertEqual(noteOns(), [118])
    }

    func testEveryTransposedNoteStaysInRangeAndBalanced() {
        let strips = makeStrips(1)
        let engine = makeEngine(strips)
        for octave in -3...3 {
            for semitones in [-6, 0, 6] {
                strips[0].octaveTranspose = octave
                engine.currentTransposeSemitones = semitones
                for note: UInt8 in 0...127 {
                    play(engine, 0x90, note, 100)
                    play(engine, 0x80, note)
                }
            }
        }
        XCTAssertTrue(sent.allSatisfy { $0.bytes[1] <= 127 })
        XCTAssertEqual(heldNotes, [:])
        XCTAssertFalse(engine.hasActiveNoteState)
    }

    // MARK: - Note ledger

    func testSharedOutputNoteIsReleasedByTheLastHolder() {
        let strips = makeStrips(1)
        strips[0].scaleFilterEnabled = true
        let engine = makeEngine(strips)

        // C# and C both sound as C in C major
        play(engine, 0x90, 60, 100)
        play(engine, 0x90, 61, 100)
        // The second one starts the note again, without leaving two voices
        XCTAssertEqual(sent.map(\.bytes), [[0x90, 60, 100], [0x80, 60, 0], [0x90, 60, 100]])
        play(engine, 0x90, 61, 100)  // Duplicate must not release the C that is still held
        XCTAssertEqual(heldNotes, [[0, 0, 60]: 1])

        sent = []
        play(engine, 0x80, 61)
        XCTAssertEqual(sent, [])
        play(engine, 0x80, 60)
        XCTAssertEqual(sent, [Sent(strip: 0, bytes: [0x80, 60, 0])])
        XCTAssertFalse(engine.hasActiveNoteState)
    }

    func testEveryStartedVoiceIsReleased() async throws {
        for mode in ChordPadPerformanceMode.allCases {
            sent = []
            let strips = makeStrips(1)
            strips[0].isChordPadTarget = true
            strips[0].isSingleNoteTarget = true
            let engine = makeEngine(strips)
            configureChordPad(engine, mode)
            engine.chordPadStrumIntervalMs = 5
            engine.currentBPM = 1  // Keeps the arp timer out of the way
            engine.chordMapping.secondaryZoneEnabled = true
            engine.chordMapping.secondaryButtonMap = [70: 1]

            play(engine, 0x90, 48, 100, from: 1)  // Already holds the C of the chord
            play(engine, 0x90, 36, 100, from: 2)
            play(engine, 0x90, 70, 100, from: 2)
            for _ in 0..<4 { engine.advanceArp(for: "Pads|0|36", velocity: 100) }
            try await Task.sleep(for: .milliseconds(60))
            XCTAssertTrue(heldNotes.values.allSatisfy { $0 == 1 }, "\(mode)")

            play(engine, 0x80, 36, from: 2)
            play(engine, 0x80, 70, from: 2)
            XCTAssertEqual(heldNotes, [[0, 0, 48]: 1], "\(mode)")
            play(engine, 0x90, 36, 100, from: 2)
            engine.releaseAllNotes()
            XCTAssertEqual(heldNotes, [:], "\(mode)")
        }
    }

    func testNoteOffNeverReleasesAnotherSourcesNote() {
        let engine = makeEngine(makeStrips(1))
        play(engine, 0x90, 60, 100, from: 1)
        play(engine, 0x80, 60, from: 2)
        XCTAssertEqual(heldNotes, [[0, 0, 60]: 1])
    }

    func testNoteOffOnAnotherChannelStillMatchesTheSameSource() {
        let engine = makeEngine(makeStrips(1))
        play(engine, 0x91, 60, 100)
        play(engine, 0x80, 60)
        XCTAssertEqual(heldNotes, [:])
    }

    // MARK: - Panic

    func testPanicActsWithNothingTracked() {
        let engine = makeEngine(makeStrips(2))
        XCTAssertFalse(engine.hasActiveNoteState)
        engine.panicAllNotesOff()

        for strip in 0..<2 {
            for channel: UInt8 in 0..<16 {
                let controllers = sent.filter { $0.strip == strip && $0.bytes[0] == 0xB0 | channel }.map(\.bytes)
                XCTAssertEqual(controllers.map { $0[1] }, [64, 66, 123, 120])
                XCTAssertTrue(controllers.allSatisfy { $0[2] == 0 })
            }
        }
    }

    func testPanicSendsNoteOffsFirstAndClearsLedgers() {
        let engine = makeEngine(makeStrips(1))
        play(engine, 0x92, 60, 100)
        sent = []
        engine.panicAllNotesOff()
        XCTAssertEqual(sent.first, Sent(strip: 0, bytes: [0x82, 60, 0]))
        XCTAssertFalse(engine.hasActiveNoteState)

        sent = []
        play(engine, 0x82, 60)
        XCTAssertEqual(sent, [])
    }

    func testReleaseAllNotesLetsTailsRing() {
        let engine = makeEngine(makeStrips(1))
        play(engine, 0x90, 60, 100)
        sent = []
        engine.releaseAllNotes()
        XCTAssertEqual(sent, [Sent(strip: 0, bytes: [0x80, 60, 0])])
        XCTAssertFalse(engine.hasActiveNoteState)
    }

    func testPanicCancelsStrumAndArp() async throws {
        for mode in [ChordPadPerformanceMode.strum, .arp] {
            let strips = makeStrips(1)
            strips[0].isChordPadTarget = true
            let engine = makeEngine(strips)
            configureChordPad(engine, mode)
            engine.chordPadStrumIntervalMs = 40
            engine.chordPadArpRate = .sixteenth
            engine.currentBPM = 300

            play(engine, 0x90, 36, 100, from: 2)
            engine.panicAllNotesOff()
            sent = []
            try await Task.sleep(for: .seconds(0.3))
            XCTAssertEqual(sent, [], "\(mode)")
            XCTAssertFalse(engine.hasActiveNoteState)
        }
    }

    // MARK: - Sources

    func testDisconnectReleasesNotesAndSustainOfThatSourceOnly() {
        let engine = makeEngine(makeStrips(1))
        play(engine, 0x90, 60, 100, from: 1)
        play(engine, 0xB0, 64, 127, from: 1)
        play(engine, 0x90, 67, 100, from: 2)
        sent = []

        engine.updateSourceNames([2: "Pads"])
        XCTAssertEqual(sent, [
            Sent(strip: 0, bytes: [0x80, 60, 0]),
            Sent(strip: 0, bytes: [0xB0, 64, 0])
        ])

        // Packets still in flight from the missing source are ignored
        sent = []
        play(engine, 0x90, 62, 100, from: 1)
        XCTAssertEqual(sent, [])
    }

    func testDisconnectKeepsSustainHeldByAnotherSource() {
        let engine = makeEngine(makeStrips(1))
        play(engine, 0xB0, 64, 127, from: 1)
        play(engine, 0xB0, 64, 127, from: 2)
        sent = []
        engine.updateSourceNames([2: "Pads"])
        XCTAssertEqual(sent, [])
        engine.updateSourceNames([:])
        XCTAssertEqual(sent, [Sent(strip: 0, bytes: [0xB0, 64, 0])])
    }

    func testReconnectUnderANewEndpointReleasesHeldNotes() {
        let engine = makeEngine(makeStrips(1))
        play(engine, 0x90, 60, 100, from: 1)
        engine.updateSourceNames([2: "Pads", 9: "Keys"])
        XCTAssertEqual(heldNotes, [:])
    }

    // MARK: - Pedals

    func testPedalComesUpAfterRoutingChanges() {
        let changes: [(MIDIEngine, ChannelStrip) -> Void] = [
            { $1.midiSourceName = "Pads" },
            { $1.midiSourceName = "__none__" },
            { $1.midiChannel = 5 },
            { engine, _ in engine.chordPadSourceName = "Keys" },
            { engine, _ in engine.isCCLearningMode = true }
        ]
        for (index, change) in changes.enumerated() {
            for cc: UInt8 in [64, 66] {
                sent = []
                let strips = makeStrips(1)
                let engine = makeEngine(strips)
                play(engine, 0xB0, cc, 127)
                change(engine, strips[0])
                play(engine, 0xB0, cc, 0)
                XCTAssertEqual(pedals, [[cc, 127], [cc, 0]], "change \(index)")

                // It no longer belongs to this source
                play(engine, 0xB0, cc, 90)
                XCTAssertEqual(pedals.count, 2, "change \(index)")
            }
        }
    }

    func testFurthestPedalWinsAndHalfPedalValuesAreKept() {
        let engine = makeEngine(makeStrips(1))
        play(engine, 0xB0, 64, 50, from: 1)
        play(engine, 0xB0, 64, 30, from: 2)   // Hidden by the other source
        play(engine, 0xB0, 64, 90, from: 2)
        play(engine, 0xB0, 64, 90, from: 2)
        play(engine, 0xB0, 64, 0, from: 2)    // Falls back to the other source
        play(engine, 0xB0, 64, 41, from: 1)
        play(engine, 0xB0, 64, 0, from: 1)
        XCTAssertEqual(pedals, [[64, 50], [64, 90], [64, 50], [64, 41], [64, 0]])

        // Unplugging does the same
        sent = []
        play(engine, 0xB0, 64, 100, from: 1)
        play(engine, 0xB0, 64, 40, from: 2)
        engine.updateSourceNames([2: "Pads"])
        XCTAssertEqual(pedals, [[64, 100], [64, 40]])
    }

    func testEachChannelOfASourceHasItsOwnPedal() {
        let strips = makeStrips(2)
        strips[0].midiChannel = 1
        strips[1].midiChannel = 2
        let engine = makeEngine(strips)
        play(engine, 0xB0, 64, 127)
        play(engine, 0xB1, 64, 80)
        play(engine, 0xB1, 64, 0)
        XCTAssertEqual(sent, [
            Sent(strip: 0, bytes: [0xB0, 64, 127]),
            Sent(strip: 1, bytes: [0xB0, 64, 80]),
            Sent(strip: 1, bytes: [0xB0, 64, 0])
        ])

        engine.updateSourceNames([2: "Pads"])
        XCTAssertEqual(sent.last, Sent(strip: 0, bytes: [0xB0, 64, 0]))
    }

    func testExpressionMappedToAPedalIsTracked() {
        let engine = makeEngine(makeStrips(1))
        engine.expressionAxes = [ExpressionAxisMapping(sourceName: "Pads", inputCC: 11, outputCC: 64)]
        play(engine, 0xB0, 64, 127, from: 1)
        play(engine, 0xB0, 11, 60, from: 2)
        play(engine, 0xB0, 11, 0, from: 2)
        XCTAssertEqual(pedals, [[64, 127]])
        play(engine, 0xB0, 64, 0, from: 1)
        XCTAssertEqual(pedals, [[64, 127], [64, 0]])

        // Unplugged while down
        sent = []
        play(engine, 0xB0, 11, 60, from: 2)
        engine.updateSourceNames([1: "Keys"])
        XCTAssertEqual(pedals, [[64, 60], [64, 0]])

        // Mapping removed while down
        sent = []
        engine.updateSourceNames([1: "Keys", 2: "Pads"])
        play(engine, 0xB0, 11, 60, from: 2)
        engine.expressionAxes = []
        play(engine, 0xB0, 11, 0, from: 2)
        XCTAssertEqual(pedals, [[64, 60], [64, 0]])
    }

    func testInvertedExpressionPedalDoesNotBlinkAtZero() {
        let engine = makeEngine(makeStrips(1))
        engine.expressionAxes = [ExpressionAxisMapping(sourceName: "Pads", inputCC: 11, outputCC: 64, invert: true)]
        play(engine, 0xB0, 11, 0, from: 2)
        play(engine, 0xB0, 11, 0, from: 2)
        play(engine, 0xB0, 11, 127, from: 2)
        XCTAssertEqual(pedals, [[64, 127], [64, 0]])
    }

    func testPedalRampStopsWhenReleasedForGood() {
        for release in [{ (engine: MIDIEngine) in engine.panicAllNotesOff() }, { $0.updateSourceNames([2: "Pads"]) }] {
            let engine = makeEngine(makeStrips(1))
            engine.expressionAxes = []
            engine.globalExpressionEnabled = true
            engine.globalExpressionSourceName = "Keys"
            engine.globalExpressionInputCC = 11
            engine.globalExpressionOutputCC = 64
            engine.globalExpressionRampTime = 1
            sent = []
            play(engine, 0xB0, 11, 127)
            for _ in 0..<5 { engine.updateRampedValues() }
            XCTAssertGreaterThan(pedals.last?[1] ?? 0, 0)

            release(engine)
            XCTAssertTrue(sent.contains(Sent(strip: 0, bytes: [0xB0, 64, 0])))
            sent = []
            for _ in 0..<5 { engine.updateRampedValues() }
            XCTAssertEqual(sent, [])
        }
    }

    func testRampedPedalComesUpWhateverHeldIt() {
        func rampedEngine(rampTime: Double = 1) -> MIDIEngine {
            let engine = makeEngine(makeStrips(1))
            engine.expressionAxes = []
            engine.globalExpressionEnabled = true
            engine.globalExpressionSourceName = "Keys"
            engine.globalExpressionInputCC = 11
            engine.globalExpressionOutputCC = 64
            engine.globalExpressionRampTime = rampTime
            sent = []
            return engine
        }
        func settle(_ engine: MIDIEngine) { for _ in 0..<120 { engine.updateRampedValues() } }

        // Two channels feed one ramp
        var engine = rampedEngine()
        play(engine, 0xB1, 11, 127)
        settle(engine)
        play(engine, 0xB2, 11, 0)
        play(engine, 0xB1, 11, 0)
        settle(engine)
        XCTAssertEqual(pedals.last, [64, 0])

        // Ramp turned on while the pedal is down
        engine = rampedEngine(rampTime: 0)
        play(engine, 0xB0, 11, 127)
        engine.globalExpressionRampTime = 1
        play(engine, 0xB0, 11, 0)
        settle(engine)
        XCTAssertEqual(pedals, [[64, 127], [64, 0]])

        // Settings changed while the ramp holds the pedal
        for change in [{ (engine: MIDIEngine) in engine.globalExpressionOutputCC = 1 },
                       { $0.globalExpressionEnabled = false }, { $0.globalExpressionRampTime = 0 }] {
            engine = rampedEngine()
            play(engine, 0xB0, 11, 127)
            settle(engine)
            XCTAssertGreaterThan(pedals.last?[1] ?? 0, 120)
            change(engine)
            XCTAssertEqual(pedals.last, [64, 0])
        }
    }

    func testInvertedRampStaysUpAfterPanic() {
        let engine = makeEngine(makeStrips(1))
        engine.expressionAxes = []
        engine.globalExpression2Enabled = true
        engine.globalExpression2Invert = true
        engine.globalExpressionSourceName = "Keys"
        engine.globalExpression2InputCC = 11
        engine.globalExpression2OutputCC = 64
        engine.globalExpression2RampTime = 1
        play(engine, 0xB0, 11, 0)
        for _ in 0..<60 { engine.updateRampedValues() }
        engine.panicAllNotesOff()
        sent = []
        play(engine, 0xB0, 11, 125)
        for _ in 0..<60 { engine.updateRampedValues() }
        XCTAssertLessThanOrEqual(pedals.map { $0[1] }.max() ?? 0, 2)
    }

    func testPanicForgetsPedals() {
        let engine = makeEngine(makeStrips(1))
        play(engine, 0xB0, 64, 127, from: 1)
        engine.panicAllNotesOff()
        sent = []
        play(engine, 0xB0, 64, 60, from: 2)
        play(engine, 0xB0, 64, 0, from: 2)
        XCTAssertEqual(pedals, [[64, 60], [64, 0]])
    }

    func testMappedPedalIsConsumed() {
        let strips = makeStrips(1)
        let engine = makeEngine(strips)
        sessionStore.currentSession.channels = [ChannelConfiguration(id: strips[0].id)]
        sessionStore.currentSession.controlBindings = [ControlBinding(
            name: "Pedal",
            input: ControlMIDIInput(messageType: .controlChange, number: 64),
            behavior: .continuous,
            actions: [ControlAction(kind: .channelVolume, channelId: strips[0].id, displayName: "Volume")]
        )]
        play(engine, 0xB0, 64, 127)
        play(engine, 0xB0, 64, 0)
        XCTAssertEqual(sent, [])
        XCTAssertEqual(strips[0].volume, 0)
    }

    // MARK: - Triggers

    func testMatchedSongTriggerDoesNotSound() {
        let engine = makeEngine(makeStrips(1))
        engine.onSongTrigger = { note, _, _ in note == 24 }

        play(engine, 0x91, 24, 100)
        play(engine, 0x81, 24)
        XCTAssertEqual(sent, [])
        XCTAssertFalse(engine.hasActiveNoteState)

        play(engine, 0x90, 60, 100)
        XCTAssertEqual(noteOns(), [60])
    }

    func testSongTriggerRunsBeforeTheNextNote() {
        let engine = makeEngine(makeStrips(1))
        engine.onSongTrigger = { [unowned engine] note, _, _ in
            guard note == 24 else { return false }
            engine.currentTransposeSemitones = 2
            return true
        }
        engine.receive([
            .init(status: 0x90, data1: 24, data2: 100),
            .init(status: 0x90, data1: 60, data2: 100)
        ], from: 1)
        XCTAssertEqual(noteOns(), [62])
    }

    func testProgramChangeCallback() {
        let engine = makeEngine(makeStrips(1))
        var received: [String] = []
        engine.onProgramChange = { program, channel, source in
            received.append("\(program) \(channel) \(source ?? "?")")
            return true
        }
        play(engine, 0xC4, 12)
        XCTAssertEqual(received, ["12 5 Keys"])
        XCTAssertEqual(sent, [])
    }

    // MARK: - Pressure and controllers

    func testPressureReachesStripsThatAcceptTheSource() {
        let strips = makeStrips(3)
        strips[1].midiSourceName = "Pads"
        strips[2].midiSourceName = "__none__"
        strips[0].octaveTranspose = 1
        let engine = makeEngine(strips)

        play(engine, 0x93, 60, 100)
        sent = []
        play(engine, 0xD3, 90)
        play(engine, 0xA3, 60, 70)
        XCTAssertEqual(sent, [
            Sent(strip: 0, bytes: [0xD3, 90]),
            Sent(strip: 0, bytes: [0xA3, 72, 70])  // The note that sounds, not the key played
        ])
    }

    func testOrdinaryCCsStayOnChannelOne() {
        let engine = makeEngine(makeStrips(1))
        play(engine, 0xB5, 1, 64)
        XCTAssertEqual(sent, [Sent(strip: 0, bytes: [0xB0, 1, 64])])
    }

    // MARK: - ChordPad

    func testArpAdvancesOncePerTickForEveryTarget() {
        for targetCount in 1...3 {
            sent = []
            let strips = makeStrips(targetCount)
            strips.forEach { $0.isChordPadTarget = true }
            let engine = makeEngine(strips)
            configureChordPad(engine, .arp)
            engine.currentBPM = 1  // Keeps the timer out of the way

            play(engine, 0x90, 36, 100, from: 2)
            for _ in 0..<3 {
                engine.advanceArp(for: "Pads|0|36", velocity: 100)
            }
            for strip in 0..<targetCount {
                XCTAssertEqual(noteOns(strip: strip), [48, 52, 55, 48], "\(targetCount) targets")
            }

            play(engine, 0x80, 36, from: 2)
            XCTAssertEqual(heldNotes, [:])
            XCTAssertFalse(engine.hasActiveNoteState)
        }
    }

    func testSecondaryZoneSharesReferenceCounting() {
        let strips = makeStrips(1)
        strips[0].isChordPadTarget = true
        strips[0].isSingleNoteTarget = true
        let engine = makeEngine(strips)
        configureChordPad(engine, .hit)
        engine.chordMapping.secondaryZoneEnabled = true
        engine.chordMapping.secondaryButtonMap = [70: 1]

        play(engine, 0x90, 36, 100, from: 2)  // C E G
        play(engine, 0x90, 70, 100, from: 2)  // C
        sent.removeAll { $0.bytes[0] == 0x80 }  // The C was started again
        play(engine, 0x80, 70, from: 2)
        XCTAssertFalse(sent.contains { $0.bytes[0] == 0x80 }, "The chord still holds the C")
        play(engine, 0x80, 36, from: 2)
        XCTAssertEqual(sent.filter { $0.bytes[0] == 0x80 }.map { $0.bytes[1] }.sorted(), [48, 52, 55])
        XCTAssertFalse(engine.hasActiveNoteState)
    }

    // MARK: - UMP

    func testUMPWalkSkipsOtherMessageTypes() {
        let words: [UInt32] = [
            0x1090_3C64,                                         // System: 1 word
            0x3016_0090, 0x2090_3C64,                            // SysEx7 whose payload looks like a note
            0x2091_3C64,                                         // Note on
            0x4090_3C00, 0x2090_4064,                            // MIDI 2.0 note: 2 words
            0x5000_0000, 0x2090_0101, 0x2090_0202, 0x2090_0303,  // SysEx8: 4 words
            0x20D2_5000,                                         // Channel pressure
            0x20C3_0700                                          // Program change
        ]
        XCTAssertEqual(MIDIEngine.channelVoiceMessages(in: words), [
            .init(status: 0x91, data1: 0x3C, data2: 0x64),
            .init(status: 0xD2, data1: 0x50, data2: 0),
            .init(status: 0xC3, data1: 0x07, data2: 0)
        ])
    }

    func testTruncatedUMPStopsCleanly() {
        XCTAssertEqual(MIDIEngine.channelVoiceMessages(in: [0x2090_3C64, 0x5000_0000, 0x2090_3C64]).count, 1)
        XCTAssertEqual(MIDIEngine.channelVoiceMessages(in: [UInt32]()), [])
    }

    func testEventListWithSeveralPacketsIsReadInOrder() {
        let size = 2048
        let list = UnsafeMutableRawPointer.allocate(byteCount: size, alignment: 8).bindMemory(to: MIDIEventList.self, capacity: 1)
        defer { list.deallocate() }

        var packet = MIDIEventListInit(list, ._1_0)
        let first: [UInt32] = (0..<40).map { 0x2090_0064 | UInt32($0) << 8 }
        packet = MIDIEventListAdd(list, size, packet, 1, first.count, first)
        packet = MIDIEventListAdd(list, size, packet, 2, 1, [0x2080_0500])

        let messages = MIDIEngine.extractChannelVoiceMessages(from: list)
        XCTAssertEqual(messages.count, 41)
        XCTAssertEqual(messages.dropLast().map(\.data1), Array(0..<40))
        XCTAssertEqual(messages.last, .init(status: 0x80, data1: 5, data2: 0))
    }
}
