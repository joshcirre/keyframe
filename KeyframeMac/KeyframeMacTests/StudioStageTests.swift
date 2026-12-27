import AVFoundation
import KeyframeKit
import KeyframePlayback
import XCTest

/// Capture the exact data and controls handed to the output, without opening
/// the user's speakers or using their MIDI or recording permissions.
@MainActor
final class TestStageOutput: StageOutput {
    var onDeviceChange: (@MainActor () -> Void)?
    var playhead = 0
    var played: [[Data]] = []
    var gains: [Double] = []
    var pans: [Double] = []
    var fade: Double = 0
    var aligned = false
    var silent = true
    var adjustments = 0
    var started = 0
    var fail = false
    var outputUID: String?
    var opening: StageOpening<Void>?
    func prepare(through uid: String?) async throws {
        outputUID = uid
        started += 1
        if fail { throw LibraryError("Unavailable output") }
        if let opening {
            self.opening = nil
            try await opening.wait(seconds: 60, problem: "Test output timed out") { _ in }
        }
    }
    func play(_ tracks: [Data], gains: [Double], pans: [Double], fade: Double, align: Bool) throws {
        played.append(tracks)
        self.gains = gains
        self.pans = pans
        self.fade = fade
        self.aligned = align
        silent = false
    }
    func adjust(_ gains: [Double]) { self.gains = gains; adjustments += 1 }
    func silence() { silent = true }
    func stop() { silent = true }
}

@MainActor
final class StudioStageTests: XCTestCase {
    private func waitFor(_ description: String, timeout: TimeInterval = 12, _ ready: () -> Bool, line: UInt = #line) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while !ready(), Date() < deadline { try await Task.sleep(for: .milliseconds(15)) }
        XCTAssertTrue(ready(), description, line: line)
    }

    func testDeviceOpenTimeoutCancellationAndLateDriverResponse() async throws {
        let blocked = StageOpening<Int>()
        do {
            _ = try await blocked.wait(seconds: 0.05, problem: "Disconnected") { _ in }
            XCTFail("An unresponsive device must return control to Studio.")
        } catch {
            XCTAssertEqual(error.localizedDescription, "Disconnected")
        }
        XCTAssertFalse(blocked.finish(.success(4)))
        let opening = StageOpening<Int>()
        let job = Task {
            try await opening.wait(problem: "Should be canceled") { _ in }
        }
        try await waitFor("Opening") { opening.pending }
        job.cancel()
        do { _ = try await job.value; XCTFail("The wait must be canceled.") }
        catch { XCTAssertTrue(error is CancellationError) }
        XCTAssertFalse(opening.finish(.success(1)))
        let fresh = try await StageOpening<Int>().wait(problem: "Fresh") { request in
            XCTAssertTrue(request.finish(.success(2)))
            XCTAssertFalse(request.finish(.success(3)))
        }
        XCTAssertEqual(fresh, 2)
    }

    func testOutputChangeStopsPlaybackAndRequiresAUserRestart() async throws {
        let rig = try StudioRig()
        defer { rig.close() }
        let output = TestStageOutput()
        let stage = StudioStage(defaults: rig.prefs, output: output)
        let workspace = StudioWorkspace(defaults: rig.prefs, stage: stage)
        workspace.load(try rig.show(), saved: true)
        stage.enter()
        stage.setAdvance(true)
        try await waitFor("Playback") { stage.ready }
        output.onDeviceChange?()
        XCTAssertTrue(output.silent)
        XCTAssertFalse(stage.listening)
        XCTAssertFalse(stage.autoAdvance)
        XCTAssertTrue(stage.message?.contains("audio device changed") == true)
        XCTAssertFalse(workspace.dirty)
        stage.listen()
        try await waitFor("Reconnected output") { stage.ready }
        XCTAssertNil(stage.message)
        XCTAssertEqual(output.played.count, 2)
        stage.close()
    }

