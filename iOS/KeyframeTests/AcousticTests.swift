import Accelerate
import AVFoundation
@testable import KeyframeKit
import XCTest

@MainActor
final class AcousticTests: XCTestCase {
    let format = AVAudioFormat(standardFormatWithSampleRate: 48000, channels: 2)!

    func testEveryVoiceMakesSoundAndReleases() async throws {
        for voice in SoundPatch.Voice.allCases {
            let sampler = try await PatchLoader.sampler(SoundPatch(voice: voice))
            let graph = AVAudioEngine()
            try graph.enableManualRenderingMode(.offline, format: format, maximumFrameCount: 512)
            graph.attach(sampler)
            graph.connect(sampler, to: graph.mainMixerNode, format: format)
            try graph.start()
            let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 512))
            func peak(_ frames: Int) throws -> Float {
                var value: Float = 0
                for _ in 0..<frames {
                    let result = try graph.renderOffline(512, to: buffer)
                    XCTAssertEqual(result, .success)
                    let data = buffer.floatChannelData![0]
                    for frame in 0..<Int(buffer.frameLength) {
                        value = max(value, abs(data[frame]))
                    }
                }
                return value
            }
            let note: UInt8 = voice == .bass ? 40 : 64
            sampler.startNote(note, withVelocity: 92, onChannel: 0)
            let sound = try peak(90)
            sampler.stopNote(note, onChannel: 0)
            _ = try peak(160)
            let release = try peak(20)
            print("Voice test \(voice) peak \(sound) release \(release)")
            XCTAssertGreaterThan(sound, 0.005, voice.rawValue)
            XCTAssertLessThan(sound, 1.0, voice.rawValue)
            XCTAssertLessThan(release, 0.0001, voice.rawValue)
            graph.stop()
        }
    }
}

extension AcousticTests {
    private var instruments: [DeviceInventory.Plugin] {
        [ .init(id: GuitarSetup.bloomID, name: "Bloom", manufacturer: "Bloom", kind: .effect),
          .init(id: SoundPatch.samplerID, name: "AUSampler", manufacturer: "Apple", kind: .instrument) ]
    }

