import AVFoundation
import KeyframeKit

/// Used at session load and by the isolated sound browser. No device input is
/// opened and no changes are made to the currently playing instrument.
enum PatchLoader {
    /// The path is derived from validated numbers and a fixed enum. A session
    /// stores the portable recipe, never this installation's sandbox path.
    static func sampler(_ patch: SoundPatch) async throws -> AVAudioUnitSampler {
        let file = try await Task.detached(priority: .userInitiated) {
            try patch.validate(plugin: SoundPatch.samplerID)
            guard let voice = patch.voice else { throw LibraryError("Choose a sampler voice.") }
            let id = [patch.attack, patch.release, patch.tone].map {
                $0.map { String($0.bitPattern, radix: 16) } ?? "default"
            }.joined(separator: "-")
            let folder = URL.cachesDirectory.appending(path: "Keyframe-Voices-v1", directoryHint: .isDirectory)
            let file = folder.appending(path: "\(voice.rawValue)-\(id).sf2")
            if !FileManager.default.fileExists(atPath: file.path) {
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                try VoiceBank.make(patch).write(to: file, options: .atomic)
            }
            return file
        }.value
        let sampler = AVAudioUnitSampler()
        try sampler.loadSoundBankInstrument(at: file, program: 0, bankMSB: UInt8(kAUSampler_DefaultMelodicBankMSB),
                                           bankLSB: UInt8(kAUSampler_DefaultBankLSB))
        return sampler
    }

    static func presets(_ au: AUAudioUnit) -> [AUAudioUnitPreset] {
        (au.factoryPresets ?? []) + (au.supportsUserPresets ? au.userPresets : [])
    }

    /// Work on a fresh, unattached instance. A bad preset or path must never
    /// cause a different (possibly very loud) default sound to be substituted.
    static func apply(_ patch: SoundPatch, to au: AUAudioUnit) throws {
        let desc = au.componentDescription
        let id = DeviceInventory.Plugin.Codes(type: desc.componentType, subtype: desc.componentSubType,
                                                manufacturer: desc.componentManufacturer).id
        try patch.validate(plugin: id)
        if let name = patch.preset {
            let matching = presets(au).filter { $0.name == name && (patch.number == nil || $0.number == patch.number) }
            guard matching.count == 1, let preset = matching.first else {
                throw LibraryError("Could not identify the preset “\(name)”. Scan this instrument again.")
            }
            au.currentPreset = preset
            guard let actual = au.currentPreset, actual.number == preset.number, actual.name == preset.name else {
                throw LibraryError("The instrument did not select “\(name)”.")
            }
        }
        // A preset can change the tree. Look up controls after selecting it.
        let controls = au.parameterTree?.allParameters ?? []
        for assignment in patch.parameters ?? [] {
            let matches = controls.filter { $0.keyPath == assignment.path }
            guard matches.count == 1, let parameter = matches.first, parameter.flags.contains(.flag_IsWritable),
                  assignment.value >= Double(parameter.minValue), assignment.value <= Double(parameter.maxValue) else {
                throw LibraryError("Cannot set “\(assignment.path)” to \(assignment.value). Check the instrument controls.")
            }
            parameter.setValue(Float(assignment.value), originator: nil)
        }
    }
}