    func testChangingListenOutputStopsAndStaysOnThisMac() async throws {
        let rig = try StudioRig()
        defer { rig.close() }
        let sink = TestStageOutput()
        let stage = StudioStage(defaults: rig.prefs, output: sink)
        let studio = StudioWorkspace(defaults: rig.prefs, stage: stage)
        let draft = try rig.show()
        studio.load(draft, saved: true)
        stage.listen()
        try await waitFor("Default output") { stage.ready }
        XCTAssertNil(sink.outputUID)
        let usb = RehearsalOutput(id: "test.usb", name: "My interface")
        stage.selectOutput(usb)
        XCTAssertTrue(sink.silent)
        XCTAssertFalse(stage.listening)
        XCTAssertEqual(sink.started, 1)
        XCTAssertEqual(StudioStage(defaults: rig.prefs, output: TestStageOutput()).rehearsalOutput, usb)
        stage.listen()
        try await waitFor("Selected output") { stage.ready }
        XCTAssertEqual(sink.outputUID, usb.id)
        stage.selectOutput(nil)
        XCTAssertTrue(sink.silent)
        XCTAssertNil(RehearsalOutput.saved(in: rig.prefs))
        XCTAssertFalse(studio.dirty)
        XCTAssertEqual(studio.draft, draft)
        stage.close()
    }

    func testCompareTwoSourcesBeforeApplyingAndReuseOfflineIPadAudio() async throws {
        let rig = try StudioRig()
        defer { rig.close() }
        let archive = StageArchive(root: rig.dir.appending(path: "Checks"))
        let stage = StudioStage(defaults: rig.prefs, output: TestStageOutput(), archive: archive) { stem, storage in
            if case .iPad = stem.source {
                XCTFail("A saved comparison should work away from iPad")
                throw LibraryError("Offline")
            }
            return try await stem.render(using: storage)
        }
        let studio = StudioWorkspace(storage: rig.workspace.storage, defaults: rig.prefs, stage: stage)
        await studio.start()
        let draft = try rig.show()
        studio.load(draft, saved: true)
        studio.selectCue(2)
        stage.enter()
        XCTAssertFalse(studio.canEditSet)
        let cue = try XCTUnwrap(stage.current)
        let layer = try XCTUnwrap(cue.layers.first)
        let candidate = StageChoice(local: StageProgram(.chime))
        let mac = try XCTUnwrap(stage.comparison(candidate, layer: layer, cue: cue, onPad: false))
        let ipad = try XCTUnwrap(stage.comparison(candidate, layer: layer, cue: cue, onPad: true))
        XCTAssertEqual(mac.source, .mac(.init(.chime)))
        guard case .iPad(let id, .instrument(let plugin, _, let recipe)) = ipad.source else {
            return XCTFail("Explicit iPad check cannot fall back to the local instrument")
        }
        XCTAssertEqual(id, rig.tablet.id)
        XCTAssertEqual(plugin, SoundPatch.samplerID)
        XCTAssertEqual(recipe, layer.element.patch)
        XCTAssertEqual(mac.phrase, ipad.phrase)
        let expected = try SoundCheck.render(ipad.phrase, instrument: await InstrumentPatch.sampler(XCTUnwrap(recipe)))
        try await archive.save(expected, stem: ipad, in: draft.id)
        let original = try await stage.audition(ipad, in: draft.id)
        let selected = try await stage.audition(mac, in: draft.id)
        XCTAssertEqual(expected, original)
        XCTAssertEqual(selected.count, original.count)
        XCTAssertNotEqual(selected, original)
        XCTAssertEqual(stage.choice(layer, in: cue), StageChoice())
        XCTAssertEqual(studio.draft, draft)
        XCTAssertFalse(studio.canUndo)
        XCTAssertFalse(studio.dirty)
        stage.leave()
        XCTAssertTrue(studio.canEditSet)
    }

    func testOneUnavailableIPadDoesNotBlockTheOtherSoundsOrTheNextClick() async throws {
        let rig = try StudioRig()
        defer { rig.close() }
        let device = rig.tablet.id
        let cue = try XCTUnwrap(StudioScore(rig.show(), device: rig.tablet).cues.first)
        let phrase = StudioPhrase(cue: cue, layer: cue.layers[0])
        let remote = StageStem(source: .iPad(device, .channel(id: UUID(), revision: "A")), phrase: phrase)
        let next = StageStem(source: .iPad(device, .channel(id: UUID(), revision: "B")), phrase: phrase)
        let mac = StageStem(source: .mac(StageProgram(.chime)), phrase: phrase)
        let storage = rig.workspace.storage
        var requests = StageRequests(paired: [device])
        do {
            _ = try await requests.render(remote, using: storage) { _, _ in throw StudioProbe.Unavailable("Permission ended") }
            XCTFail("Should fail")
        } catch is StudioProbe.Unavailable {}
        do {
            _ = try await requests.render(next, using: storage) { _, _ in XCTFail("Do not ask again"); return Data() }
            XCTFail("Should report the first failure")
        } catch let failure as StudioProbe.Unavailable { XCTAssertEqual(failure.message, "Permission ended") }
        let local = try await requests.render(mac, using: storage) { _, _ in Data([1]) }
        XCTAssertEqual(local, Data([1]))
        var newRequest = StageRequests(paired: [device])
        do {
            _ = try await newRequest.render(next, using: storage) { _, _ in throw LibraryError("Missing plug-in") }
            XCTFail("Should report the missing instrument")
        } catch is LibraryError {}
        let accepted = try await newRequest.render(remote, using: storage) { _, _ in Data([2]) }
        XCTAssertEqual(accepted, Data([2]))
    }