    func testAcousticCopiesAreIndependentAndRollBackOnWriteFailure() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = SessionStore(directory: directory)
        let cue = PerformanceSong(name: "Keep this cue", bpm: 111, triggerNote: 66)
        let pickup = ChannelConfiguration(kind: .audioInput, name: "Mic", volume: 0.12)
        store.loadSession(Session(name: "Acoustic", channels: [pickup], masterVolume: 0.5,
                                  songs: [cue], activeSongId: cue.id))
        store.flushPendingSave()
        let original = store.currentSession
        let rig = try store.makeAcousticSession(key: MusicalKey("Bb"), tempo: 92, plugins: instruments)
        XCTAssertNotEqual(rig.id, original.id)
        XCTAssertEqual(rig.name, "Acoustic (2)")
        XCTAssertEqual(rig.masterVolume, 0.5)
        XCTAssertEqual(rig.channels.first?.volume, 0.74)
        XCTAssertFalse(rig.channels.contains { $0.id == pickup.id })
        XCTAssertTrue(rig.songs.allSatisfy { $0.triggerNote == nil && $0.rootNote == 10 })
        let blocked = directory.appending(path: "Sessions")
        if FileManager.default.fileExists(atPath: blocked.path) { try FileManager.default.removeItem(at: blocked) }
        try Data().write(to: blocked)
        do {
            try await store.importSession(rig)
            XCTFail("Writing a named copy must fail when the destination is obstructed")
        } catch {
            XCTAssertTrue(store.savedSessions.isEmpty)
            XCTAssertEqual(store.currentSession, original)
        }
        try FileManager.default.removeItem(at: blocked)
        try await store.importSession(rig)
        XCTAssertEqual(store.nextAcousticName, "Acoustic (3)")
        let reopened = SessionStore(directory: directory)
        XCTAssertEqual(reopened.savedSessions, [rig])
        XCTAssertEqual(reopened.currentSession, original)
        XCTAssertNil(reopened.recoveryMessage)
    }

    func testLocalAcousticSetupRequiresAnUntouchedSessionAndInstalledSounds() throws {
        var blank = Session.defaultSession()
        XCTAssertTrue(blank.isBlankForGuitar)
        blank.masterVolume = 0.35
        XCTAssertTrue(blank.isBlankForGuitar)
        blank.songs[0].triggerNote = 64
        XCTAssertFalse(blank.isBlankForGuitar)
        blank = .defaultSession()
        blank.songs[0].name = "Keep my cue"
        XCTAssertFalse(blank.isBlankForGuitar)
        blank = .defaultSession()
        blank.channels = [ChannelConfiguration(kind: .audioInput)]
        XCTAssertFalse(blank.isBlankForGuitar)
        blank = .defaultSession()
        blank.name = "Keep my session"
        XCTAssertFalse(blank.isBlankForGuitar)

        func build(_ plugins: [DeviceInventory.Plugin], tempo: Int = 102) throws -> Session {
            try SetlistConverter.acousticSession(name: "Acoustic", titles: ["Acoustic"], key: MusicalKey("Dm"),
                                                 tempo: tempo, master: 0.35, plugins: plugins)
        }
        XCTAssertThrowsError(try build(Array(instruments.dropFirst())))
        XCTAssertThrowsError(try build(Array(instruments.dropLast())))
        XCTAssertThrowsError(try build(instruments, tempo: 0))
        let rig = try build(instruments)
        XCTAssertFalse(rig.isBlankForGuitar)
        XCTAssertEqual(rig.masterVolume, 0.35)
        XCTAssertEqual(rig.channels.count, 5)
        let input = try XCTUnwrap(rig.channels.first)
        XCTAssertTrue(input.kind == .audioInput && !input.isMuted)
        XCTAssertEqual(input.volume, 0.74)
        XCTAssertEqual(input.effects.map(\.inventoryID), [GuitarSetup.bloomID])
        XCTAssertEqual(rig.channels.dropFirst().compactMap(\.instrument?.patch?.voice), [.halo, .bass, .pulse, .steel])
        XCTAssertEqual(rig.songs.map(\.name), ["Intro", "Verse", "Chorus", "Ending"])
        XCTAssertEqual(rig.activeSong?.name, "Intro")
        for (cue, parts) in zip(rig.songs, [[1], [1, 2], [1, 2, 3, 4], [1, 4]]) {
            XCTAssertEqual(cue.rootNote, 2)
            XCTAssertEqual(cue.scaleType, .minor)
            XCTAssertEqual(cue.bpm, 102)
            let scene = try XCTUnwrap(cue.bloom)
            XCTAssertEqual(scene.inputID, input.id)
            XCTAssertEqual(scene.lanes.first { $0.part == .synth }?.style, .eighths)
            let live = Set(cue.channelStates.filter { $0.muted == false }.map(\.channelId))
            XCTAssertEqual(scene.lanes.filter { live.contains($0.channelID) }.map(\.slot), parts)
            let dry = try XCTUnwrap(cue.channelStates.first { $0.channelId == input.id })
            XCTAssertNil(dry.volume)
            XCTAssertNil(dry.muted)
        }
        XCTAssertEqual(try JSONDecoder().decode(Session.self, from: JSONEncoder().encode(rig)), rig)
    }

    private func show(jack: AudioInputJack? = nil) throws -> Session {
        let items: [(BloomPart, SoundPatch.Voice)] = [(.pad, .halo), (.strings, .strings), (.synth, .pulse),
                                                     (.steel, .steel), (.bass, .bass), (.pad, .felt)]
        let elements = items.enumerated().map { i, item in
            Element(name: item.1.name, plugin: SoundPatch.samplerID, bloomPart: item.0, bloomSlot: i + 1,
                    bloomStyle: item.0 == .synth ? .eighths : .simple, patch: SoundPatch(voice: item.1))
        }
        let levels = elements.map { ElementLevel(element: $0.name, level: 0.72) }
        let one = LibrarySong(title: "Acoustic", key: try MusicalKey("G"), bpm: 90, elements: elements,
                              sections: [SongSection(name: "Small", elements: [levels[0]]), SongSection(name: "Lift", elements: levels)])
        let two = LibrarySong(title: "Coda", key: try MusicalKey("D"), bpm: 75, elements: [elements[0]])
        let list = LibrarySetlist(name: "Test", guitar: GuitarSetup(channel: "Pickup", level: 0.74, dynamics: 45),
                                  items: [SetlistItem(songID: one.id), SetlistItem(songID: two.id)])
        let original = Session(channels: [ChannelConfiguration(kind: .audioInput, name: "Pickup", isMuted: true, inputJack: jack)])
        let result = SetlistConverter.convert(list, songs: [one, two], template: original, plugins: instruments)
        XCTAssertEqual(result.problems, [])
        XCTAssertTrue(original.channels[0].effects.isEmpty)
        XCTAssertTrue(original.channels[0].isMuted)
        return result.session
    }

    func testAcousticSessionRoundTripAndNoDryRecall() throws {
        let s = try show()
        let read = try JSONDecoder().decode(Session.self, from: JSONEncoder().encode(s))
        XCTAssertEqual(read, s)
        XCTAssertEqual(s.channels[0].effects.map(\.inventoryID), [GuitarSetup.bloomID])
        XCTAssertEqual(s.channels[0].volume, 0.74)
        XCTAssertFalse(s.channels[0].isMuted)
        XCTAssertEqual(s.channels.dropFirst().compactMap(\.bloomSlot), Array(1...6))
        XCTAssertTrue(s.channels.dropFirst().allSatisfy { !$0.scaleFilterEnabled && $0.midiSourceName == "__none__" })
        XCTAssertEqual(s.songs.map { $0.bloom?.lanes.count }, [6,6,1])
        XCTAssertTrue(s.songs.allSatisfy { $0.channelStates[0].muted == nil && $0.channelStates[0].volume == nil })
        XCTAssertEqual(SetlistConverter.problems(in: s, expected: [:], installed: Set(instruments.map(\.id))), [])
    }

    func testBloomMirrorsInputFormatOnMonoAndStereoInterfaces() async throws {
        try XCTSkipUnless(DeviceInventory.Plugin.installed().contains { $0.id == GuitarSetup.bloomID },
                          "Install the Bloom app on this test device.")
        let session = try show()
        let routes: [(Double, AVAudioChannelCount, AVAudioFrameCount)] = [
            (44_100, 1, 128), (44_100, 2, 512), (48_000, 1, 128), (96_000, 1, 256)
        ]
        for (rate, channels, frames) in routes {
            let graph = AVAudioEngine()
            let input = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: rate, channels: channels))
            let output = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: rate, channels: 2))
            try graph.enableManualRenderingMode(.offline, format: output, maximumFrameCount: frames)
            let signal = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: input, frameCapacity: 4096))
            XCTAssertTrue(graph.inputNode.setManualRenderingInputPCMFormat(input) { count in
                signal.frameLength = count
                for ch in 0..<Int(channels) {
                    signal.floatChannelData![ch].update(repeating: 0.04, count: Int(count))
                }
                return UnsafePointer(signal.audioBufferList)
            })
            let engine = AudioEngine(engine: graph, usesAudioSession: false)
            defer { engine.stop() }
            await withCheckedContinuation { continuation in
                engine.restorePlugins(from: session.channels) { continuation.resume() }
            }
            engine.recall(session.songs[0])
            engine.start()
            let effect = try XCTUnwrap(engine.channelStrips.first?.effects.first?.auAudioUnit)
            XCTAssertEqual(effect.inputBusses[0].format, output)
            XCTAssertEqual(effect.outputBusses[0].format, output)
            XCTAssertTrue(engine.canArmBloom, "No input at \(rate) Hz, \(channels) ch")
            guard engine.isRunning else { continue }
            let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: output, frameCapacity: frames))
            for _ in 0..<10 { XCTAssertEqual(try graph.renderOffline(frames, to: buffer), .success) }
            XCTAssertGreaterThan(abs(buffer.floatChannelData![0][Int(frames)-1]), 0.001)
            XCTAssertGreaterThan(abs(buffer.floatChannelData![1][Int(frames)-1]), 0.001)
        }
    }

    /// Also runs on a clean simulator without a test-only plug-in bundled in the app.
    func testRetryBloomKeepsTheLiveGuitarAndWaitsForAnExplicitArm() async throws {
        try XCTSkipUnless(DeviceInventory.Plugin.installed().contains { $0.id == GuitarSetup.bloomID },
                          "Install the Bloom app on this test device.")
        let session = try show()
        let graph = AVAudioEngine()
        try graph.enableManualRenderingMode(.offline, format: format, maximumFrameCount: 512)
        let mono = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 1))
        let input = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: mono, frameCapacity: 4096))
        input.floatChannelData![0].update(repeating: 0.15, count: 4096)
        XCTAssertTrue(graph.inputNode.setManualRenderingInputPCMFormat(mono) { frames in
            input.frameLength = frames
            return UnsafePointer(input.audioBufferList)
        })
        var firstInsert = true
        let engine = AudioEngine(engine: graph, usesAudioSession: false) { description, complete in
            if description.componentType == kAudioUnitType_Effect, firstInsert {
                firstInsert = false
                complete(nil, PluginLoadError.timedOut)
            } else {
                AVAudioUnit.instantiate(with: description, options: [], completionHandler: complete)
            }
        }
        defer { engine.stop() }
        await withCheckedContinuation { continuation in
            engine.restorePlugins(from: session.channels) { continuation.resume() }
        }
        let cue = session.songs[1]
        engine.recall(cue)
        engine.start()
        let guitar = try XCTUnwrap(engine.channelStrips.first)
        let failed = try XCTUnwrap(guitar.failedSlots.first)
        XCTAssertEqual(failed.id, cue.bloom?.effectID)
        XCTAssertFalse(engine.canArmBloom)
        XCTAssertNotNil(engine.bloom.issue)
        guitar.volume = 0.53
        let output = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 512))
        func dryLevel() throws -> Float {
            for _ in 0..<24 { XCTAssertEqual(try graph.renderOffline(512, to: output), .success) }
            return abs(output.floatChannelData![0][511])
        }
        let dry = try dryLevel()
        XCTAssertGreaterThan(dry, 0.01)
        await guitar.retryPlugin(id: failed.id)
        XCTAssertTrue(guitar.failedSlots.isEmpty)
        XCTAssertTrue(engine.channelStrips.first === guitar)
        XCTAssertTrue(engine.isRunning)
        XCTAssertEqual(guitar.volume, 0.53)
        XCTAssertEqual(try dryLevel(), dry, accuracy: 0.001)
        XCTAssertNil(engine.bloom.issue)
        XCTAssertEqual(engine.bloom.scene?.effectID, failed.id)
        XCTAssertTrue(engine.canArmBloom)
        XCTAssertFalse(engine.bloom.isEnabled)
        engine.bloom.setEnabled(true)
        XCTAssertTrue(engine.bloom.isEnabled)
        engine.bloom.panic()
        XCTAssertFalse(engine.bloom.isEnabled)
        XCTAssertEqual(try dryLevel(), dry, accuracy: 0.001)

        // Simulate the extension disappearing after a successful load. The
        // same slot can be retried without restarting the engine or the set.
        engine.bloom.setEnabled(true)
        let old = try XCTUnwrap(guitar.effects.first)
        let lost = Notification.Name(kAudioComponentInstanceInvalidationNotification as String)
        NotificationCenter.default.post(name: lost, object: old.auAudioUnit)
        await withCheckedContinuation { continuation in
            DispatchQueue.main.async { continuation.resume() }
        }
        XCTAssertTrue(engine.isRunning && graph.isRunning)
        XCTAssertEqual(guitar.failedSlots.map(\.id), [failed.id])
        XCTAssertFalse(engine.bloom.isEnabled)
        XCTAssertFalse(engine.canArmBloom)
        XCTAssertNil(engine.bloom.output)
        XCTAssertEqual(try dryLevel(), dry, accuracy: 0.001)
        await guitar.retryPlugin(id: failed.id)
        XCTAssertTrue(guitar.failedSlots.isEmpty)
        XCTAssertFalse(old === guitar.effects.first)
        XCTAssertEqual(engine.bloom.scene?.effectID, failed.id)
        XCTAssertTrue(engine.canArmBloom)
        XCTAssertFalse(engine.bloom.isEnabled)
        XCTAssertEqual(try dryLevel(), dry, accuracy: 0.001)

        engine.bloom.setEnabled(true)
        let layer = engine.channelStrips[1]
        let instrument = try XCTUnwrap(layer.instrumentSlot)
        NotificationCenter.default.post(name: lost, object: try XCTUnwrap(instrument.audioUnit?.auAudioUnit))
        await withCheckedContinuation { continuation in
            DispatchQueue.main.async { continuation.resume() }
        }
        XCTAssertFalse(engine.bloom.isEnabled)
        XCTAssertNotNil(engine.bloom.warning)
        XCTAssertEqual(try dryLevel(), dry, accuracy: 0.001)
        await layer.retryPlugin(id: instrument.id)
        XCTAssertFalse(engine.bloom.isEnabled)
        XCTAssertNil(engine.bloom.warning)
        XCTAssertTrue(engine.canArmBloom)
        XCTAssertTrue(engine.isRunning && graph.isRunning)
    }

    func testBloomOnlyListensToTheSelectedJackAndSurvivesCueChanges() async throws {
        try XCTSkipUnless(DeviceInventory.Plugin.installed().contains { $0.id == GuitarSetup.bloomID },
                          "Install the Bloom app on this test device.")
        let jack = AudioInputJack(portID: "manual", number: 2)
        let session = try show(jack: jack)
        let graph = AVAudioEngine()
        try graph.enableManualRenderingMode(.offline, format: format, maximumFrameCount: 512)
        let input = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 4096))
        let cycle = GuitarTestSignal.chord
        var cursor = 0
        var playingJack = 0
        XCTAssertTrue(graph.inputNode.setManualRenderingInputPCMFormat(format) { count in
            input.frameLength = count
            let channels = input.floatChannelData!
            channels[1 - playingJack].update(repeating: 0, count: Int(count))
            var offset = 0
            while offset < Int(count) {
                let length = min(Int(count) - offset, cycle.count - cursor)
                cycle.withUnsafeBufferPointer {
                    channels[playingJack].advanced(by: offset).update(from: $0.baseAddress! + cursor, count: length)
                }
                offset += length
                cursor = (cursor + length) % cycle.count
            }
            return UnsafePointer(input.audioBufferList)
        })
        let engine = AudioEngine(engine: graph, usesAudioSession: false)
        defer { engine.stop() }
        await withCheckedContinuation { continuation in
            engine.restorePlugins(from: session.channels) { continuation.resume() }
        }
        let pickup = try XCTUnwrap(engine.channelStrips.first)
        XCTAssertEqual(pickup.inputJack, jack)
        XCTAssertEqual(engine.channelStrips.count, 7)
        XCTAssertTrue(engine.channelStrips.flatMap(\.failedSlots).isEmpty)
        engine.recall(session.songs[1])
        engine.start()
        XCTAssertTrue(engine.canArmBloom)
        let output = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 512))
        func render(_ blocks: Int) throws -> (left: Float, right: Float) {
            var peaks: (Float, Float) = (0, 0)
            for _ in 0..<blocks {
                guard try graph.renderOffline(512, to: output) == .success, output.frameLength == 512 else {
                    throw LibraryError("Incomplete guitar render.")
                }
                let data = output.floatChannelData!
                var left: Float = 0, right: Float = 0
                vDSP_maxmgv(data[0], 1, &left, 512)
                vDSP_maxmgv(data[1], 1, &right, 512)
                peaks = (max(peaks.0, left), max(peaks.1, right))
            }
            return peaks
        }

        // With all six layers armed, the other jack must neither pass through
        // nor generate accompaniment. Move the very same signal to input 2.
        engine.bloom.setEnabled(true)
        try await Task.sleep(for: .milliseconds(200))
        let isolated = try render(180)
        XCTAssertLessThan(max(isolated.left, isolated.right), 0.0001)
        XCTAssertTrue(engine.bloom.isEnabled)
        engine.bloom.panic()
        playingJack = 1
        let dry = try render(40)
        XCTAssertGreaterThan(dry.left, 0.01)
        XCTAssertEqual(dry.right, dry.left, accuracy: 0.001)
        pickup.isMuted = true
        _ = try render(12)
        engine.bloom.setEnabled(true)
        try await Task.sleep(for: .milliseconds(200))
        let onset = try render(128)
        try await Task.sleep(for: .milliseconds(100))
        let wet = try render(80)
        XCTAssertGreaterThan(max(onset.left, wet.left), 0.001)
        XCTAssertGreaterThan(max(onset.right, wet.right), 0.001)
        pickup.isMuted = false

        #if KEYFRAME_LONG_REHEARSAL
        let changes = 600, seconds = 6
        #else
        let changes = 8, seconds = 1
        #endif
        let start = graph.manualRenderingSampleTime
        var peak: Float = 0
        for turn in 0..<changes {
            engine.setMeterVisibility(levels: turn.isMultiple(of: 2), status: turn.isMultiple(of: 3))
            engine.recall(session.songs[turn % 2])
            let frames = 48_000 * seconds
            let blocks = ((turn + 1) * frames / 512) - (turn * frames / 512)
            let mix = try render(blocks)
            peak = max(peak, mix.left, mix.right)
            XCTAssertGreaterThan(min(mix.left, mix.right), 0.01)
            XCTAssertTrue(engine.bloom.isEnabled)
            XCTAssertEqual(pickup.inputJack, jack)
            XCTAssertFalse(pickup.isMuted)
            await Task.yield()
        }
        let frames = graph.manualRenderingSampleTime - start
        XCTAssertEqual(frames, Int64(48_000 * changes * seconds))
        XCTAssertLessThan(peak, 1)
        print("Bloom rehearsal rendered \(frames) frames over \(changes) recalls, dry \(dry), wet \(wet), peak \(peak)")

        // A two-channel fallback can have the same format and a different identity.
        engine.updateInputPort(.init(id: "fallback", name: "Other mic", channelCount: 2))
        engine.recall(session.songs[0])
        XCTAssertEqual(engine.liveInputWarning, .jack)
        XCTAssertFalse(engine.canArmBloom)
        XCTAssertFalse(engine.bloom.isEnabled)
        _ = try render(200)
        let disconnected = try render(20)
        XCTAssertLessThan(max(disconnected.left, disconnected.right), 0.0001)
        engine.stop()
        engine.start()
        XCTAssertTrue(engine.canArmBloom)
        XCTAssertFalse(engine.bloom.isEnabled)
        let restored = try render(40)
        XCTAssertEqual(restored.left, dry.left, accuracy: 0.001)
        XCTAssertEqual(restored.right, dry.right, accuracy: 0.001)
    }

    /// Keep a G chord at the input even when listening to just one instrument.
    /// Return a reader for the actual mixed output, independent of the stage meters.
    private func playChord(through session: Session, cycle: [Float] = GuitarTestSignal.chord) async throws
        -> (AudioEngine, (Int) throws -> Float) {
        let graph = AVAudioEngine()
        try graph.enableManualRenderingMode(.offline, format: format, maximumFrameCount: 512)
        let input = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 4096))
        var cursor = 0
        XCTAssertTrue(graph.inputNode.setManualRenderingInputPCMFormat(format) { count in
            input.frameLength = count
            for f in 0..<Int(count) {
                let value = cycle[cursor % cycle.count]
                cursor += 1
                input.floatChannelData![0][f] = value
                input.floatChannelData![1][f] = value
            }
            return UnsafePointer(input.audioBufferList)
        })
        let engine = AudioEngine(engine: graph, usesAudioSession: false)
        await withCheckedContinuation { continuation in
            engine.restorePlugins(from: session.channels) { continuation.resume() }
        }
        XCTAssertTrue(engine.channelStrips.flatMap(\.failedSlots).isEmpty)
        XCTAssertEqual(engine.channelStrips.map(\.name), session.channels.map(\.name))
        engine.recall(try XCTUnwrap(session.songs.first))
        XCTAssertNil(engine.bloom.issue)
        let output = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 512))
        engine.start()
        XCTAssertTrue(engine.isRunning)
        func render(_ cycles: Int) throws -> Float {
            var peak: Float = 0
            for _ in 0..<cycles {
                guard try graph.renderOffline(512, to: output) == .success else { throw LibraryError("Render failed.") }
                for channel in 0..<Int(output.format.channelCount) {
                    var level: Float = 0
                    vDSP_maxmgv(output.floatChannelData![channel], 1, &level, vDSP_Length(output.frameLength))
                    peak = max(peak, level)
                }
            }
            return peak
        }
        return (engine, render)
    }

    func testLocalGuitarCuesSoundOnlyTheirIntendedParts() async throws {
        let plugins = DeviceInventory.Plugin.guitarPlugins()
        try XCTSkipUnless(plugins.contains { $0.id == GuitarSetup.bloomID }, "Install Bloom for the guitar soundcheck.")
        let rig = try SetlistConverter.acousticSession(name: "Acoustic", titles: ["Acoustic"], key: MusicalKey("G"),
                                                       tempo: GuitarTestSignal.rehearsalBPM, master: 1, plugins: plugins)
        let (engine, render) = try await playChord(through: rig, cycle: GuitarTestSignal.strums)
        defer { engine.stop() }
        let pickup = try XCTUnwrap(engine.channelStrips.first)
        let layers = Array(engine.channelStrips.dropFirst())
        XCTAssertEqual(layers.count, 4)
        let dry = try render(180)
        XCTAssertGreaterThan(dry, 0.01)
        pickup.isMuted = true
        _ = try render(12)
        XCTAssertLessThan(try render(24), 0.0001)
        engine.bloom.setEnabled(true)
        try await Task.sleep(for: .milliseconds(200))
        _ = try render(120)
        try await Task.sleep(for: .milliseconds(100))

        let expected = [[1], [1, 2], [1, 2, 3, 4], [1, 4]]
        XCTAssertEqual(rig.songs.count, expected.count)
        for (cue, audible) in zip(rig.songs, expected) {
            var peaks: [Float] = []
            for (index, solo) in layers.enumerated() {
                // Recall reinstates the mix. Leave the part under test exactly
                // as the cue sets it, and silence every other possible source.
                engine.recall(cue)
                XCTAssertTrue(pickup.isMuted)
                for other in layers where other !== solo { other.isMuted = true }
                _ = try render(12)
                let peak = try render(180)
                peaks.append(peak)
                let part = "\(cue.name) – \(solo.name)"
                if audible.contains(index + 1) {
                    XCTAssertGreaterThan(peak, 0.001, part)
                } else {
                    XCTAssertLessThan(peak, 0.0001, part)
                }
            }
            print("Acoustic soundcheck \(cue.name) peaks for pad, bass, pulse and steel: \(peaks)")
        }
        engine.bloom.panic()
        pickup.isMuted = false
        _ = try render(160)
        XCTAssertEqual(try render(180), dry, accuracy: 0.002)
    }

    func testInstalledBloomFromAudioToIndependentSamplerLayers() async throws {
        let installed = DeviceInventory.Plugin.installed()
        try XCTSkipUnless(installed.contains { $0.id == GuitarSetup.bloomID }, "Install the Bloom app on this test device.")
        let s = try show()
        let (engine, render) = try await playChord(through: s)
        defer { engine.stop() }
        let effect = try XCTUnwrap(engine.channelStrips[0].effects.first?.auAudioUnit)
        let tree = try XCTUnwrap(effect.parameterTree)
        let dry = try render(32)
        XCTAssertGreaterThan(dry, 0.01)
        XCTAssertFalse(engine.bloom.isEnabled)
        engine.channelStrips[0].isMuted = true
        _ = try render(12)
        XCTAssertLessThan(try render(8), 0.0001)
        engine.bloom.setEnabled(true)
        try await Task.sleep(for: .milliseconds(200))
        let onlyPad = try render(120)
        try await Task.sleep(for: .milliseconds(100))
        let sustained = try render(60)
        print("Acoustic test dry \(dry), pad \(onlyPad), sustained \(sustained), events \(engine.bloom.output?.eventCount ?? 0)")
        XCTAssertEqual(tree.parameter(withAddress: 35)?.value, 90)
        XCTAssertEqual(tree.parameter(withAddress: 42)?.value, 45)
        XCTAssertEqual(tree.parameter(withAddress: 49)?.value, 2)
        XCTAssertGreaterThan(engine.bloom.output?.eventCount ?? 0, 0)
        XCTAssertGreaterThan(max(onlyPad, sustained), 0.001)
        engine.recall(s.songs[1])
        XCTAssertTrue(engine.channelStrips[0].isMuted)
        XCTAssertGreaterThan(try render(30), 0.001)
        engine.recall(s.songs[2])
        try await Task.sleep(for: .milliseconds(200))
        _ = try render(90)
        try await Task.sleep(for: .milliseconds(120))
        XCTAssertEqual(tree.parameter(withAddress: 4)?.value, 3)
        XCTAssertEqual(tree.parameter(withAddress: 35)?.value, 75)
        XCTAssertEqual(tree.parameter(withAddress: 1)?.value, 1)
        engine.bloom.panic()
        XCTAssertFalse(engine.bloom.isEnabled)
        _ = try render(160)
        XCTAssertLessThan(try render(15), 0.0001)

        // The guitar fader may stay down for a wet-only rig. A disconnected
        // or blocked input must disarm the AU and stay off on reconnection.
        XCTAssertTrue(engine.canArmBloom)
        engine.bloom.setEnabled(true)
        engine.silenceInputIfNeeded(inputs: [.builtInMic], outputs: [.builtInSpeaker])
        XCTAssertFalse(engine.canArmBloom)
        XCTAssertFalse(engine.bloom.isEnabled)
        let toggle = try XCTUnwrap(tree.allParameters.first { $0.identifier == "enable" })
        toggle.value = 1
        engine.bloom.reconcile(canArm: engine.canArmBloom)
        XCTAssertFalse(engine.bloom.isEnabled)
        XCTAssertEqual(toggle.value, 0)
        engine.silenceInputIfNeeded(inputs: [.usbAudio], outputs: [.usbAudio])
        XCTAssertTrue(engine.canArmBloom)
        XCTAssertFalse(engine.bloom.isEnabled)
        let port = try XCTUnwrap(engine.currentInput)
        engine.bloom.setEnabled(true)
        engine.updateInputPort(nil)
        XCTAssertTrue(engine.isRunning)
        XCTAssertFalse(engine.canArmBloom)
        XCTAssertFalse(engine.bloom.isEnabled)
        XCTAssertEqual(engine.liveInputWarning, .unavailable)
        XCTAssertEqual(toggle.value, 0)
        engine.updateInputPort(port)
        XCTAssertTrue(engine.canArmBloom)
        XCTAssertFalse(engine.bloom.isEnabled)
        engine.bloom.setEnabled(true)
        engine.updateInputPort(.init(id: "substitute", name: "New input", channelCount: port.channelCount))
        XCTAssertFalse(engine.bloom.isEnabled)
        XCTAssertEqual(toggle.value, 0)
        engine.updateInputPort(port)
        XCTAssertFalse(engine.bloom.isEnabled)
        engine.bloom.setEnabled(true)
        engine.inputPermissionChanged(.denied)
        XCTAssertFalse(engine.canArmBloom)
        XCTAssertFalse(engine.bloom.isEnabled)
        XCTAssertEqual(toggle.value, 0)
        engine.inputPermissionChanged(.granted)
        XCTAssertTrue(engine.canArmBloom)
        XCTAssertFalse(engine.bloom.isEnabled)
        engine.stop()
        XCTAssertFalse(engine.canArmBloom)
    }
}

