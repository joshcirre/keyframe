import AVFoundation
import BloomCore
import KeyframeKit

/// Only generated control events enter the isolated graph. Part routing,
/// articulation and dynamics are produced by Bloom's own performance engine.
public enum SoundCheck {
    public struct Event: Equatable, Sendable {
        public let frame: Int
        public let bytes: [UInt8]
    }

    public static func events(for phrase: StudioPhrase) throws -> [Event] {
        try phrase.validate()
        if let part = phrase.part {
            let parts: [BloomPart] = [.pad, .strings, .synth, .steel, .bass]
            let chords = phrase.harmony.map { KFChord(root: Int32($0.root), minor: $0.minor ? 1 : 0, bass: Int32($0.bass)) }
            var events = [KFEvent](repeating: KFEvent(), count: 8_192)
            let count = KFRehearse(chords, Int32(chords.count), Int32(phrase.frames), Double(phrase.bpm),
                Int32(parts.firstIndex(of: part)!), Int32(BloomStyle.allCases.firstIndex(of: phrase.style)!),
                Int32(phrase.velocity), Int32(phrase.dynamics), &events, 8_192)
            guard count > 0 else { throw LibraryError("Bloom could not voice this part. Check its role and style.") }
            return events.prefix(Int(count)).map { Event(frame: Int($0.frame), bytes: [$0.status, $0.a, $0.b]) }
        }
        var events: [Event] = []
        for (index, chord) in phrase.harmony.enumerated() {
            let begin = phrase.frames * index / phrase.harmony.count
            let end = phrase.frames * (index + 1) / phrase.harmony.count
            let root = 55 + (chord.root + 5) % 12 + 12 * phrase.octave
            var notes = chord.intervals.map { root + $0 }
            if chord.bass != chord.root { notes.insert(root - (chord.root - chord.bass + 12) % 12, at: 0) }
            for note in notes {
                events.append(Event(frame: begin, bytes: [0x90, UInt8(note), UInt8(phrase.velocity)]))
            }
            for note in notes.reversed() {
                events.append(Event(frame: end - min((end - begin) / 6, 12_000), bytes: [0x80, UInt8(note), 0]))
            }
        }
        return events
    }

    // A cancelled preload can still be uninitializing its Audio Units when
    // Listen starts the next offline graph. Core Audio can abort if those
    // lifecycles overlap. Only protect the start and teardown of these
    // short-lived graphs. Rendering and live audio never take this lock.
    private static let offlineLifecycle = NSLock()

    /// Render a fresh instance and any local inserts at a fixed audition gain.
    /// Per-track normalization would erase the relative dynamics of the mix.
    public static func render(_ phrase: StudioPhrase, instrument: AVAudioUnit, effects: [AVAudioUnit] = []) throws -> Data {
        let messages = try events(for: phrase)
        let au = instrument.auAudioUnit
        guard au.outputBusses.count > 0, let send = au.scheduleMIDIEventBlock,
              effects.allSatisfy({ $0.auAudioUnit.inputBusses.count > 0 && $0.auAudioUnit.outputBusses.count > 0 }) else {
            throw LibraryError("This instrument or insert has no compatible audio or MIDI bus.")
        }
        try Task.checkCancellation()
        let graph = AVAudioEngine()
        let rate = Double(StudioPhrase.rate)
        let format = AVAudioFormat(standardFormatWithSampleRate: rate, channels: 2)!
        let block: AVAudioFrameCount = 256
        try graph.enableManualRenderingMode(.offline, format: format, maximumFrameCount: block)
        let units = [instrument] + effects
        let clock = OfflineClock()
        let context = clock.context(phrase)
        for unit in units {
            graph.attach(unit)
            unit.auAudioUnit.musicalContextBlock = context
            unit.auAudioUnit.transportStateBlock = { flags, position, _, _ in
                flags?.pointee = [.moving]
                position?.pointee = Double(clock.frame)
                return true
            }
        }
        defer {
            offlineLifecycle.withLock {
                graph.stop()
                for unit in units.reversed() {
                    unit.auAudioUnit.musicalContextBlock = nil
                    unit.auAudioUnit.transportStateBlock = nil
                    graph.detach(unit)
                }
            }
        }
        for (i, unit) in units.enumerated() {
            let output = i + 1 < units.count ? units[i + 1] as AVAudioNode : graph.mainMixerNode
            graph.connect(unit, to: output, format: format)
        }
        try offlineLifecycle.withLock {
            try Task.checkCancellation()
            graph.prepare()
            try graph.start()
        }
        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: block)!
        var pcm = [Int16](repeating: 0, count: 2 * phrase.frames)
        var frame = 0, event = 0
        var peak: Float = 0
        while frame < phrase.frames {
            try Task.checkCancellation()
            clock.frame = frame
            let size = min(Int(block), phrase.frames - frame)
            while event < messages.count && messages[event].frame < frame + size {
                let message = messages[event]
                message.bytes.withUnsafeBufferPointer {
                    send(AUEventSampleTimeImmediate + Int64(max(0, message.frame - frame)), 0, 3, $0.baseAddress!)
                }
                event += 1
            }
            guard try graph.renderOffline(AVAudioFrameCount(size), to: buffer) == .success,
                  buffer.frameLength == size, let samples = buffer.floatChannelData else {
                throw LibraryError("This Audio Unit could not render offline.")
            }
            for i in 0..<size {
                let fade = min(1, Float(frame + i) / 80, Float(phrase.frames - 1 - frame - i) / 640)
                for c in 0..<2 {
                    let sample = samples[c][i]
                    guard sample.isFinite else { throw LibraryError("This sound produced invalid audio.") }
                    peak = max(peak, abs(sample))
                    pcm[(frame + i) * 2 + c] = Int16(32767 * max(-1, min(1, sample * fade * 0.5)))
                }
            }
            frame += size
        }
        guard peak > 0.0001 else { throw LibraryError("This sound returned silence. Check the preset or choose a Mac substitute.") }
        return pcm.withUnsafeBytes { Data($0) }
    }

    // Manual rendering advances serially. The host updates the frame just
    // before each call so tempo-synced effects get the same grid as the part.
    private final class OfflineClock {
        var frame = 0
        func context(_ phrase: StudioPhrase) -> AUHostMusicalContextBlock {
            let samplesPerBeat = Double(StudioPhrase.rate) * 60 / Double(phrase.bpm)
            let barLength = Double(phrase.numerator) * 4 / Double(phrase.denominator)
            return { [self] tempo, numerator, denominator, beat, offset, downbeat in
                let position = Double(frame) / samplesPerBeat
                tempo?.pointee = Double(phrase.bpm)
                numerator?.pointee = Double(phrase.numerator)
                denominator?.pointee = phrase.denominator
                beat?.pointee = position
                offset?.pointee = Int(((ceil(position) - position) * samplesPerBeat).rounded())
                downbeat?.pointee = floor(position / barLength) * barLength
                return true
            }
        }
    }
}
