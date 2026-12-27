import AVFoundation
import XCTest
import KeyframeKit

final class StudioAudioTests: XCTestCase {
    private final class TestPlayer: StudioClipPlayer, @unchecked Sendable {
        var volume: Float = 1
        var duration: TimeInterval = 0
        var starts = 0
        var stops = 0
        var didStop: (() -> Void)?
        let prepare: () -> Bool

        init(prepare: @escaping () -> Bool) { self.prepare = prepare }
        func prepareToPlay() -> Bool { prepare() }
        func play() -> Bool { starts += 1; return true }
        func stop() { stops += 1; didStop?() }
    }

    @MainActor func testCancellingWhileOutputOpensDoesNotPlayALateNote() async throws {
        let waiting = expectation(description: "Preparing preview output")
        let resume = DispatchSemaphore(value: 0)
        let player = TestPlayer {
            XCTAssertFalse(Thread.isMainThread)
            waiting.fulfill()
            return resume.wait(timeout: .now() + 5) == .success
        }
        let stopped = expectation(description: "Discard prepared player")
        player.didStop = { stopped.fulfill() }
        let output = StudioPreviewOutput { _, _ in player }
        let preview = Task { try await output.play(Data()) }
        await fulfillment(of: [waiting], timeout: 3)
        preview.cancel()
        resume.signal()
        do {
            try await preview.value
            XCTFail("A cancelled preview started")
        } catch is CancellationError {}
        await fulfillment(of: [stopped], timeout: 3)
        XCTAssertEqual(player.starts, 0)
        XCTAssertEqual(player.stops, 1)
    }

    func testUnavailableOutputStopsBeforePlayingAndTheNextPreviewRecovers() async throws {
        let missing = TestPlayer { false }
        let next = TestPlayer { true }
        let output = StudioPreviewOutput { data, _ in data.isEmpty ? missing : next }
        do {
            try await output.play(Data())
            XCTFail("Unavailable output was ignored")
        } catch { XCTAssertTrue(error.localizedDescription.contains("audio output")) }
        XCTAssertEqual(missing.starts, 0)
        XCTAssertEqual(missing.stops, 1)
        try await output.play(Data([1]))
        XCTAssertEqual(next.starts, 1)
        XCTAssertEqual(next.stops, 1)
        XCTAssertEqual(next.volume, 0.5)
    }

    func testSwitchOutputsAfterAStalledPreviewWithoutPlayingTheLateClip() async throws {
        let resume = DispatchSemaphore(value: 0)
        let stopped = expectation(description: "Old device discarded")
        let waiting = expectation(description: "Blocked on audio")
        let blocked = TestPlayer {
            waiting.fulfill()
            return resume.wait(timeout: .now() + 8) == .success
        }
        blocked.didStop = { stopped.fulfill() }
        let next = TestPlayer { true }
        let output = StudioPreviewOutput(timeout: 0.8) { _, choice in
            if let choice { XCTAssertEqual(choice, "headphones"); return next }
            return blocked
        }
        let first = Task { try await output.play(Data()) }
        await fulfillment(of: [waiting], timeout: 3)
        do {
            try await first.value
            XCTFail("Expected a timeout")
        } catch { XCTAssertTrue(error.localizedDescription.contains("speaker button")) }
        try await output.play(Data(), through: "headphones")
        XCTAssertEqual(next.starts, 1)
        resume.signal()
        await fulfillment(of: [stopped], timeout: 3)
        XCTAssertEqual(blocked.starts, 0)
    }

    func testEveryStudioVoiceRendersFromTheActualProgramWithoutPlayingIt() throws {
        for voice in SoundPatch.Voice.allCases {
            let audio = try VoiceAudition.render(SoundPatch(voice: voice))
            let info = try AVAudioPlayer(data: audio)
            XCTAssertEqual(info.duration, 2.60, accuracy: 0.01, voice.name)
            let temp = URL.temporaryDirectory.appending(path: "\(UUID()).wav")
            defer { try? FileManager.default.removeItem(at: temp) }
            try audio.write(to: temp)
            let file = try AVAudioFile(forReading: temp)
            let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(file.length)))
            try file.read(into: buffer)
            let samples = UnsafeBufferPointer(start: try XCTUnwrap(buffer.floatChannelData?[0]), count: Int(buffer.frameLength))
            let peak = samples.reduce(0) { max($0, abs($1)) }
            XCTAssertGreaterThan(peak, 0.0001, voice.name)
            XCTAssertLessThanOrEqual(peak, 0.501, voice.name)
            XCTAssertEqual(samples.first, 0)
            XCTAssertEqual(samples.last, 0)
        }
    }

    func testRendersEditsAndRejectsWrongParameters() throws {
        let first = try VoiceAudition.render(SoundPatch(voice: .halo))
        let second = try VoiceAudition.render(SoundPatch(voice: .halo, attack: 0.005, release: 0.09, tone: 0.2))
        XCTAssertNotEqual(first, second)
        XCTAssertThrowsError(try VoiceAudition.render(SoundPatch(voice: .halo, attack: -4)))
    }
}