extension AcousticTests {
    func testStudioCanReadAnOfflineCatalogAndPlayOneSavedClip() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let device = UUID()
        let library = SoundLibrary(directory: root, device: device)
        let sampler = try XCTUnwrap(DeviceInventory.Plugin.installed().first { $0.id == SoundPatch.samplerID })
        await library.open()
        try await library.scan(sampler, previews: true, cloud: nil) { _ in }
        let report = try XCTUnwrap(library.report(sampler))
        let clip = try XCTUnwrap(report.voicePreviews?[SoundPatch.Voice.halo.rawValue])
        let reopened = SoundLibrary(directory: root, device: device)
        let catalog = NearbySoundRequest(report.summary, device: device)
        let sample = NearbySoundRequest(report.summary, device: device, clip: clip.id)
        guard case .catalog(let table) = try await reopened.nearbySound(catalog, installed: [sampler], cloud: nil),
              case .audio(let bytes) = try await reopened.nearbySound(sample, installed: [sampler], cloud: nil) else {
            return XCTFail("Expected a saved scan and a single preview")
        }
        XCTAssertEqual(table.parameters, report.parameters)
        XCTAssertEqual(table.rendered, 8)
        let player = try AVAudioPlayer(data: bytes)
        XCTAssertEqual(player.duration, 2.60, accuracy: 0.1)
        do {
            _ = try await reopened.nearbySound(sample, installed: [], cloud: nil)
            XCTFail("A removed instrument must not return a clip")
        } catch is LibraryError {}
    }

    func testSamplerPreviewsArePlayableAndResumeWhenReopened() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let cloud = CloudFolder(directory: root.appending(path: "Exchange"))
        let directory = root.appending(path: "Catalog")
        let device = UUID()
        let library = SoundLibrary(directory: directory, device: device)
        await library.open()
        let sampler = try XCTUnwrap(DeviceInventory.Plugin.installed().first { $0.id == SoundPatch.samplerID })
        try await library.scan(sampler, previews: true, cloud: cloud) { _ in }
        let report = try XCTUnwrap(library.report(sampler))
        XCTAssertEqual(report.rendered, 8)
        for voice in SoundPatch.Voice.allCases {
            let preview = try XCTUnwrap(report.voicePreviews?[voice.rawValue])
            XCTAssertGreaterThan(preview.peakDB, -70)
            let file = try AVAudioFile(forReading: cloud.previewURL(device: device, id: preview.id))
            let duration = Double(file.length) / file.processingFormat.sampleRate
            XCTAssertEqual(duration, 2.60, accuracy: 0.1)
            XCTAssertEqual(file.processingFormat.channelCount, 1)
        }
        print("Patch test \(report.rendered) verified AAC clips, \(report.parameterCount) sampler controls")
        let next = SoundLibrary(directory: directory, device: device)
        let inventory = await next.inventory([sampler])
        XCTAssertEqual(inventory.first?.voicePreviews, report.voicePreviews)
        var changed = sampler
        changed.version = "123.2.1"
        XCTAssertNil(next.report(changed))
        try await next.scan(sampler, previews: true, cloud: cloud) { _ in XCTFail("Should resume without repeating a render") }
        XCTAssertEqual(next.report(sampler)?.voicePreviews, report.voicePreviews)
    }

    func testInspectBloomAndChangePublicControlOnIsolatedCopy() async throws {
        guard let bloom = DeviceInventory.Plugin.installed().first(where: { $0.id == GuitarSetup.bloomID }) else {
            throw XCTSkip("Install Bloom to exercise an effect with MIDI out.")
        }
        let unit = try await SoundInspector.load(bloom)
        let report = SoundInspector.report(unit.auAudioUnit, plugin: bloom)
        XCTAssertEqual(bloom.version, report.version)
        XCTAssertFalse(report.midiOutputs.isEmpty)
        XCTAssertGreaterThan(report.parameterCount, 30)
        let control = try XCTUnwrap(report.parameters.first { $0.writable && $0.path.localizedCaseInsensitiveContains("tempo") })
        let patch = SoundPatch(parameters: [.init(path: control.path, value: 93)])
        try report.validate(patch)
        try PatchLoader.apply(patch, to: unit.auAudioUnit)
        let after = SoundInspector.report(unit.auAudioUnit, plugin: bloom)
        XCTAssertEqual(after.parameters.first { $0.path == control.path }?.value, 93)
        XCTAssertThrowsError(try PatchLoader.apply(SoundPatch(preset: "Absent"), to: unit.auAudioUnit))
        XCTAssertThrowsError(try PatchLoader.apply(SoundPatch(parameters: [.init(path: control.path, value: control.max + 1)]), to: unit.auAudioUnit))
        print("Patch test \(report.parameterCount) actual Bloom controls, \(report.presetCount) exposed presets, tempo \(control.path)")
    }
}

