import AVFoundation
import KeyframeKit

/// Render the exact portable sampler program with one test note. No access
/// to the Mac mixer or the microphone and no notes sent to external hardware.
enum VoiceAudition {
    static func render(_ patch: SoundPatch) throws -> Data {
        let stem = URL.temporaryDirectory.appending(path: UUID().uuidString)
        let bank = stem.appendingPathExtension("sf2")
        let file = stem.appendingPathExtension("wav")
        defer {
            try? FileManager.default.removeItem(at: bank)
            try? FileManager.default.removeItem(at: file)
        }
        try VoiceBank.make(patch).write(to: bank, options: .atomic)
        try Task.checkCancellation()
        let sampler = AVAudioUnitSampler()
        try sampler.loadSoundBankInstrument(at: bank, program: 0, bankMSB: UInt8(kAUSampler_DefaultMelodicBankMSB),
                                            bankLSB: UInt8(kAUSampler_DefaultBankLSB))
        let format = AVAudioFormat(standardFormatWithSampleRate: 44_100, channels: 2)!
        let graph = AVAudioEngine()
        try graph.enableManualRenderingMode(.offline, format: format, maximumFrameCount: 512)
        graph.attach(sampler)
        graph.connect(sampler, to: graph.mainMixerNode, format: format)
        defer { graph.stop(); graph.detach(sampler) }
        graph.prepare()
        try graph.start()
        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 512)!
        let length = 512 * 224
        let mono = AVAudioFormat(standardFormatWithSampleRate: 44_100, channels: 1)!
        let clip = AVAudioPCMBuffer(pcmFormat: mono, frameCapacity: AVAudioFrameCount(length))!
        clip.frameLength = clip.frameCapacity
        let samples = clip.floatChannelData![0]
        let key: UInt8 = patch.voice == .bass ? 43 : 60
        var peak: Float = 0
        for block in 0..<224 {
            try Task.checkCancellation()
            if block == 0 { sampler.startNote(key, withVelocity: 83, onChannel: 0) }
            if block == 124 { sampler.stopNote(key, onChannel: 0) }
            guard try graph.renderOffline(512, to: buffer) == .success, buffer.frameLength == 512 else {
                throw LibraryError("The sampler couldn’t render this sound.")
            }
            for frame in 0..<512 {
                let value = (buffer.floatChannelData![0][frame] + buffer.floatChannelData![1][frame]) / 2
                guard value.isFinite else { throw LibraryError("The sampler returned invalid audio.") }
                samples[512 * block + frame] = value
                peak = max(peak, abs(value))
            }
        }
        guard peak > 0.00001 else { throw LibraryError("This preview was silent.") }
        let gain = min(1, 0.5 / peak)
        for frame in 0..<length {
            samples[frame] *= gain * min(1, Float(frame) / 64, Float(length - frame - 1) / 2048)
        }
        let settings = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 44_100, channels: 1, interleaved: true)!.settings
        // Releasing the file finalizes the WAV header on macOS 14 too.
        try autoreleasepool {
            let output = try AVAudioFile(forWriting: file, settings: settings)
            try output.write(from: clip)
        }
        return try Data(contentsOf: file)
    }
}
