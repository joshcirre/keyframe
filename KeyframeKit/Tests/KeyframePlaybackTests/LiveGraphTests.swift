#if os(macOS)
import AVFoundation
import BloomControlCheck
import KeyframeKit
import XCTest
@testable import KeyframePlayback

final class LiveGraphTests: XCTestCase {
    private func graph(guitar: Bool = false, rate: Int = 48_000, channels: AVAudioChannelCount = 2) throws -> AVAudioEngine {
        let graph = AVAudioEngine()
        let output = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: Double(rate), channels: 2))
        try graph.enableManualRenderingMode(.offline, format: output, maximumFrameCount: 512)
        if guitar {
            // One stationary major chord with string harmonics, no recording.
            let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: Double(rate), channels: channels))
            let input = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 4096))
            let cycle = (0..<rate).map { frame -> Float in
                let t = 2 * Double.pi * Double(frame) / Double(rate)
                var sample = 0.0
                for frequency in [196, 247, 294] {
                    for h in 1...4 { sample += 0.038 / Double(h) * sin(t * Double(frequency * h)) }
                }
                return Float(sample)
            }
            var cursor = 0
            XCTAssertTrue(graph.inputNode.setManualRenderingInputPCMFormat(format) { count in
                input.frameLength = count
                for i in 0..<Int(count) {
                    let x = cycle[cursor % cycle.count]
                    cursor += 1
                    input.floatChannelData![0][i] = x
                    if channels == 2 { input.floatChannelData![1][i] = x }
                }
                return UnsafePointer(input.audioBufferList)
            })
        }
        return graph
    }

    private func peak(_ engine: AVAudioEngine, _ blocks: Int, frames: AVAudioFrameCount = 512) throws -> Float {
        let output = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: engine.manualRenderingFormat, frameCapacity: frames))
        var peak: Float = 0
        for _ in 0..<blocks {
            guard try engine.renderOffline(frames, to: output) == .success else { throw LibraryError("Manual render failed.") }
            for i in 0..<Int(output.frameLength) { peak = max(peak, abs(output.floatChannelData![0][i])) }
        }
        return peak
    }

    func testLiveInputMonitorAtInterfaceRatesAndBufferSizes() throws {
        for rate in [44_100, 48_000, 96_000] {
            for channels: AVAudioChannelCount in [1, 2] {
                let engine = try graph(guitar: true, rate: rate, channels: channels)
                let graph = try MacStageGraph(engine: engine, instruments: [], guitar: true)
                try graph.start()
                defer { graph.stop() }
                let label = "\(rate) Hz · \(channels) input channels"
                XCTAssertEqual(try peak(engine, 5, frames: 128), 0, accuracy: 0.00001, label)
                graph.setLevel(0.8)
                XCTAssertEqual(try peak(engine, 8, frames: 128), 0, accuracy: 0.00001, label)
                graph.setDry(0.6)
                XCTAssertGreaterThan(try peak(engine, 24, frames: 128), 0.01, label)
                XCTAssertGreaterThan(try peak(engine, 10), 0.01, label)
                graph.setDry(0)
                _ = try peak(engine, 10)
                XCTAssertEqual(try peak(engine, 8), 0, accuracy: 0.00001, label)
            }
        }
    }

    func testEveryLiveInstrumentReadsTheSameAdvancingTransport() async throws {
        let engine = try graph()
        var first = StudioEntry(title: "One")
        first.bpm = 120
        first.song.timeSignature = "6/8"
        first.song.addSection("A")
        first.song.addSection("B")
        for voice in [SoundPatch.Voice.felt, .halo] {
            let part = KeyframeKit.Element.instrument(SoundPatch.samplerID, name: voice.name, patch: .init(voice: voice))
            _ = try first.song.addLayer(part, in: 0)
            first.song.setLevel(0.4, for: part.name, in: 1)
        }
        var second = StudioEntry(first.song)
        second.bpm = 96
        second.song.timeSignature = "3/4"
        let score = try StudioScore(.init(name: "Clock", entries: [first, second]))
        let instruments = try await [InstrumentPatch.sampler(.init(voice: .felt)), InstrumentPatch.sampler(.init(voice: .halo))]
        let rig = try MacStageGraph(engine: engine, instruments: instruments, guitar: false)
        func select(_ index: Int) throws {
            let cue = score.cues[index]
            let routes = cue.layers.enumerated().map { MacStageGraph.Route($0.offset, $0.element) }
            try rig.recall(cue, routes: routes, fade: 0, now: 0)
        }
        func verify(_ sample: Double, bpm: Double, meter: (Double, Int), changed: Bool, line: UInt = #line) throws {
            for instrument in instruments {
                let context = try XCTUnwrap(instrument.auAudioUnit.musicalContextBlock)
                let transport = try XCTUnwrap(instrument.auAudioUnit.transportStateBlock)
                var tempo = 0.0, top = 0.0, bottom = 0, beat = 0.0, offset = 0, downbeat = 0.0, position = 0.0
                var flags: AUHostTransportStateFlags = []
                XCTAssertTrue(context(&tempo, &top, &bottom, &beat, &offset, &downbeat), line: line)
                XCTAssertTrue(transport(&flags, &position, nil, nil), line: line)
                XCTAssertEqual(flags.contains(.moving), true, line: line)
                XCTAssertEqual(flags.contains(.changed), changed, line: line)
                XCTAssertEqual(tempo, bpm, line: line)
                XCTAssertEqual(top, meter.0, line: line)
                XCTAssertEqual(bottom, meter.1, line: line)
                XCTAssertEqual(position, sample, line: line)
                let expected = sample * bpm / 60 / 48_000
                XCTAssertEqual(beat, expected, accuracy: 0.000001, line: line)
                XCTAssertEqual(offset, Int(((ceil(expected) - expected) * 60 / bpm * 48_000).rounded()), line: line)
                XCTAssertEqual(downbeat, floor(expected / 3) * 3, line: line)
            }
        }
        try select(0)
        try rig.start()
        defer { rig.stop() }
        XCTAssertEqual(engine.mainMixerNode.inputFormat(forBus: 0).sampleRate, engine.manualRenderingFormat.sampleRate)
        _ = try peak(engine, 1, frames: 128)
        try verify(0, bpm: 120, meter: (6,8), changed: true)
        _ = try peak(engine, 140)
        _ = try peak(engine, 1, frames: 192)
        _ = try peak(engine, 1, frames: 320)
        try verify(72_000, bpm: 120, meter: (6,8), changed: false)
        _ = try peak(engine, 10)
        try verify(128 + 150 * 512, bpm: 120, meter: (6,8), changed: false)
        try select(1)
        _ = try peak(engine, 1)
        try verify(128 + 151 * 512, bpm: 120, meter: (6,8), changed: false)
        try select(2)
        _ = try peak(engine, 1)
        try verify(0, bpm: 96, meter: (3,4), changed: true)
        _ = try peak(engine, 1, frames: 128)
        try verify(512, bpm: 96, meter: (3,4), changed: false)
    }

    func testBloomReadbackWaitsForTheMatchingAudioBlock() {
        let check = KFCheckBloomControls()
        XCTAssertTrue(check.pendingBeforeRender)
        XCTAssertTrue(check.pendingDuringRender)
        XCTAssertTrue(check.armedAfterRender)
        XCTAssertTrue(check.resetStillPending)
        XCTAssertTrue(check.resetDisarmed)
        XCTAssertTrue(check.panicWon)
        XCTAssertTrue(check.stayedOff)
    }

    func testRealBloomInsertFollowsInputWithoutDryMonitorAndChangesSong() async throws {
        let engine = try graph(guitar: true)
        var entry = StudioEntry(title: "Input")
        entry.song.key = try MusicalKey("G")
        entry.bpm = 91
        entry.song.addSection("One")
        entry.song.addSection("Two")
        var part = KeyframeKit.Element.instrument(SoundPatch.samplerID, name: "Atmosphere", patch: .init(voice: .halo))
        part.setPart(.pad)
        part.bloomVelocity = 83
        _ = try entry.song.addLayer(part, in: 0)
        var bass = KeyframeKit.Element.instrument(SoundPatch.samplerID, name: "Low", patch: .init(voice: .bass))
        bass.setPart(.bass)
        _ = try entry.song.addLayer(bass, in: 1)
        entry.song.setLevel(0.6, for: part.name, in: 0)
        entry.song.setLevel(nil, for: part.name, in: 1)
        entry.song.setLevel(nil, for: bass.name, in: 0)
        entry.song.setLevel(0.8, for: bass.name, in: 1)
        var end = StudioEntry(entry.song)
        end.key = try MusicalKey("Am")
        end.bpm = 77
        var draft = StudioDraft(name: "Graph", entries: [entry, end])
        draft.guitar = GuitarSetup(dynamics: 42, capo: 2)
        let cues = try StudioScore(draft).cues
        let pad = try await InstrumentPatch.sampler(.init(voice: .halo))
        let low = try await InstrumentPatch.sampler(.init(voice: .bass))
        let stage = try MacStageGraph(engine: engine, instruments: [pad, low], guitar: true)
        func recall(_ i: Int, fade: Double = 0, now: Double = 0) throws {
            let routes = cues[i].layers.enumerated().map { MacStageGraph.Route($0.offset, $0.element) }
            try stage.recall(cues[i], routes: routes, fade: fade, now: now)
        }
        try recall(0)
        stage.setLevel(0.8)
        try stage.start()
        defer { stage.stop() }
        XCTAssertEqual(stage.parameter("key"), 8)
        XCTAssertEqual(stage.parameter("tempo"), 91)
        XCTAssertEqual(stage.parameter("capo"), 2)
        XCTAssertEqual(stage.parameter("dynamics"), 42)
        XCTAssertEqual(stage.parameter("velocity"), 83)
        XCTAssertEqual(stage.levels, [0.6, 0])
        XCTAssertEqual(try peak(engine, 2), 0, accuracy: 0.0001, "The dry monitor must start closed")
        let wet = try peak(engine, 210)
        XCTAssertEqual(stage.parameter("enable"), 1)
        print("Bloom through Mac instrument with dry guitar off · peak \(wet) · attacks \(stage.read().attacks)")
        XCTAssertGreaterThan(stage.read().attacks, 0)
        XCTAssertGreaterThan(wet, 0.001)
        try recall(1, fade: 2, now: 4)
        stage.tick(5)
        XCTAssertEqual(stage.levels, [0.3, 0.4])
        try recall(0, fade: 1, now: 5)
        stage.tick(5.5)
        XCTAssertEqual(stage.levels[0], 0.45, accuracy: 0.001)
        XCTAssertEqual(stage.levels[1], 0.2, accuracy: 0.001)
        stage.tick(6)
        XCTAssertEqual(stage.levels, [0.6, 0])
        stage.setHold(true)
        XCTAssertEqual(stage.parameter("hold"), 1)
        try recall(2)
        XCTAssertEqual(stage.parameter("key"), 1) // A minor shares C's relative major
        XCTAssertEqual(stage.parameter("tempo"), 77)
        XCTAssertEqual(stage.parameter("hold"), 0)
        stage.setBloomEnabled(false)
        try stage.recall(cues[2], routes: [], fade: 0, now: 9)
        _ = try peak(engine, 10)
        XCTAssertEqual(try peak(engine, 16), 0, accuracy: 0.0001)
        stage.setDry(0.8)
        XCTAssertGreaterThan(try peak(engine, 24), 0.002)
    }

    func testKeyboardBankReleaseAndNoInputOnInstrumentOnlySet() async throws {
        let engine = try graph()
        let piano = try await InstrumentPatch.sampler(.init(voice: .organ, release: 0.04))
        var song = StudioEntry(title: "Keys")
        song.key = try MusicalKey("D")
        song.song.playedKey = try MusicalKey("C")
        song.song.elements = [.instrument(SoundPatch.samplerID, name: "Keys", patch: .init(voice: .organ))]
        let cue = try StudioScore(StudioDraft(name: "Test", entries: [song])).cues[0]
        let stage = try MacStageGraph(engine: engine, instruments: [piano], guitar: false)
        try stage.recall(cue, routes: [.init(0, cue.layers[0])], fade: 0, now: 0)
        stage.setLevel(1)
        try stage.start()
        defer { stage.stop() }
        XCTAssertNil(stage.read().level)
        XCTAssertEqual(try peak(engine, 12), 0)
        stage.keyboard(0x94, 60, 93)
        XCTAssertGreaterThan(try peak(engine, 42), 0.001)
        stage.keyboard(0xB4, 64, 127)
        stage.keyboard(0x84, 60, 0)
        XCTAssertGreaterThan(try peak(engine, 15), 0.001)
        stage.releaseKeys()
        _ = try peak(engine, 60)
        XCTAssertLessThan(try peak(engine, 8), 0.0001)
        stage.keyboard(0x90, 65, 95)
        XCTAssertGreaterThan(try peak(engine, 16), 0.001)
        try stage.recall(cue, routes: [], fade: 0, now: 1)
        _ = try peak(engine, 12)
        XCTAssertEqual(try peak(engine, 10), 0)
        XCTAssertThrowsError(try stage.recall(cue, routes: [.init(9, cue.layers[0])], fade: 0, now: 2))
    }
}
#endif