extension AcousticTests {
    func testSectionFadeCanBeReversedAndInterruptedWithoutMovingSavedFader() async throws {
        let graph = AVAudioEngine()
        let strip = ChannelStrip(engine: graph, index: 0, pluginLoader: { _, _ in })
        strip.volume = 1
        strip.transition(volume: 0.5, mute: true, seconds: 0.35)
        XCTAssertTrue(strip.isMuted)
        XCTAssertEqual(strip.volume, 0.5)
        XCTAssertEqual(strip.audibleGain, 1, accuracy: 0.01)
        try await Task.sleep(for: .milliseconds(110))
        let between = strip.audibleGain
        XCTAssertGreaterThan(between, 0)
        XCTAssertLessThan(between, 1)
        strip.transition(volume: 1, mute: false, seconds: 0.1)
        XCTAssertEqual(strip.audibleGain, between, accuracy: 0.01)
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertEqual(strip.audibleGain, 1, accuracy: 0.01)
        strip.transition(volume: 0, mute: false, seconds: 0.15)
        strip.volume = 0.72
        try await Task.sleep(for: .milliseconds(220))
        XCTAssertEqual(strip.audibleGain, pow(Float(0.72), 2.2), accuracy: 0.01)
        strip.transition(volume: 1, mute: false, seconds: 0.3)
        strip.isMuted = true
        XCTAssertEqual(strip.audibleGain, 0)
        strip.discard()
    }