    func testWholeAcousticExampleReopensAndEveryCueAndSoloPlaysWithoutRendering() async throws {
        let rig = try StudioRig(attached: false)
        defer { rig.close() }
        let archive = StageArchive(root: rig.dir.appending(path: "Listen"))
        let builder = StudioStage(defaults: rig.prefs, output: TestStageOutput(), archive: archive)
        let original = StudioWorkspace(defaults: rig.prefs, stage: builder)
        original.tryAcousticSet()
        builder.enter()
        let draft = try XCTUnwrap(original.draft)
        XCTAssertEqual(builder.cues.count, 12)
        XCTAssertTrue(builder.cues.allSatisfy { !$0.isTestChord })
        let plan = PreparationPlan(cues: builder.cues, includeMuted: true, route: builder.route)
        XCTAssertTrue(plan.issues.isEmpty)
        XCTAssertFalse(plan.jobs.contains(where: \.remote))
        builder.prepare(plan, refresh: false)
        // Debug samplers run at very different speeds on shared build hosts.
        // Bound a stalled render while allowing the entire set to make progress.
        while builder.offline.busy {
            let previous = builder.offline.completed
            try await waitFor("Preparing layer \(previous + 1)", timeout: 45) {
                !builder.offline.busy || builder.offline.completed > previous
            }
            if builder.offline.busy && builder.offline.completed == previous {
                builder.close()
                return
            }
        }
        XCTAssertEqual(builder.offline.issues, [])
        XCTAssertEqual(builder.offline.saved.count, plan.jobs.count)
        builder.close()

        let sink = TestStageOutput()
        let stage = StudioStage(defaults: rig.prefs, output: sink, archive: archive) { _, _ in
            XCTFail("Every layer in this set should be available offline")
            throw LibraryError("Unexpected new render")
        }
        let studio = StudioWorkspace(defaults: rig.prefs, stage: stage)
        studio.load(draft, saved: true)
        stage.enter()
        defer { stage.close() }
        XCTAssertTrue(stage.liveBank().missing.isEmpty)
        var pages = 0, solos = 0
        for cue in stage.cues {
            stage.select(cue)
            for page in 0..<stage.pages {
                stage.turnPage(page)
                let context = "\(cue.title) / \(cue.name) / \(page + 1)"
                stage.listen()
                try await waitFor(context) { stage.ready || stage.message != nil }
                XCTAssertNil(stage.message, context)
                let tracks = try XCTUnwrap(sink.played.last)
                XCTAssertEqual(tracks.count, cue.audible.count, context)
                XCTAssertEqual(sink.gains, cue.audible.map { $0.level * stage.level }, context)
                let openingChorus = cue.songIndex == 0 && cue.name == "Chorus" && page == 0
                if openingChorus {
                    add(try StageComparison.checkedMix(tracks, cue: cue, name: "acoustic-chorus"))
                }
                pages += 1
                for layer in cue.layers {
                    stage.listen(only: layer.id)
                    try await waitFor(context) { stage.ready || stage.message != nil }
                    XCTAssertNil(stage.message, context)
                    XCTAssertEqual(sink.played.last?.count, 1)
                    XCTAssertEqual(sink.gains, [(layer.level > 0 ? layer.level : 0.7) * stage.level], context)
                    XCTAssertEqual(sink.pans, [layer.pan], context)
                    let data = try XCTUnwrap(sink.played.last?.first)
                    XCTAssertEqual(data.count, 4 * StudioPhrase(cue: cue, layer: layer, page: page).frames)
                    XCTAssertTrue(data.contains(where: { $0 != 0 }), "\(context) / \(layer.id)")
                    if let index = cue.audible.firstIndex(of: layer), tracks.indices.contains(index) {
                        XCTAssertEqual(data, tracks[index], "\(context) / \(layer.id)")
                        if openingChorus {
                            let part = try XCTUnwrap(layer.element.bloomPart)
                            add(try StageComparison.checkedMix([data], cue: cue, solo: layer,
                                                               name: "acoustic-\(part.rawValue)"))
                        }
                    }
                    solos += 1
                }
                stage.stop()
                sink.played.removeAll()
            }
        }
        XCTAssertGreaterThan(pages, 12)
        XCTAssertEqual(solos, 4 * pages)
        XCTAssertEqual(studio.draft, draft)
        XCTAssertFalse(studio.dirty)
        print("Acoustic set · \(pages) phrase mixes · \(solos) solo checks · \(plan.jobs.count) saved renders")
    }

