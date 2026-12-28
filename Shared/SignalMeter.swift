import Accelerate
import AVFAudio
#if os(macOS)
import os
#else
import Synchronization
#endif

/// One input for each mixer tap. Keep the highest sample between screen
/// updates, even if the following buffer contains silence.
final class SignalMeter: Sendable {
    static let floor: Float = -60

    #if os(macOS)
    // The Mac target still supports macOS 14. The tap can skip a sample if
    // the UI is reading it, but it must never wait for the UI.
    private let magnitude = OSAllocatedUnfairLock(initialState: Float.zero)
    #else
    private let magnitude = Atomic<UInt32>(0)
    // Mixer taps stay connected across display changes. Skip the per-channel
    // peak scans while the stage is hidden without touching the audio graph.
    private let observing = Atomic<Bool>(true)

    func setObserving(_ enabled: Bool) {
        observing.store(enabled, ordering: .relaxed)
    }
    #endif

    func observe(_ buffer: AVAudioPCMBuffer) {
        #if !os(macOS)
        guard observing.load(ordering: .relaxed) else { return }
        #endif
        guard buffer.frameLength > 0, let samples = buffer.floatChannelData else { return }
        let channels = Int(buffer.format.channelCount)
        guard channels > 0 else { return }
        let interleaved = buffer.format.isInterleaved
        let count = vDSP_Length(buffer.frameLength) * vDSP_Length(interleaved ? channels : 1)
        var peak: Float = 0
        for index in 0..<(interleaved ? 1 : channels) {
            var value: Float = 0
            vDSP_maxmgv(samples[index], 1, &value, count)
            if value.isFinite { peak = max(peak, value) }
        }
        guard peak > 0 else { return }

        #if os(macOS)
        _ = magnitude.withLockIfAvailable { [peak] stored in stored = max(stored, peak) }
        #else
        // Positive, finite Float values sort in the same order as their bits.
        _ = magnitude.max(peak.bitPattern, ordering: .relaxed)
        #endif
    }

    /// Read on the UI thread. With no more samples the meter decays to silence.
    func takeDecibels() -> Float {
        #if os(macOS)
        let peak = magnitude.withLock { value in
            defer { value = 0 }
            return value
        }
        #else
        let peak = Float(bitPattern: magnitude.exchange(0, ordering: .relaxed))
        #endif
        return peak > 0 ? max(Self.floor, 20 * log10(peak)) : Self.floor
    }
}