    func testLearningAFootswitchConsumesItsWholePressAndWaitsForRelease() throws {
        let suite = "GuitarLearn-" + UUID().uuidString
        let root = URL.temporaryDirectory.appending(path: suite)
        let prefs = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer {
            try? FileManager.default.removeItem(at: root)
            prefs.removePersistentDomain(forName: suite)
        }
        let store = SessionStore(directory: root)
        store.currentSession = try show()
        let midi = MIDIEngine(defaults: prefs, sessionStore: store)
        midi.updateSourceNames([1: "Board"])
        var presses: [MIDIEngine.GuitarAction] = []
        midi.onGuitarAction = { presses.append($0) }
        func cc(_ value: UInt8, from endpoint: MIDIEndpointRef = 1) {
            midi.receive([.init(status: 0xb2, data1: 70, data2: value)], from: endpoint)
        }

        var learned = 0
        midi.startGuitarActionLearn(.previous) { issue in
            XCTAssertNil(issue)
            learned += 1
        }
        cc(0)
        cc(63)
        XCTAssertTrue(midi.isControlBindingLearning)
        XCTAssertEqual(learned, 0)
        cc(127)
        cc(127)
        cc(64)
        XCTAssertEqual(learned, 1)
        XCTAssertFalse(midi.isControlBindingLearning)
        XCTAssertEqual(presses, [])
        cc(0)
        cc(127)
        cc(127)
        XCTAssertEqual(presses, [.previous])
        // Losing the port while held must not swallow the first press on reconnect.
        midi.updateSourceNames([:])
        midi.updateSourceNames([2: "Board"])
        cc(127, from: 2)
        cc(0, from: 2)
        XCTAssertEqual(presses, [.previous, .previous])

        var conflict: String?
        midi.startGuitarActionLearn(.bloom) { conflict = $0 }
        cc(127, from: 2)
        cc(127, from: 2)
        cc(0, from: 2)
        XCTAssertNotNil(conflict)
        XCTAssertEqual(presses.count, 2)

        midi.startGuitarActionLearn(.bloom) { XCTAssertNil($0) }
        midi.receive([.init(status: 0x92, data1: 36, data2: 42),
                      .init(status: 0x92, data1: 36, data2: 96),
                      .init(status: 0x82, data1: 36, data2: 0)], from: 2)
        XCTAssertEqual(presses.count, 2)
        midi.receive([.init(status: 0x92, data1: 36, data2: 42),
                      .init(status: 0x92, data1: 36, data2: 0)], from: 2)
        XCTAssertEqual(presses, [.previous, .previous, .bloom])

        // Ordinary control learning must still accept the first low fader value.
        midi.startGuitarActionLearn(.next) { _ in XCTFail("Canceled Learn finished") }
        midi.cancelControlBindingLearn()
        var fader: ControlMIDIInput?
        midi.startControlBindingLearn { fader = $0 }
        midi.receive([.init(status: 0xb2, data1: 11, data2: 1)], from: 2)
        XCTAssertEqual(fader?.number, 11)
        XCTAssertNil(midi.guitarInputs["next"])
    }

