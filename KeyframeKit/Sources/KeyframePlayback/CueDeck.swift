#if os(macOS)
import AVFoundation
import KeyframeKit
import StudioBloom

/// All the stems enter the same render callback, including on a loop wrap.
/// Queue, level changes and silence are serialized by the UI. The offline
/// source and the device queue use the same mixer.
/// Use one consumer per deck. Device calls must share a serial worker.
public final class CueDeck: @unchecked Sendable {
    private let engine = KFStageDeck()
    private let control = NSLock()

    public init() {}

    public func makeSource() -> AVAudioSourceNode { engine.makeSource() }
    public var playhead: Int { Int(engine.playhead) }
    public func openOutput(_ uid: String) -> Bool { engine.openOutput(uid) }
    public var outputRunning: Bool { engine.outputRunning }
    public func closeOutput() { engine.closeOutput() }

    public func queue(_ buffers: [Data], gains: [Double], pans: [Double], fade: Double, align: Bool) throws {
        let valid = control.withLock {
            engine.queue(buffers, levels: gains.map { NSNumber(value: $0) }, pans: pans.map { NSNumber(value: $0) },
                         fade: fade, align: align)
        }
        guard valid else {
            throw LibraryError("These sounds have different lengths. Rebuild the cue to play them together.")
        }
    }

    public func adjust(_ gains: [Double]) { control.withLock { engine.adjust(gains.map { NSNumber(value: $0) }) } }
    public func silence() { control.withLock { engine.silence() } }
}
#endif
