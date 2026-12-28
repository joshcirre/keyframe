import AVFAudio
import XCTest

final class SignalMeterTests: XCTestCase {
    private func buffer(interleaved: Bool = false) throws -> AVAudioPCMBuffer {
        let format = try XCTUnwrap(AVAudioFormat(commonFormat: .pcmFormatFloat32,
                                                 sampleRate: 48_000, channels: 2, interleaved: interleaved))
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 1024))
        buffer.frameLength = 1024
        for part in UnsafeMutableAudioBufferListPointer(buffer.mutableAudioBufferList) {
            memset(part.mData!, 0, Int(part.mDataByteSize))
        }
        return buffer
    }

    func testShortRightChannelPeakSurvivesUntilTheNextRead() throws {
        let meter = SignalMeter()
        let pulse = try buffer()
        let silence = try buffer()
        // The original channel meter only examined every 16th or 32nd
        // frame of the left channel, and the last buffer won.
        pulse.floatChannelData![1][113] = -0.5
        meter.observe(pulse)
        meter.observe(silence)
        XCTAssertEqual(meter.takeDecibels(), -6.0206, accuracy: 0.001)
        XCTAssertEqual(meter.takeDecibels(), SignalMeter.floor)
    }

    #if !os(macOS)
    func testHiddenMeterSkipsBuffersAndResumesOnTheNextPeak() throws {
        let meter = SignalMeter()
        let audio = try buffer()
        audio.floatChannelData![0][113] = 1
        meter.setObserving(false)
        meter.observe(audio)
        XCTAssertEqual(meter.takeDecibels(), SignalMeter.floor)
        meter.setObserving(true)
        audio.floatChannelData![0][113] = 0.25
        meter.observe(audio)
        XCTAssertEqual(meter.takeDecibels(), -12.0412, accuracy: 0.001)
    }
    #endif

    func testLouderPeakWinsAcrossBuffersAndChannels() throws {
        let meter = SignalMeter()
        let audio = try buffer()
        let samples = try XCTUnwrap(audio.floatChannelData)
        samples[0][3] = -0.25
        samples[1][9] = 0.125
        meter.observe(audio)
        samples[1][9] = 1
        meter.observe(audio)
        samples[1][9] = 0
        meter.observe(audio)
        XCTAssertEqual(meter.takeDecibels(), 0, accuracy: 0.001)
        meter.observe(audio)
        XCTAssertEqual(meter.takeDecibels(), -12.0412, accuracy: 0.001)
    }

    func testLastInterleavedSampleIsIncluded() throws {
        let meter = SignalMeter()
        let audio = try buffer(interleaved: true)
        audio.floatChannelData![0][2047] = -0.75
        meter.observe(audio)
        XCTAssertEqual(meter.takeDecibels(), -2.4988, accuracy: 0.001)
    }

    func testSilenceAndInvalidInputStayFinite() throws {
        let meter = SignalMeter()
        let audio = try buffer()
        meter.observe(audio)
        XCTAssertEqual(meter.takeDecibels(), SignalMeter.floor)
        audio.floatChannelData![0][0] = .infinity
        audio.floatChannelData![1][1] = .nan
        meter.observe(audio)
        XCTAssertEqual(meter.takeDecibels(), SignalMeter.floor)
        audio.frameLength = 0
        meter.observe(audio)
        XCTAssertEqual(meter.takeDecibels(), SignalMeter.floor)
    }
}