    func testGuitarSwitchUsesOnePressOnOnePortAndSurvivesRestart() throws {
        let suite = "Acoustic-" + UUID().uuidString
        let root = URL.temporaryDirectory.appending(path: suite)
        let prefs = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer {
            try? FileManager.default.removeItem(at: root)
            prefs.removePersistentDomain(forName: suite)
        }
        let store = SessionStore(directory: root)
        store.currentSession = try show()
        let editor = MIDIEngine(defaults: prefs, sessionStore: store)
        let button = ControlMIDIInput(messageType: .controlChange, number: 81, channel: 2, sourceName: "Board")
        let note = ControlMIDIInput(messageType: .noteOn, number: 48, channel: 2, sourceName: "Board")
        XCTAssertNil(editor.mapGuitarAction(.next, input: button))
        XCTAssertNotNil(editor.mapGuitarAction(.bloom, input: button))
        XCTAssertNil(editor.mapGuitarAction(.bloom, input: note))
        editor.panicCC = 82
        XCTAssertNotNil(editor.mapGuitarAction(.previous, input: .init(messageType: .controlChange, number: 82, channel: 2, sourceName: "Board")))
        let midi = MIDIEngine(defaults: prefs, sessionStore: store)
        midi.updateSourceNames([1: "Board", 2: "Keys"])
        var presses: [MIDIEngine.GuitarAction] = []
        midi.onGuitarAction = { presses.append($0) }
        func step(_ status: UInt8, _ number: UInt8, _ value: UInt8, _ port: MIDIEndpointRef = 1) {
            midi.receive([.init(status: status, data1: number, data2: value)], from: port)
        }
        step(0xb1, 81, 127, 2)
        step(0xb0, 81, 127)
        step(0xb1, 81, 63)
        XCTAssertEqual(presses, [])
        step(0xb1, 81, 127)
        step(0xb1, 81, 127)
        step(0xb1, 81, 0)
        step(0xb1, 81, 99)
        step(0xb1, 81, 0)
        step(0x91, 48, 20)
        step(0x91, 48, 0)
        step(0x91, 48, 110)
        step(0x81, 48, 0)
        XCTAssertEqual(presses, [.next, .next, .bloom, .bloom])
        store.currentSession.songs[0].bloom = nil
        step(0xb1, 81, 127)
        XCTAssertEqual(presses.count, 4)
    }
}

