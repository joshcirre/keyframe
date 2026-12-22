import AudioToolbox
import Synchronization

/// The tempo, play state and song position that hosted Audio Units read while rendering.
///
/// The main thread writes tempo and play state. The render thread advances the position
/// once per cycle through `beginCycle`, and every plugin reads the same values in that
/// cycle. Everything is a plain atomic, so nothing here locks or allocates.
final class HostTransportClock: Sendable {

    // Written by the main thread
    private let tempo: Atomic<UInt64>
    private let sampleRate = Atomic<UInt64>((48000.0).bitPattern)
    private let playing = Atomic<Bool>(true)
    /// Goes up when transport starts, stops or jumps back to the top.
    private let transportChanges = Atomic<UInt64>(1)
    private let restarts = Atomic<UInt64>(0)

    // Written only by the render thread
    private let beat = Atomic<UInt64>((0.0).bitPattern)
    private let sample = Atomic<UInt64>((0.0).bitPattern)
    private let previousFrames = Atomic<UInt32>(0)
    private let seenTransportChanges = Atomic<UInt64>(0)
    private let seenRestarts = Atomic<UInt64>(0)
    private let changedThisCycle = Atomic<Bool>(false)

    init(tempo: Double = 120) {
        self.tempo = Atomic<UInt64>(tempo.bitPattern)
    }

    // MARK: - Main Thread

    func setTempo(_ bpm: Double) {
        guard bpm.isFinite, bpm > 0 else { return }
        tempo.store(bpm.bitPattern, ordering: .relaxed)
    }

    func setSampleRate(_ rate: Double) {
        guard rate.isFinite, rate > 0 else { return }
        sampleRate.store(rate.bitPattern, ordering: .relaxed)
    }

    /// Starting transport begins again from beat 0.
    func setPlaying(_ isPlaying: Bool) {
        let wasPlaying = playing.exchange(isPlaying, ordering: .relaxed)
        if isPlaying {
            restarts.wrappingAdd(1, ordering: .relaxed)
        }
        if isPlaying || wasPlaying {
            transportChanges.wrappingAdd(1, ordering: .releasing)
        }
    }

    // MARK: - Render Thread

    /// Move the position to the start of the cycle that is about to render.
    func beginCycle(frameCount: UInt32) {
        let changes = transportChanges.load(ordering: .acquiring)
        changedThisCycle.store(changes != seenTransportChanges.load(ordering: .relaxed), ordering: .relaxed)
        seenTransportChanges.store(changes, ordering: .relaxed)

        let restartCount = restarts.load(ordering: .relaxed)
        let isPlaying = playing.load(ordering: .relaxed)

        if restartCount != seenRestarts.load(ordering: .relaxed) {
            seenRestarts.store(restartCount, ordering: .relaxed)
            beat.store((0.0).bitPattern, ordering: .relaxed)
            sample.store((0.0).bitPattern, ordering: .relaxed)
        } else {
            let frames = Double(previousFrames.load(ordering: .relaxed))
            let beatsPerSample = value(tempo) / 60 / value(sampleRate)
            beat.store((value(beat) + frames * beatsPerSample).bitPattern, ordering: .relaxed)
            sample.store((value(sample) + frames).bitPattern, ordering: .relaxed)
        }
        previousFrames.store(isPlaying ? frameCount : 0, ordering: .relaxed)
    }

    var beatPosition: Double { value(beat) }
    var samplePosition: Double { value(sample) }

    private func value(_ bits: borrowing Atomic<UInt64>) -> Double {
        Double(bitPattern: bits.load(ordering: .relaxed))
    }

    // MARK: - Host Blocks

    /// Capture only the clock. Capturing a channel strip here would retain it, and could
    /// free it, on the render thread.
    func makeMusicalContextBlock() -> AUHostMusicalContextBlock {
        { [self] tempoOut, numerator, denominator, beatOut, offsetToNextBeat, measureDownbeat in
            let bpm = value(tempo)
            let position = value(beat)

            tempoOut?.pointee = bpm
            numerator?.pointee = 4
            denominator?.pointee = 4
            beatOut?.pointee = position
            offsetToNextBeat?.pointee = Int(((position.rounded(.up) - position) * 60 / bpm * value(sampleRate)).rounded())
            measureDownbeat?.pointee = (position / 4).rounded(.down) * 4
            return true
        }
    }

    func makeTransportStateBlock() -> AUHostTransportStateBlock {
        { [self] flags, samplePosition, cycleStart, cycleEnd in
            var rawFlags: UInt = 0
            if changedThisCycle.load(ordering: .relaxed) {
                rawFlags |= AUHostTransportStateFlags.changed.rawValue
            }
            if playing.load(ordering: .relaxed) {
                rawFlags |= AUHostTransportStateFlags.moving.rawValue
            }

            flags?.pointee = AUHostTransportStateFlags(rawValue: rawFlags)
            samplePosition?.pointee = value(sample)
            cycleStart?.pointee = 0
            cycleEnd?.pointee = 0
            return true
        }
    }
}