    func testActualShowAndSoloAndFaderFollowEditsWithoutChangingTheSet() async throws {
        let rig = try StudioRig()
        defer { rig.close() }
        let sink = TestStageOutput()
        let stage = StudioStage(defaults: rig.prefs, output: sink)
        let studio = StudioWorkspace(defaults: rig.prefs, stage: stage)
        let draft = try rig.show()
        studio.load(draft, saved: true)
        studio.selectCue(2)
        stage.enter()
        stage.listen()
        try await waitFor("Cue mix") { stage.ready }
        XCTAssertNil(stage.message)
        XCTAssertTrue(stage.problems.isEmpty)
        let tracks = try XCTUnwrap(sink.played.last)
        XCTAssertEqual(tracks.count, 4)
        XCTAssertTrue(tracks.allSatisfy { $0.contains(where: { $0 != 0 }) })
        XCTAssertEqual(Set(tracks.map(\.count)).count, 1)
        XCTAssertEqual(sink.gains, [0.58,0.39,0.68,0.33].map { $0 * stage.level })
        XCTAssertEqual(stage.cues.count, 23)
        stage.toggleSolo("Chamber strings")
        XCTAssertTrue(sink.silent, "Do not play the full cue under the name of a still-loading solo.")
        XCTAssertEqual(stage.actualTracks, 0)
        try await waitFor("Solo muted part") { stage.ready }
        XCTAssertEqual(sink.played.last?.count, 1)
        XCTAssertEqual(sink.gains, [stage.level * 0.7])
        XCTAssertTrue(sink.aligned)
        stage.toggleSolo("Chamber strings")
        try await waitFor("Return to full mix") { stage.ready }
        XCTAssertEqual(sink.played.last, tracks)
        XCTAssertFalse(studio.dirty)
        let count = sink.played.count
        studio.update { $0.song.setLevel(0.18, for: "Analog pulse", in: 2) }
        try await waitFor("Gain only") { sink.adjustments == 1 }
        XCTAssertEqual(sink.played.count, count)
        XCTAssertEqual(sink.gains[1], 0.18 * stage.level)
        studio.undo()
        try await waitFor("Restored fader") { sink.gains[1] == 0.39 * stage.level }
        let cue = try XCTUnwrap(stage.current)
        let layer = try XCTUnwrap(cue.layers.first)
        stage.assign(StageChoice(local: StageProgram(.chime)), to: layer, in: cue)
        try await waitFor("Changed Mac sound") { stage.ready }
        XCTAssertNotEqual(sink.played.last?.first, tracks.first)
        XCTAssertEqual(studio.draft, draft)
        XCTAssertFalse(studio.dirty)
        XCTAssertTrue(stage.route(layer, in: cue).substitute)
        let reopened = StudioStage(defaults: rig.prefs, output: TestStageOutput())
        XCTAssertEqual(reopened.choice(layer, in: cue).local, StageProgram(.chime))
        stage.assign(StageChoice(), to: layer, in: cue)
        try await waitFor("Restored set program") { stage.ready }
        XCTAssertEqual(sink.played.last, tracks)
        stage.select(try XCTUnwrap(stage.previous))
        try await waitFor("Verse") { stage.ready }
        XCTAssertEqual(studio.cue, 1)
        XCTAssertEqual(sink.played.last?.count, 3)
        stage.select(cue)
        try await waitFor("Return with fade") { stage.ready }
        XCTAssertEqual(sink.fade, 1.5)
        XCTAssertFalse(sink.aligned)
        XCTAssertEqual(studio.draft, draft)
        stage.leave()
        XCTAssertTrue(sink.silent)
        XCTAssertFalse(stage.presented)
        XCTAssertFalse(stage.listening)
    }