extension AcousticTests {
    func testSixLanesDeliverImmediatelyAndPreserveSteelBendsAndReleaseBothOctaves() {
        final class Recorder: @unchecked Sendable {
            var events: [(AUEventSampleTime, [UInt8])] = []
        }
        let lanes = (1...6).map { BloomScene.Lane(slot: $0, channelID: UUID(), part: $0 == 4 ? .steel : .pad,
                                                 style: .simple, velocity: 80) }
        let sinks = lanes.map { _ in Recorder() }
        let output = BloomOutput(zip(lanes, sinks).map { lane, sink in
            BloomOutput.Destination(id: lane.channelID) { time, _, count, raw in
                sink.events.append((time, Array(UnsafeBufferPointer(start: raw, count: count))))
            }
        })
        let callback = output.block()
        func send(_ bytes: [UInt8], _ time: AUEventSampleTime = 1025) {
            bytes.withUnsafeBufferPointer { p in
                XCTAssertEqual(callback(time, 0, p.count, p.baseAddress!), noErr)
            }
        }
        send([0x90, 60, 100])
        XCTAssertTrue(sinks[0].events.isEmpty, "Starts disarmed")
        output.select(lanes)
        for i in 0..<6 { send([0x90 + UInt8(i), UInt8(60 + i), 91]) }
        send([0xe3, 44, 80], 1057)
        send([0xb3, 11, 117], 1088)
        send([0x96, 67, 110])
        send([0xf8])
        send([0x90, 180, 110])
        output.select(lanes)
        XCTAssertEqual(output.eventCount, 8)
        for i in 0..<6 {
            XCTAssertEqual(sinks[i].events.first?.1, [0x90, UInt8(60 + i), 91])
            XCTAssertEqual(sinks[i].events.first?.0, AUEventSampleTimeImmediate)
            XCTAssertEqual(sinks[i].events.count, i == 3 ? 3 : 1)
        }
        XCTAssertEqual(sinks[3].events[1].1, [0xe0, 44, 80])
        XCTAssertEqual(sinks[3].events[1].0, AUEventSampleTimeImmediate)
        XCTAssertEqual(sinks[3].events[2].1, [0xb0, 11, 117])
        output.select([])
        for i in 0..<6 {
            XCTAssertTrue(sinks[i].events.contains { $0.1 == [0x80, UInt8(60 + i), 0] })
            XCTAssertTrue(sinks[i].events.contains { $0.1 == [0xe0, 0, 64] })
            XCTAssertTrue(sinks[i].events.contains { $0.1 == [0xb0, 120, 0] })
            XCTAssertTrue(sinks[i].events.contains { $0.1 == [0xb0, 11, 127] })
        }
    }

    func testBuiltInEffectCanPreviewFactoryPresetsWithGeneratedAudio() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let device = UUID()
        let cloud = CloudFolder(directory: root.appending(path: "Exchange"))
        let catalog = SoundLibrary(directory: root.appending(path: "Scans"), device: device)
        await catalog.open()
        let effect = try XCTUnwrap(DeviceInventory.Plugin.installed().first { $0.id == "aufx/dcmp/appl" })
        try await catalog.scan(effect, previews: true, cloud: cloud) { _ in }
        let item = try XCTUnwrap(catalog.report(effect))
        XCTAssertGreaterThan(item.presetCount, 0)
        XCTAssertEqual(item.rendered, item.presetCount, item.issue ?? "")
        XCTAssertTrue(item.presets.allSatisfy { $0.source == "factory" && $0.preview?.input == "Keyframe felt keys" })
        let clip = try XCTUnwrap(item.presets.first?.preview)
        var tablet = DeviceInventory(id: device, name: "Show", publishedAt: .now, plugins: [effect], channels: [])
        tablet.sounds = [item]
        let url = try cloud.audition(clip.id, plugin: effect.id, device: tablet)
        XCTAssertGreaterThan(try AVAudioFile(forReading: url).length, 100_000)
    }
}

extension AcousticTests {
    func testSoundChecksNeedExplicitPermissionAndRenderOnlyTheCurrentInstrument() async throws {
        let device = UUID()
        let directory = URL.temporaryDirectory.appending(path: UUID().uuidString)
        let library = SoundLibrary(directory: directory, device: device)
        let patch = SoundPatch(voice: .halo, attack: 0.15, release: 0.75)
        var settings = PluginConfiguration(name: "Sampler", manufacturerName: "Apple",
            componentType: kAudioUnitType_MusicDevice, componentSubType: kAudioUnitSubType_Sampler,
            componentManufacturer: kAudioUnitManufacturer_Apple)
        settings.patch = patch
        let plugin = DeviceInventory.Plugin(id: settings.inventoryID, name: "Sampler", manufacturer: "Apple", kind: .instrument)
        var channel = ChannelConfiguration(name: "Sky", instrument: settings, volume: 0.37, pan: -0.6)
        let initial = channel
        let report = channel.studioReport
        let revision = try XCTUnwrap(report.soundRevision)
        let inventory = DeviceInventory(id: device, name: "Test", publishedAt: Date(), plugins: [plugin], channels: [report])
        var song = StudioEntry(title: "Sound check")
        song.song.elements = [.instrument(plugin.id, name: "Sky", patch: patch)]
        let score = try StudioScore(StudioDraft(name: "Test", entries: [song]), device: inventory)
        let cue = score.cues[0]
        XCTAssertEqual(cue.layers.first?.channel?.id, channel.id)
        XCTAssertEqual(cue.layers[0].level, 0.37, accuracy: 0.0001)
        XCTAssertEqual(cue.layers[0].pan, -0.6, accuracy: 0.0001)
        let phrase = StudioPhrase(cue: cue, layer: cue.layers[0])
        let request = StudioProbe(device: device, source: .channel(id: channel.id, revision: revision), phrase: phrase)
        let byName = StudioProbe(device: device, source: .instrument(plugin: plugin.id, version: nil, patch: patch), phrase: phrase)

        func expectRefusal(_ test: StudioProbe, allowed: Bool = true, line: UInt = #line) async {
            do {
                _ = try await library.soundCheck(test, installed: { [plugin] }, channels: [channel]) { allowed }
                XCTFail("Unexpected sound check", line: line)
            } catch { XCTAssertNil(library.checking, line: line) }
        }
        do {
            _ = try await library.soundCheck(request, installed: {
                XCTFail("An unsolicited check must not scan installed instruments")
                return [plugin]
            }, channels: [channel]) { true }
            XCTFail("Permission must start off")
        } catch is StudioProbe.Unavailable {}
        library.allowChecks(true)
        do {
            _ = try await library.soundCheck(request, installed: {
                library.allowChecks(false)
                await Task.yield()
                return [plugin]
            }, channels: [channel]) { true }
            XCTFail("A request cannot outlive the visit that allowed it")
        } catch is StudioProbe.Unavailable {}
        XCTAssertNil(library.checking)
        library.allowChecks(true)
        await expectRefusal(request, allowed: false)
        await expectRefusal(.init(device: UUID(), source: request.source, phrase: phrase))
        await expectRefusal(.init(device: device, source: .instrument(plugin: plugin.id, version: "old", patch: patch), phrase: phrase))
        for test in [request, byName] {
            let reply = try await library.soundCheck(test, installed: { [plugin] }, channels: [channel]) { true }
            let audio = try test.checked(reply)
            XCTAssertTrue(audio.contains(where: { $0 != 0 }))
            XCTAssertEqual(channel, initial)
            XCTAssertNil(library.checking)
            XCTAssertNil(library.playing)
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: directory.path))

