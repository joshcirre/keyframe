#if os(macOS)
import AVFoundation
import KeyframeKit
import XCTest
@testable import KeyframePlayback

final class CueDeckTests: XCTestCase {
    func testOneClockLevelsPanLoopCrossfadeAndPanic() throws {
        let deck = CueDeck()
        let graph = AVAudioEngine()
        let format = AVAudioFormat(standardFormatWithSampleRate: 44100, channels: 2)!
        try graph.enableManualRenderingMode(.offline, format: format, maximumFrameCount: 512)
        let node = deck.makeSource()
        graph.attach(node)
        graph.connect(node, to: graph.mainMixerNode, format: format)
        try graph.start()
        defer { graph.stop() }
        let block = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 512)!
        func advance(_ n: Int) throws -> (Float, Float) {
            XCTAssertEqual(try graph.renderOffline(AVAudioFrameCount(n), to: block), .success)
            let samples = try XCTUnwrap(block.floatChannelData)
            return (samples[0][n - 1], samples[1][n - 1])
        }
        let a = [Int16](repeating: 16384, count: 2 * 341).withUnsafeBytes { Data($0) }
        let b = [Int16](repeating: -8192, count: 2 * 341).withUnsafeBytes { Data($0) }
        XCTAssertThrowsError(try deck.queue([a, b.dropLast(4)], gains: [0,0], pans: [0,0], fade: 0, align: false))
        try deck.queue([a,b], gains: [0.5, 1], pans: [-1, 1], fade: 0, align: false)
        let mixed = try advance(512)
        XCTAssertEqual(mixed.0, 0.25, accuracy: 0.0001)
        XCTAssertEqual(mixed.1, -0.25, accuracy: 0.0001)
        XCTAssertEqual(deck.playhead, 171)
        deck.adjust([1,0])
        let ramp = try advance(128)
        XCTAssertEqual(ramp.0, 0.375, accuracy: 0.0001)
        XCTAssertEqual(ramp.1, -0.125, accuracy: 0.0001)
        let solo = try advance(128)
        XCTAssertEqual(solo.0, 0.5, accuracy: 0.0001)
        XCTAssertEqual(solo.1, 0)
        XCTAssertEqual(deck.playhead, 86)
        try deck.queue([b], gains: [1], pans: [0], fade: 512 / 44100, align: true)
        let middle = try advance(256)
        XCTAssertEqual(deck.playhead, 1)
        XCTAssertEqual(middle.0, 0.125, accuracy: 0.0001)
        XCTAssertEqual(middle.1, -0.125, accuracy: 0.0001)
        let end = try advance(256)
        XCTAssertEqual(end.0, -0.25, accuracy: 0.0001)
        XCTAssertEqual(end.1, -0.25, accuracy: 0.0001)
        // A pending scene and the tail must both be gone after panic.
        try deck.queue([a], gains: [1], pans: [0], fade: 2, align: false)
        deck.silence()
        let off = try advance(256)
        XCTAssertEqual(off.0, 0)
        XCTAssertEqual(off.1, 0)
        XCTAssertEqual(deck.playhead, 0)
        try deck.queue([a], gains: [1], pans: [0], fade: 0, align: false)
        XCTAssertEqual(try advance(256).0, 0.5, accuracy: 0.0001)
    }
}
#endif