    func testNoOutputAfterStopDuringSlowLoadOrOnRejectedOutput() async throws {
        let rig = try StudioRig()
        defer { rig.close() }
        let sink = TestStageOutput()
        let stage = StudioStage(defaults: rig.prefs, output: sink) { stem, _ in
            // Simulate a vendor completion which ignores cancellation.
            try? await Task.sleep(for: .milliseconds(80))
            return Data(repeating: 4, count: 4 * stem.phrase.frames)
        }
        let studio = StudioWorkspace(defaults: rig.prefs, stage: stage)
        studio.load(try rig.show())
        stage.listen()
        try await waitFor("Slow load") { stage.progress?.contains("Rendering") == true }
        stage.stop()
        try await Task.sleep(for: .milliseconds(150))
        XCTAssertEqual(sink.started, 0)
        XCTAssertTrue(sink.played.isEmpty)
        sink.fail = true
        stage.listen()
        try await waitFor("Output unavailable") { stage.message != nil }
        XCTAssertEqual(stage.message, "Unavailable output")
        XCTAssertFalse(stage.listening)
        XCTAssertTrue(sink.silent)
        XCTAssertTrue(sink.played.isEmpty)
    }

    func testMatchedMacAUVersusNativeChannelRemoteAndExplicitSubstitute() throws {
        let rig = try StudioRig()
        defer { rig.close() }
        var pad = rig.tablet
        let program = SoundPatch(preset: "First light", number: 3)
        let unit = try XCTUnwrap(pad.plugins.last)
        var entry = StudioEntry(title: "Native")
        entry.song.elements = [.instrument(unit.id, name: "New", patch: program), .existingChannel("Soft keys")]
        pad.channels[1].soundRevision = "native-state-1"
        let score = try StudioScore(StudioDraft(name: "Test", entries: [entry]), device: pad)
        let cue = try XCTUnwrap(score.cues.first)
        let local = StageRoute(layer: cue.layers[0], choice: .init(), device: pad, installed: [unit])
        XCTAssertEqual(local.source, .mac(StageProgram(unit.id, patch: program)))
        XCTAssertFalse(local.substitute)
        let automatic = StageRoute(layer: cue.layers[0], choice: .init(), device: pad, installed: [])
        XCTAssertNil(automatic.live)
        XCTAssertEqual(automatic.source, .iPad(pad.id, .instrument(plugin: unit.id, version: unit.version, patch: program)))
        let channel = StageRoute(layer: cue.layers[1], choice: .init(), device: pad, installed: [unit])
        XCTAssertNil(channel.live)
        XCTAssertEqual(channel.source, .iPad(pad.id, .channel(id: pad.channels[1].id, revision: "native-state-1")))
        let compare = StageRoute(layer: cue.layers[1], choice: .init(local: .init(.halo), listenOnPad: true),
                                 device: pad, installed: [])
        XCTAssertEqual(compare.live, .init(.halo))
        XCTAssertEqual(compare.source, channel.source)
        let missing = StageRoute(layer: cue.layers[0], choice: .init(local: .init("aumu/Gone/Test")), device: pad, installed: [unit])
        XCTAssertNil(missing.source)
        XCTAssertNotNil(missing.problem)
    }
}

