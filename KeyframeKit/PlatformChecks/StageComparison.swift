import AVFoundation
@testable import KeyframeKit
import KeyframePlayback
import Network
import XCTest

/// Compiled into both native test targets. These attachments are the actual
/// output of each platform's playback path, using one isolated test chord.
@MainActor
final class StageComparison: XCTestCase {
    func testAcousticSoundCheckOnThisPlatform() async throws {
        var entry = StudioEntry(title: "Line check")
        entry.bpm = 96
        entry.song.key = try MusicalKey("G")
        entry.song.addSection("Held chord")
        let parts: [(SoundPatch.Voice, BloomPart?, BloomStyle, Double)] = [
            (.halo, .pad, .simple, 0.64), (.strings, .strings, .simple, 0.48),
            (.pulse, .synth, .eighths, 0.32), (.bass, .bass, .simple, 0.59), (.steel, .steel, .simple, 0.43),
            (.felt, nil, .simple, 0.6)
        ]
        for (voice, part, style, gain) in parts {
            var layer = KeyframeKit.Element.instrument(SoundPatch.samplerID, name: voice.rawValue,
                patch: SoundPatch(voice: voice, tone: 0.55))
            layer.setPart(part)
            if part != nil { layer.bloomStyle = style; layer.bloomVelocity = 77 }
            _ = try entry.song.addLayer(layer, in: 0, level: gain)
        }
        var set = StudioDraft(name: "Line check", entries: [entry])
        set.guitar = GuitarSetup(level: 0, dynamics: 62)
        let cue = try XCTUnwrap(StudioScore(set).cues.first)
        #if os(iOS)
        // Use the Mac client's real paired exchange on loopback so the
        // captured samples include wire encoding and response validation.
        let device = UUID()
        let instruments = DeviceInventory.Plugin.installed()
        let root = URL.temporaryDirectory.appending(path: "LineCheck-\(UUID())", directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: root) }
        let sounds = SoundLibrary(directory: root.appending(path: "Sounds"), device: device)
        let mac = Library(directory: root.appending(path: "Mac"))
        let paired = PairingStore.standard(for: mac)
        let client = NearbyClient(library: mac, pairings: paired, macName: "Studio test")
        let host = NearbyHost(deviceID: device, deviceName: "Test iPad",
                              pairings: PairingStore(file: root.appending(path: "TestPairings.json"))) { _ in
            XCTFail("Sound checks must not send a setlist")
            throw LibraryError("Unexpected setlist")
        }
        host.onProbeRequested = { request in
            try await sounds.soundCheck(request, installed: { instruments }, channels: []) { true }
        }
        func endpoint() async throws -> NWEndpoint {
            for _ in 0..<500 where (host.port?.rawValue ?? 0) == 0 { try await Task.sleep(for: .milliseconds(20)) }
            return .hostPort(host: "127.0.0.1", port: try XCTUnwrap(host.port))
        }
        host.start()
        defer { host.stop(); sounds.cancel() }
        _ = try await client.pair(code: host.beginPairing(), with: endpoint())
        let destination = try await endpoint()
        let connection = try XCTUnwrap(paired.all().first)
        XCTAssertEqual(connection.deviceID, device)
        #else
        var tracks: [Data] = []
        #endif
        for layer in cue.layers {
            let phrase = StudioPhrase(cue: cue, layer: layer)
            let id = try XCTUnwrap(layer.element.plugin)
            let patch = try XCTUnwrap(layer.element.patch)
            #if os(iOS)
            let request = StudioProbe(device: device, source: .instrument(plugin: id, version: nil, patch: patch), phrase: phrase)
            if !sounds.checksAllowed {
                do {
                    _ = try await client.requestProbe(request, from: destination, pairing: connection)
                    XCTFail("The device needs explicit permission")
                } catch is StudioProbe.Unavailable {}
                sounds.allowChecks(true)
            }
            let data = try await client.requestProbe(request, from: destination, pairing: connection)
            #else
            let source = StageRoute.Source.mac(StageProgram(id, patch: patch))
            let data = try await StageStem(source: source, phrase: phrase).render(using: StudioStorage())
            tracks.append(data)
            #endif
            XCTAssertEqual(data.count, 4 * phrase.frames)
            let peak = data.withUnsafeBytes { $0.bindMemory(to: Int16.self).map { abs(Int($0)) }.max() ?? 0 }
            XCTAssertGreaterThan(peak, 32, layer.id)
            XCTAssertLessThan(peak, 32767, layer.id)
            let attachment = XCTAttachment(data: data, uniformTypeIdentifier: "public.data")
            attachment.name = "render-\(layer.id)"
            attachment.lifetime = .keepAlways
            add(attachment)
            print("Stereo sound check \(layer.id) · peak \(peak) · \(phrase.frames) frames · gain \(layer.level)")
        }
        #if os(macOS)
        add(try Self.checkedMix(tracks, cue: cue, name: "render-mix"))
        #endif
    }

    #if os(macOS)
    /// Capture the final output of the real rehearsal deck, including its
    /// master, cue levels and anti-click ramp. A shared start is audible here.
    static func checkedMix(_ tracks: [Data], cue: StudioScore.Cue, solo: StudioScore.Layer? = nil,
                           name: String) throws -> XCTAttachment {
        let frames = try XCTUnwrap(tracks.first?.count) / 4
        let layers = solo.map { [$0] } ?? cue.audible
        XCTAssertEqual(tracks.count, layers.count)
        let gains = layers.map { $0.level * 0.68 }
        let deck = CueDeck()
        let engine = AVAudioEngine()
        let source = deck.makeSource()
        let format = source.outputFormat(forBus: 0)
        try engine.enableManualRenderingMode(.offline, format: format, maximumFrameCount: 512)
        engine.attach(source)
        engine.connect(source, to: engine.mainMixerNode, format: format)
        try engine.start()
        defer { engine.stop() }
        try deck.queue(tracks, gains: gains, pans: layers.map(\.pan), fade: 0, align: false)
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 512))
        var mix = [Int16]()
        var peak: Float = 0
        var cursor = 0
        while cursor < frames {
            let size = min(frames - cursor, 512)
            XCTAssertEqual(try engine.renderOffline(AVAudioFrameCount(size), to: buffer), .success)
            let output = try XCTUnwrap(buffer.floatChannelData)
            for index in 0..<size {
                for channel in 0...1 {
                    let sample = output[channel][index]
                    peak = max(peak, abs(sample))
                    mix.append(Int16(clamping: Int((sample * 32768).rounded())))
                }
            }
            cursor += size
        }
        XCTAssertEqual(deck.playhead, 0)
        XCTAssertGreaterThan(peak, solo == nil ? 0.02 : 0.001, name)
        XCTAssertLessThan(peak, 1)
        var expected = [Float](repeating: 0, count: mix.count)
        for (data, gain) in zip(tracks, gains) {
            data.withUnsafeBytes { bytes in
                for (i, value) in bytes.bindMemory(to: Int16.self).enumerated() { expected[i] += Float(value) * Float(gain) }
            }
        }
        // Ignore the initial two milliseconds of gain ramp.
        var maxError: Float = 0
        for i in 192..<mix.count { maxError = max(maxError, abs(expected[i] - Float(mix[i]))) }
        XCTAssertLessThan(maxError, 1)
        print("Deck mix · \(frames) frames · peak \(peak) · largest rounding error \(maxError)")
        let attachment = XCTAttachment(data: mix.withUnsafeBytes { Data($0) }, uniformTypeIdentifier: "public.data")
        attachment.name = name
        attachment.lifetime = .keepAlways
        return attachment
    }
    #endif
}