        channel.instrument?.patch = SoundPatch(voice: .felt)
        XCTAssertNotEqual(channel.studioReport.soundRevision, revision)
        await expectRefusal(request)
        channel.kind = .audioInput
        await expectRefusal(request)
        library.cancel()
        XCTAssertFalse(library.checksAllowed)
        await expectRefusal(byName)
    }
}

extension AcousticTests {
    func testStudioMixMatchesTheReceivedSetAcrossRepeatedSongsAndEmptyCues() throws {
        let source = ChannelConfiguration(kind: .audioInput, name: "Pickup", isMuted: true)
        let template = Session(channels: [source])
        let choices: [(BloomPart, SoundPatch.Voice)] = [(.strings, .strings), (.bass, .bass), (.synth, .pulse), (.steel, .steel)]
        let layers = choices.enumerated().map { i, item in
            Element(name: item.1.name, plugin: SoundPatch.samplerID, bloomPart: item.0, bloomSlot: i + 1,
                    bloomStyle: item.0 == .synth ? .fastArpeggio : .simple, bloomVelocity: 60 + i, patch: SoundPatch(voice: item.1))
        }
        let song = LibrarySong(title: "Comparison", key: try MusicalKey("G"), playedKey: try MusicalKey("E"), bpm: 92,
                       elements: layers, sections: [
                        SongSection(name: "Sparse", elements: [.init(element: layers[1].name, level: 0.53)]),
                        SongSection(name: "Full", elements: layers.enumerated().map { .init(element: $1.name, level: Double($0 + 1) * 0.17) },
                                    fadeSeconds: 1.8),
                        SongSection(name: "Rest", elements: [])
                       ])
        var again = SetlistItem(songID: song.id)
        again.stageTitle = "Return"
        again.key = try MusicalKey("Bb")
        again.bpm = 99.6
        let set = LibrarySetlist(name: "Review", guitar: GuitarSetup(channel: "Pickup", level: 0.75, dynamics: 67),
                                 items: [SetlistItem(songID: song.id), again])
        let session = SetlistConverter.convert(set, songs: [song], template: template, plugins: instruments).session
        let mac = try StudioScore(StudioDraft(setlist: set, songs: [song]))
        XCTAssertEqual(mac.cues.count, 6)
        XCTAssertEqual(mac.cues.count, session.songs.count)
        for (cue, preset) in zip(mac.cues, session.songs) {
            XCTAssertEqual(cue.title, preset.songName)
            XCTAssertEqual(cue.name, preset.name)
            XCTAssertEqual(cue.bpm, preset.bpm)
            XCTAssertEqual(cue.key?.pitchClass, preset.rootNote)
            XCTAssertEqual((preset.transposeBaseNote + cue.keyboardOffset + 12) % 12, preset.rootNote)
            let scene = try XCTUnwrap(preset.bloom)
            XCTAssertEqual(cue.guitar, scene.setup)
            XCTAssertEqual(cue.fade, scene.fadeSeconds)
            for layer in cue.layers {
                let lane = try XCTUnwrap(scene.lanes.first(where: { $0.slot == layer.slot }))
                let strip = try XCTUnwrap(session.channels.first(where: { $0.id == lane.channelID }))
                let state = try XCTUnwrap(preset.channelStates.first(where: { $0.channelId == lane.channelID }))
                let level = state.muted == true ? 0 : Double(state.volume ?? strip.volume)
                XCTAssertEqual(layer.level, level, accuracy: 0.0001)
                XCTAssertEqual(layer.pan, Double(strip.pan))
                XCTAssertEqual(layer.element.patch, strip.instrument?.patch)
                XCTAssertEqual(layer.element.bloomPart, lane.part)
                XCTAssertEqual(layer.element.bloomVelocity, lane.velocity)
                XCTAssertEqual(layer.element.bloomStyle, lane.style)
            }
        }
    }
}

extension AcousticTests {
    func testNamedSoundCheckRestoresNativeInsertAndHonorsBypassAndRevocation() async throws {
        let device = UUID()
        let library = SoundLibrary(directory: URL.temporaryDirectory.appending(path: UUID().uuidString), device: device)
        let delay = AVAudioUnitDelay()
        delay.delayTime = 0.25
        delay.wetDryMix = 100
        delay.feedback = 0
        let state = try XCTUnwrap(delay.auAudioUnit.fullState)
        let bytes = try PropertyListSerialization.data(fromPropertyList: state, format: .binary, options: 0)
        let insert = PluginConfiguration(name: "Delay", manufacturerName: "Apple",
            componentType: kAudioUnitType_Effect, componentSubType: kAudioUnitSubType_Delay,
            componentManufacturer: kAudioUnitManufacturer_Apple, presetData: bytes)
        var sampler = PluginConfiguration(name: "Sampler", manufacturerName: "Apple",
            componentType: kAudioUnitType_MusicDevice, componentSubType: kAudioUnitSubType_Sampler,
            componentManufacturer: kAudioUnitManufacturer_Apple)
        sampler.patch = .init(voice: .felt, attack: 0.005, release: 0.09)
        var channel = ChannelConfiguration(name: "With delay", instrument: sampler, effects: [insert])
        let installed = instruments + [.init(id: insert.inventoryID, name: "Delay", manufacturer: "Apple", kind: .effect)]
        var song = StudioEntry(title: "Insert")
        song.song.elements = [.existingChannel(channel.name)]
        let cue = try StudioScore(StudioDraft(name: "Sample", entries: [song])).cues[0]
        let phrase = StudioPhrase(cue: cue, layer: cue.layers[0])
        func probe(_ channel: ChannelConfiguration) throws -> StudioProbe {
            let key = try XCTUnwrap(channel.studioReport.soundRevision)
            return StudioProbe(device: device, source: .channel(id: channel.id, revision: key), phrase: phrase)
        }
        library.allowChecks(true)
        let first = try probe(channel)
        let wet = try await library.soundCheck(first, installed: { installed }, channels: [channel]) { true }
        let preDelay = 4 * StudioPhrase.rate / 8
        func amplitude(_ data: Data) -> Int {
            data.prefix(preDelay).withUnsafeBytes { $0.bindMemory(to: Int16.self).map { abs(Int($0)) }.max() ?? 0 }
        }
        XCTAssertTrue(wet.audio.dropFirst(preDelay * 2).contains(where: { $0 != 0 }))
        channel.effects[0].isBypassed = true
        let second = try probe(channel)
        XCTAssertNotEqual(first.source, second.source)
        let dry = try await library.soundCheck(second, installed: { installed }, channels: [channel]) { true }
        XCTAssertGreaterThan(amplitude(dry.audio), 100)
        XCTAssertLessThan(amplitude(wet.audio), amplitude(dry.audio) / 5, "A restored wet delay should move the attack")
        XCTAssertEqual(channel.effects[0].presetData, bytes)

        let running = Task { try await library.soundCheck(second, installed: { installed }, channels: [channel]) { true } }
        for _ in 0..<200 where library.checking == nil { await Task.yield() }
        XCTAssertNotNil(library.checking)
        library.allowChecks(false)
        do {
            _ = try await running.value
            XCTFail("A revoked session must discard even a late offline render")
        } catch { XCTAssertNil(library.checking) }
    }
}