extension StudioStageTests {
    func testOfflineSetReopensWithoutAPairedDeviceAndInvalidatesStaleAudio() async throws {
        let rig = try StudioRig()
        defer { rig.close() }
        let folder = rig.dir.appending(path: "Test sounds")
        let archive = StageArchive(root: folder)
        var pad = rig.tablet
        pad.channels[1].soundRevision = "settings-one"
        pad.publishedAt = .now
        try rig.folder.publish(pad)
        var song = StudioEntry(title: "Remote")
        song.song.key = try MusicalKey("D")
        song.bpm = 87
        song.song.elements = [.existingChannel("Soft keys")]
        song.song.addSection("First")
        song.song.addSection("Return")
        song.song.setLevel(0.42, for: "Soft keys", in: 0)
        song.song.setLevel(0.71, for: "Soft keys", in: 1)
        let set = StudioDraft(name: "Offline", entries: [song])
        let score = try StudioScore(set, device: pad)
        let plan = PreparationPlan(cues: score.cues, includeMuted: true) { layer, _ in
            StageRoute(layer: layer, choice: StageChoice(), device: pad, installed: [])
        }
        XCTAssertEqual(plan.jobs.count, 1, "Fader changes use one render")
        let item = try XCTUnwrap(plan.jobs.first)
        XCTAssertTrue(item.remote)
        let audio = try SoundCheck.render(item.stem.phrase, instrument: await InstrumentPatch.sampler(.init(voice: .felt)))
        let writer = PreparedSounds(archive)
        writer.open(set.id)
        writer.start(plan, refresh: false, paired: [pad.id], storage: rig.workspace.storage) { stem, _ in
            XCTAssertEqual(stem, item.stem)
            return audio
        }
        try await waitFor("Prepared") { !writer.busy }
        XCTAssertEqual(writer.issues, [])
        XCTAssertEqual(writer.saved, [item.key])
        let sink = TestStageOutput()
        let stage = StudioStage(defaults: rig.prefs, output: sink, archive: StageArchive(root: folder)) { _, _ in
            XCTFail("Reopening offline should not contact a device")
            throw LibraryError("The iPad is offline")
        }
        let studio = StudioWorkspace(storage: rig.workspace.storage, defaults: rig.prefs, stage: stage)
        await studio.start()
        studio.load(set, saved: true)
        XCTAssertTrue(studio.reports.paired.isEmpty)
        stage.listen()
        try await waitFor("Reopened audio") { stage.ready || stage.message != nil }
        XCTAssertNil(stage.message)
        XCTAssertEqual(sink.played.last, [audio])
        XCTAssertEqual(sink.gains, [0.42 * stage.level])
        studio.selectCue(1)
        try await waitFor("Same sound, new gain") { sink.gains == [0.71 * stage.level] }
        XCTAssertFalse(studio.dirty)
        stage.stop()
        var edited = pad
        edited.channels[1].soundRevision = "settings-two"
        let revised = try StudioScore(set, device: edited)
        let update = PreparationPlan(cues: revised.cues, includeMuted: true) { layer, _ in
            StageRoute(layer: layer, choice: StageChoice(), device: edited, installed: [])
        }
        XCTAssertNotEqual(update.jobs.first?.key, item.key)
        let obsolete = await archive.audio(update.jobs[0].stem, in: set.id)
        XCTAssertNil(obsolete)
        var changed = set
        changed.entries[0].bpm = 111
        let newCue = try StudioScore(changed, device: pad).cues[0]
        var newStem = item.stem
        newStem = .init(source: newStem.source, phrase: StudioPhrase(cue: newCue, layer: newCue.layers[0]))
        let wrongTempo = await archive.audio(newStem, in: set.id)
        XCTAssertNil(wrongTempo)

        let file = folder.appending(path: set.id.uuidString + "/" + item.key + ".pcm")
        var bytes = try Data(contentsOf: file)
        let swapped = StageStem(source: .mac(StageProgram(.chime)), phrase: item.stem.phrase)
        let other = folder.appending(path: set.id.uuidString + "/" + swapped.fileKey + ".pcm")
        try bytes.write(to: other)
        let wrongInstrument = await archive.audio(swapped, in: set.id)
        XCTAssertNil(wrongInstrument)
        let inventory = await archive.inventory(set.id)
        XCTAssertEqual(inventory.valid, [item.key])
        XCTAssertEqual(inventory.damaged, [swapped.fileKey])
        bytes[bytes.count - 31] ^= 0x40
        try bytes.write(to: file)
        let damaged = await archive.audio(item.stem, in: set.id)
        XCTAssertNil(damaged)
        let reopened = PreparedSounds(archive)
        reopened.open(set.id)
        try await waitFor("Detected damaged audio before playback") { reopened.damaged.count == 2 }
        XCTAssertTrue(reopened.saved.isEmpty)
        reopened.start(plan, refresh: false, paired: [], storage: rig.workspace.storage) { _, _ in
            XCTFail("No pairing, no request")
            return audio
        }
        try await waitFor("Offline repair unavailable") { !reopened.busy }
        XCTAssertFalse(reopened.issues.isEmpty)
        XCTAssertTrue(reopened.saved.isEmpty)
        reopened.start(plan, refresh: false, paired: [pad.id], storage: rig.workspace.storage) { _, _ in audio }
        try await waitFor("Repaired only the needed file") { !reopened.busy }
        XCTAssertEqual(reopened.saved, [item.key])
        XCTAssertEqual(reopened.damaged, [swapped.fileKey])
        let repaired = await archive.audio(item.stem, in: set.id)
        XCTAssertEqual(repaired, audio)
        await stage.clearRenders()
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: other.path))
        XCTAssertEqual(studio.draft, set)
        stage.listen()
        try await waitFor("No saved sound") { stage.message != nil }
        XCTAssertTrue(stage.message?.contains("Pair") == true)
        XCTAssertTrue(sink.silent)
    }

    func testLiveBankPreloadsOnceButKeepsDifferentSlotsSeparate() throws {
        let rig = try StudioRig()
        defer { rig.close() }
        let stage = rig.workspace.stage
        rig.workspace.load(try rig.show())
        stage.enter()
        let bank = stage.liveBank()
        XCTAssertEqual(bank.scenes.count, 23)
        XCTAssertEqual(bank.programs.count, 5)
        XCTAssertTrue(bank.hasBloom)
        XCTAssertFalse(bank.hasKeyboard)
        XCTAssertTrue(bank.missing.isEmpty)
        var entry = StudioEntry(title: "Slot count")
        for n in 1...2 {
            var part = KeyframeKit.Element.instrument(SoundPatch.samplerID, name: "Pad \(n)", patch: .init(voice: .halo))
            part.setPart(.pad)
            part.bloomSlot = n
            _ = try entry.song.addLayer(part, in: 0)
        }
        var copy = entry
        _ = try copy.song.addLayer(.existingChannel("Island"), in: 0)
        rig.workspace.load(StudioDraft(name: "Test", entries: [copy]))
        stage.enter()
        let split = stage.liveBank()
        XCTAssertEqual(split.programs.count, 2)
        XCTAssertEqual(split.missing.first?.layer.id, "Island")
        stage.goLive(StageInputs(guitar: true))
        XCTAssertFalse(stage.live.active)
        XCTAssertNotNil(stage.live.failure)
        stage.stop()
    }

    func testEmptyMixStaysSilentAndAutomaticPlaybackStopsAtEnd() async throws {
        let rig = try StudioRig()
        defer { rig.close() }
        var song = StudioEntry(title: "Brief")
        song.bpm = 240
        song.song.timeSignature = "2/4"
        song.song.addSection("Silence")
        song.song.addSection("Sound")
        let part = KeyframeKit.Element.instrument(SoundPatch.samplerID, name: "Warm", patch: .init(voice: .halo))
        _ = try song.song.addLayer(part, in: 1)
        song.song.setLevel(nil, for: part.name, in: 0)
        let sink = TestStageOutput()
        let stage = StudioStage(defaults: rig.prefs, output: sink) { stem, _ in Data(repeating: 1, count: stem.phrase.frames * 4) }
        let studio = StudioWorkspace(defaults: rig.prefs, stage: stage)
        studio.load(StudioDraft(name: "Timing", entries: [song]), saved: true)
        stage.enter()
        stage.setAdvance(true)
        try await waitFor("Silence") { stage.ready }
        XCTAssertEqual(sink.started, 0)
        XCTAssertTrue(sink.silent)
        XCTAssertTrue(sink.played.isEmpty)
        try await waitFor("End of set") { !stage.listening && stage.message == "End of set" }
        XCTAssertEqual(sink.played.count, 1)
        XCTAssertTrue(sink.silent)
        XCTAssertEqual(studio.cue, 1)
        XCTAssertFalse(studio.dirty)
    }
}

