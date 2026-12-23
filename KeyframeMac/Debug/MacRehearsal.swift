#if KEYFRAME_REHEARSAL && DEBUG
import AVFoundation
import Foundation

/// Only the separately named rehearsal bundle has an offline Mac show.
/// There is no launch argument or preference that enables it in Keyframe.
enum MacRehearsal {
    private static let bundle = "com.keyframe.qa.mac.rehearsal"

    static let defaults: UserDefaults = {
        precondition(Bundle.main.bundleIdentifier == bundle)
        let name = bundle + ".show"
        let defaults = UserDefaults(suiteName: name)!
        defaults.removePersistentDomain(forName: name)
        return defaults
    }()

    private static func plugin(_ name: String, type: OSType = kAudioUnitType_Effect, id: OSType) -> MacPluginInfo {
        MacPluginInfo(name: name, manufacturerName: "Apple",
                      audioComponentDescription: AudioComponentDescription(
                        componentType: type, componentSubType: id, componentManufacturer: kAudioUnitManufacturer_Apple,
                        componentFlags: 0, componentFlagsMask: 0),
                      hasCustomView: false, isSandboxSafe: true)
    }

    private static let sampler = plugin("AUSampler", type: kAudioUnitType_MusicDevice, id: kAudioUnitSubType_Sampler)
    private static let delay = plugin("AUDelay", id: kAudioUnitSubType_Delay)
    private static let effects = [delay, plugin("AULowpass", id: kAudioUnitSubType_LowPassFilter),
                                  plugin("AUReverb2", id: kAudioUnitSubType_Reverb2)]
    static let catalog = MacPluginManager(instruments: [sampler], effects: effects)

    static func makeEngine() -> MacAudioEngine {
        let engine = AVAudioEngine()
        do {
            try engine.enableManualRenderingMode(.offline,
                format: AVAudioFormat(standardFormatWithSampleRate: 44_100, channels: 2)!, maximumFrameCount: 1024)
        } catch {
            fatalError("Couldn’t start the offline rehearsal. \(error)")
        }
        return MacAudioEngine(defaults: defaults, engine: engine) { component, finish in
            guard ([sampler] + effects).contains(where: { $0.audioComponentDescription == component }) else {
                finish(nil, CocoaError(.featureUnsupported))
                return
            }
            MacChannelStrip.systemLoader(component, finish)
        }
    }

    static func makeStore() -> MacSessionStore {
        let store = MacSessionStore(defaults: defaults)
        let levels: [Float] = [0.82, 0.55, 0.36, 0.72]
        let channels = ["Grand piano", "Warm pad", "Hammond", "Strings"].enumerated().map { index, name in
            MacChannelConfiguration(name: name, instrument: MacPluginConfiguration(sampler),
                effects: index == 0 ? [MacPluginConfiguration(delay)] : [],
                volume: levels[index], isMuted: index == 2, midiChannel: index + 1)
        }
        let titles = ["Open Skies", "All Things New", "River", "Skylark"]
        let roots: [NoteName] = [.eb, .g, .c, .db]
        let tempos: [Double] = [82, 112, 68, 112]
        let songs = titles.enumerated().map { index, title in
            let sections = ["Intro", "Verse 1", "Chorus", "Bridge"].enumerated().map { part, name in
                let states = channels.enumerated().map { position, channel in
                    MacChannelState(channelId: channel.id, volume: part == 0 ? channel.volume * 0.75 : channel.volume,
                                    pan: channel.pan, isMuted: position > (part + index) % channels.count)
                }
                return SongSection(name: name, channelStates: states, order: part)
            }
            return MacSong(name: title, bpm: tempos[index], rootNote: roots[index],
                           scale: index == 1 ? .minor : .major, sections: sections, order: index)
        }
        // Mac setlists reference presets, independently of song sections.
        let presets = songs.map { song in
            MacPreset(name: song.name, rootNote: song.rootNote, scale: song.scale,
                      bpm: song.bpm, channelStates: song.sections[0].channelStates, order: song.order)
        }
        var set = Setlist(name: "Sunday morning")
        set.entries = presets.map { SetlistEntry(presetId: $0.id) }
        set.entries[0].notes = "Four bars of piano, then bring in the pad."
        set.entries[2].pauseAfter = true
        store.currentSession = MacSession(name: "Offline rehearsal", channels: channels, presets: presets,
            songs: songs, setlists: [set, Setlist(name: "Soundcheck")], activeSetlistId: set.id)
        return store
    }

    /// Launch the actual app services without bringing up a window.
    static func check() -> Never {
        let audio = MacAudioEngine.shared
        let midi = MacMIDIEngine.shared
        let store = MacSessionStore.shared
        let show = MacShowController.shared
        show.restoreAtLaunch()
        let deadline = Date().addingTimeInterval(20)
        while !audio.isRunning && Date() < deadline {
            RunLoop.main.run(until: Date().addingTimeInterval(0.03))
        }
        guard audio.isRunning, audio.channelStrips.count == 4,
              audio.channelStrips.allSatisfy(\.isInstrumentLoaded),
              audio.channelStrips[0].effectSlots.first?.unit != nil,
              !midi.isInitialized, KeyframeDiscovery.shared.availability == .off,
              store.currentFileURL == nil, store.currentSession.songs.count == 4,
              store.currentSession.activeSetlist?.entries.count == 4,
              let first = store.currentSession.songs.first else {
            print("Rehearsal failed to load the offline session.")
            exit(1)
        }
        show.activateSection(songId: first.id, sectionIndex: 0)
        let intro = audio.channelStrips[0].volume
        show.activateSection(songId: first.id, sectionIndex: 2)
        let chorus = audio.channelStrips[0].volume
        guard chorus > intro, audio.channelStrips[3].isMuted,
              midi.currentBPM == 82, store.currentSectionIndex == 2,
              store.nextSetlistEntry()?.name == "All Things New", store.currentSongId == nil else {
            print("Rehearsal failed to recall the sample mix.")
            exit(1)
        }
        audio.stop()
        print("Rehearsal passed. Four samplers, one delay, first fader \(intro) to \(chorus). Offline MIDI and network.")
        exit(0)
    }
}
#endif