extension StudioStageTests {
    func testDirectMacInstrumentIsValidatedAndRoutesKeysWithRelease() async throws {
        let description = TestAudioUnit.description(0x74657331, type: kAudioUnitType_MusicDevice)
        AUAudioUnit.registerSubclass(TestAudioUnit.self, as: description, name: "Keyframe: Test keys", version: 1)
        let id = DeviceInventory.Plugin.Codes(type: description.componentType, subtype: description.componentSubType,
                                              manufacturer: description.componentManufacturer).id
        let plugin = DeviceInventory.Plugin(id: id, name: "Test keys", manufacturer: "Keyframe", kind: .instrument)
        let choice = StudioSound(.mac(id))
        XCTAssertNil(choice.makeLayer(on: nil, guitar: false))
        let layer = try XCTUnwrap(choice.makeLayer(on: nil, guitar: false, mac: [plugin]))
        XCTAssertEqual(layer.plugin, id)
        let program = StageProgram(id)
        let node = try await program.load()
        let au = try XCTUnwrap(node.auAudioUnit as? TestAudioUnit)
        XCTAssertTrue(InstrumentCatalog.report(au, plugin: plugin).receivesMIDI)
        var entry = StudioEntry(title: "Live")
        entry.song.playedKey = try MusicalKey("D")
        entry.song.key = try MusicalKey("G")
        entry.song.elements = [layer]
        var second = StudioEntry(entry.song)
        second.key = try MusicalKey("C")
        let cues = try StudioScore(StudioDraft(name: "Check", entries: [entry, second])).cues
        let engine = AVAudioEngine()
        let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 48000, channels: 2))
        try engine.enableManualRenderingMode(.offline, format: format, maximumFrameCount: 128)
        let bank = try MacStageGraph(engine: engine, instruments: [node], guitar: false)
        try bank.recall(cues[0], routes: [.init(0, cues[0].layers[0])], fade: 0, now: 0)
        try bank.start()
        defer { bank.stop() }
        bank.keyboard(0x9F, 62, 100)
        XCTAssertEqual(au.receivedMIDI.last, [0x90,67,100])
        bank.keyboard(0xBF, 64, 127)
        try bank.recall(cues[1], routes: [.init(0, cues[1].layers[0])], fade: 0, now: 1)
        XCTAssertTrue(au.receivedMIDI.contains([0xB0,64,0]))
        XCTAssertTrue(au.receivedMIDI.contains([0x80,67,0]))
        bank.keyboard(0x91, 62, 80)
        XCTAssertEqual(au.receivedMIDI.last, [0x90,60,80])
        bank.keyboard(0x91, 0, 100)
        XCTAssertEqual(au.receivedMIDI.last, [0x90,60,80], "Out-of-range note must not wrap")
        do {
            _ = try await StageProgram(id, patch: SoundPatch(preset: "Wrong preset")).load()
            XCTFail("Should not silently play the default preset")
        } catch { XCTAssertTrue(error.localizedDescription.contains("Wrong preset")) }
    }

    func testCandidateUsesSelectedRoleBeforeChangingAnythingAndCanBeReadAsStereoWave() async throws {
        let rig = try StudioRig()
        defer { rig.close() }
        let studio = rig.workspace
        let show = try rig.show()
        studio.load(show, saved: true)
        studio.selectCue(2)
        let replacement = KeyframeKit.Element.instrument(SoundPatch.samplerID, name: "Alternative", patch: .init(voice: .organ))
        let stem = try studio.previewStem(replacement, replacing: "Analog pulse", local: true)
        XCTAssertEqual(stem.phrase.part, .synth)
        XCTAssertEqual(stem.phrase.style, .strums)
        XCTAssertEqual(stem.phrase.bpm, 86)
        XCTAssertEqual(stem.phrase.harmony.first?.root, 7)
        let rendered = try await stem.render(using: studio.storage)
        let wave = try VoiceAudition.wave(rendered)
        XCTAssertEqual(wave.suffix(rendered.count), rendered)
        let player = try AVAudioPlayer(data: wave)
        XCTAssertEqual(player.numberOfChannels, 2)
        XCTAssertEqual(player.duration, stem.phrase.seconds, accuracy: 0.0001)
        XCTAssertEqual(studio.draft, show)
        XCTAssertFalse(studio.dirty)
        XCTAssertFalse(studio.canUndo)
    }

    func testSavingIndependentSongKeepsLocalSubstitute() async throws {
        let rig = try StudioRig()
        defer { rig.close() }
        let studio = rig.workspace
        let initial = try rig.show()
        let saved = try rig.library.saveStudio(initial, comparedTo: .init())
        var draft = try saved.open(initial.id)
        draft.entries.append(StudioEntry(draft.entries[0].song))
        _ = try rig.library.saveStudio(draft, comparedTo: saved)
        await studio.start()
        let stage = studio.stage
        stage.rebuild()
        let cue = try XCTUnwrap(stage.current)
        let first = try XCTUnwrap(cue.layers.first)
        stage.assign(.init(local: StageProgram(.chime)), to: first, in: cue)
        studio.update { $0.song.setLevel(0.59, for: first.id, in: 0) }
        await studio.save()
        XCTAssertNil(studio.problem)
        stage.rebuild()
        let copy = try XCTUnwrap(stage.current)
        XCTAssertNotEqual(cue.songID, copy.songID)
        XCTAssertEqual(stage.choice(copy.layers[0], in: copy).local?.voice, .chime)
        XCTAssertEqual(copy.layers[0].element.patch?.voice, .halo)
    }
}
