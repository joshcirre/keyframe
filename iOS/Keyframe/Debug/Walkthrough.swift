#if KEYFRAME_TESTS || (DEBUG && targetEnvironment(simulator))
import AVFoundation

enum GuitarTestSignal {
    // One second of a sustained G triad with four harmonics. No recorded audio.
    static let chord: [Float] = (0..<48_000).map { frame -> Float in
        let t = 2 * Double.pi * Double(frame) / 48000
        var v = 0.0
        for frequency in [196, 247, 294] {
            for h in 1...4 { v += 0.038 / Double(h) * sin(t * Double(frequency * h)) }
        }
        return Float(v)
    }

    // Bloom intentionally lets the pulse stop if the player stops strumming.
    // Give the interactive rig a fresh attack every two beats. Keep the
    // sustained chord above for the jack isolation and long render tests.
    static let rehearsalBPM = 86
    static let strums: [Float] = {
        let frames = Int((48_000.0 * 120 / Double(rehearsalBPM)).rounded())
        return (0..<frames).map { frame in
            let attack = min(1, Float(frame) / 144)
            let release = min(1, Float(frames - 1 - frame) / 960)
            let decay = exp(-Float(frame) / 24_000)
            return chord[frame % chord.count] * attack * decay * release
        }
    }()
}

/// An effect with no state to save.
final class StatelessUnit: AUAudioUnit {
    private var inputs: AUAudioUnitBusArray!
    private var outputs: AUAudioUnitBusArray!

    override init(componentDescription: AudioComponentDescription, options: AudioComponentInstantiationOptions = []) throws {
        try super.init(componentDescription: componentDescription, options: options)
        let format = AVAudioFormat(standardFormatWithSampleRate: 48000, channels: 2)!
        inputs = AUAudioUnitBusArray(audioUnit: self, busType: .input, busses: [try AUAudioUnitBus(format: format)])
        outputs = AUAudioUnitBusArray(audioUnit: self, busType: .output, busses: [try AUAudioUnitBus(format: format)])
    }

    override var inputBusses: AUAudioUnitBusArray { inputs }
    override var outputBusses: AUAudioUnitBusArray { outputs }
    override var internalRenderBlock: AUInternalRenderBlock { { _, _, _, _, _, _, _ in noErr } }
    override var fullState: [String: Any]? { get { nil } set {} }
}
#endif

#if DEBUG && targetEnvironment(simulator)
import KeyframeKit
import Network
import notify
import UIKit
import SwiftUI

/// The walkthrough tests and Rehearse.command use the real coordinator and
/// a manually rendered graph. They leave the player's audio devices and library alone.
@MainActor
enum Walkthrough {
    // Reopening the rehearsal app from its Home Screen icon must still start
    // in an isolated session, even after the launch environment has gone away.
    nonisolated static let scenario: String? = {
        if let requested = ProcessInfo.processInfo.environment["KEYFRAME_UI_SCENARIO"] { return requested }
        switch Bundle.main.bundleIdentifier {
        case "com.keyframe.qa.rehearsal": return "stage"
        case "com.keyframe.qa.rehearsal.guitar": return "duo-guitar"
        default: return nil
        }
    }()
    nonisolated static var enabled: Bool { scenario != nil }

    static let keyboardProbe = scenario == "keys" || scenario == "mac-show" ||
        (enabled && ProcessInfo.processInfo.environment["KEYFRAME_UI_PROBE"] == "keyboard")

    static let clipboard = UIPasteboard.withUniqueName()
    // A single test can reuse its own directory for a cold relaunch. Only
    // accept UUIDs so a launch argument can never address a real library.
    static let directory: URL = {
        let id = ProcessInfo.processInfo.environment["KEYFRAME_UI_LIBRARY"].flatMap(UUID.init(uuidString:)) ?? UUID()
        return URL.temporaryDirectory.appending(path: id.uuidString, directoryHint: .isDirectory)
    }()
    /// A disposable substitute for the iCloud container. The app still uses
    /// its normal package reader, inventory scanner, importer and receipts.
    static let exchange = directory.appending(path: "Exchange", directoryHint: .isDirectory)

    /// Some makers publish an Audio Effect and Music Effect with identical
    /// names and subtype codes. Both registrations live only in this process.
    static func registerEffectVariants() {
        for type in [kAudioUnitType_Effect, kAudioUnitType_MusicEffect] {
            let component = AudioComponentDescription(
                componentType: type, componentSubType: 0x5761_7665, componentManufacturer: 0x4B46_5473,
                componentFlags: 0, componentFlagsMask: 0
            )
            AUAudioUnit.registerSubclass(StatelessUnit.self, as: component, name: "Keyframe Test: Twin delays", version: 1)
        }
    }

    static func stageMacPackage() throws {
        guard let package = ProcessInfo.processInfo.environment["KEYFRAME_UI_PACKAGE"] else { return }
        let macs = exchange.appending(path: "Macs", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: macs, withIntermediateDirectories: true)
        try Data(package.utf8).write(to: macs.appending(path: "Show.json"), options: .atomic)
    }

    nonisolated static let preferencesDomain = "Keyframe.Walkthrough"
    static let preferences: UserDefaults = {
        let suite = preferencesDomain
        let defaults = UserDefaults(suiteName: suite)!
        if scenario != "restore" {
            defaults.removePersistentDomain(forName: suite)
            let environment = ProcessInfo.processInfo.environment
            defaults.set(environment["KEYFRAME_UI_THEME"], forKey: "keyframe.theme")
            defaults.set(environment["KEYFRAME_UI_APPEARANCE"], forKey: "keyframe.displayMode")
        }
        if scenario?.hasPrefix("ai-") == true { defaults.set("offline-fixture-only", forKey: "ai_api_key") }
        if scenario == "offline" { defaults.set("Tour rack", forKey: "midiOutputDestination") }
        if scenario == "locked" {
            defaults.set(true, forKey: "ios.orientationLocked")
            defaults.set("Portrait", forKey: "ios.lockedOrientation")
        }
        return defaults
    }()

    static func receiveSetlist(in receiver: SetlistReceiver) async throws {
        let id = UUID()
        let decoder = JSONDecoder()
        let songData = Data("""
        {"formatVersion":1,"id":"\(id)","title":"River","bpm":68,"modifiedAt":0}
        """.utf8)
        var song = try decoder.decode(LibrarySong.self, from: songData)
        song.key = try MusicalKey("E")
        let name = scenario == "delivery" ? "Christmas Eve · Candlelight service with orchestra · Second performance" : "Friday night"
        let setData = Data("""
        {"formatVersion":1,"id":"\(UUID())","name":"\(name)","items":[{"songID":"\(id)"}],"modifiedAt":0}
        """.utf8)
        let set = try decoder.decode(LibrarySetlist.self, from: setData)
        let package = SetlistPackage(macID: UUID(), macName: "Studio", songs: [song], setlists: [set])
        try await receiver.receive(package, over: .nearby) { [] }
    }

    /// The test runner and the app are separate processes. These per-launch
    /// notifications only fire named fixtures. No app data crosses the boundary.
    static func onSignal(_ event: String, once: Bool = false, action: @escaping @MainActor () -> Void) {
        guard let id = ProcessInfo.processInfo.environment["KEYFRAME_UI_SIGNAL"] else { return }
        var token: Int32 = 0
        let result = notify_register_dispatch("\(id).\(event)", &token, .main) { registration in
            if once { notify_cancel(registration) }
            MainActor.assumeIsolated { action() }
        }
        precondition(result == NOTIFY_STATUS_OK)
    }

    static func useTestControllers(_ midi: MIDIEngine) {
        midi.updateSourceNames([1: "Stage keys", 2: "Foot controller"])
        if scenario == "duo-guitar" {
            func footswitch(_ event: String, cc: Int) {
                onSignal(event) {
                    midi.receive([.init(status: 0xB2, data1: UInt8(cc), data2: 127),
                                  .init(status: 0xB2, data1: UInt8(cc), data2: 0)], from: 2)
                }
            }
            for (index, action) in MIDIEngine.GuitarAction.allCases.enumerated() {
                let number = 80 + index
                let input = ControlMIDIInput(messageType: .controlChange, number: number, channel: 3, sourceName: "Foot controller")
                precondition(midi.mapGuitarAction(action, input: input) == nil)
                footswitch(action.rawValue, cc: number)
            }
            midi.panicCC = 83
            midi.panicCCChannel = 3
            midi.panicCCSourceName = "Foot controller"
            footswitch("panic", cc: 83)
            onSignal("bloom-disconnected") {
                let engine = AudioEngine.shared
                guard let scene = engine.bloom.scene,
                      let guitar = engine.channel(id: scene.inputID),
                      let unit = guitar.effectSlots.first(where: { $0.id == scene.effectID })?.audioUnit
                else { return }
                NotificationCenter.default.post(
                    name: Notification.Name(kAudioComponentInstanceInvalidationNotification as String),
                    object: unit.auAudioUnit
                )
            }
            return
        }
        if keyboardProbe {
            onSignal("keys-on") { midi.receive([.init(status: 0x90, data1: 60, data2: 110)], from: 1) }
            onSignal("keys-up") { midi.receive([.init(status: 0x80, data1: 60, data2: 0)], from: 1) }
            onSignal("pedal-down") { midi.receive([.init(status: 0xB0, data1: 64, data2: 127)], from: 1) }
            return
        }
        onSignal("cc") {
            midi.receive([.init(status: 0xB2, data1: 11, data2: 40)], from: 2)
        }
        for (event, note) in [("note", UInt8(48)), ("preset", 36)] {
            onSignal(event) {
                midi.receive([.init(status: 0x92, data1: note, data2: 75),
                              .init(status: 0x82, data1: note, data2: 0)], from: 2)
            }
        }
    }

    static func pairedComputers(in directory: URL) throws {
        // Disposable display records. The simulator never starts the nearby host.
        let rows = ["Stage Mac", "Studio Mac"].map { name in
            ["deviceID": UUID().uuidString, "name": name, "secret": ""]
        }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try JSONEncoder().encode(rows).write(to: directory.appending(path: "Pairings.json"))
    }

    static var aiResponse: String {
        if scenario == "ai-error" { return "No response" }
        if scenario == "ai-partial" {
            return """
            {"summary":"Two sounds in layers.","channels":[
              {"instrumentName":"AUSampler","suggestedName":"Echo keys","effects":[]},
              {"instrumentName":"Fixture X4","suggestedName":"Air strings","effects":[]}
            ]}
            """
        }
        if scenario == "ai-missing" {
            return """
            {"summary":"An airy layer.","channels":[
              {"instrumentName":"Fixture X4","suggestedName":"Air strings","effects":[]}
            ]}
            """
        }
        return """
        {
          "summary":"A single keyboard with a short delay.",
          "channels":[{
            "instrumentName":"AUSampler", "suggestedName":"Echo keys",
            "effects":[{"effectName":"AUDelay"}],
            "reasoning":"Keep the attack clear and put space between the repeats."
          }]
        }
        """
    }

    static func audioEngine() -> AudioEngine {
        let graph = AVAudioEngine()
        let format = AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 2)!
        try! graph.enableManualRenderingMode(.offline, format: format, maximumFrameCount: 512)
        if keyboardProbe { probeGraph = graph }
        let guitarProbe = ProcessInfo.processInfo.environment["KEYFRAME_UI_PROBE"] == "guitar"
        if scenario == "probe" || scenario == "routes" || scenario == "duo-guitar" || guitarProbe {
            // AVAudioInputNode can request more frames than the 512-frame render block.
            // Supply the same 4k reserve as the offline audio tests. No hardware is opened.
            let separateJacks = ProcessInfo.processInfo.environment["KEYFRAME_UI_PROBE"] == "stereo"
            let input = AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: separateJacks ? 2 : 1)!
            let signal = AVAudioPCMBuffer(pcmFormat: input, frameCapacity: 4_096)!
            let cycle = scenario == "duo-guitar" && !guitarProbe && !separateJacks ? GuitarTestSignal.strums : []
            var cursor = 0
            if cycle.isEmpty {
                for frame in 0..<4_096 {
                    signal.floatChannelData![0][frame] = 0.4 * sin(2 * Float.pi * Float(frame) / 128)
                    if separateJacks { signal.floatChannelData![1][frame] = 0.25 * signal.floatChannelData![0][frame] }
                }
            }
            let installed = graph.inputNode.setManualRenderingInputPCMFormat(input) { frames in
                guard frames <= signal.frameCapacity else { return nil }
                signal.frameLength = frames
                if !cycle.isEmpty {
                    let samples = signal.floatChannelData![0]
                    for frame in 0..<Int(frames) {
                        samples[frame] = cycle[cursor]
                        cursor = cursor + 1 == cycle.count ? 0 : cursor + 1
                    }
                }
                return UnsafePointer(signal.audioBufferList)
            }
            precondition(installed)
            probeGraph = graph
            if !cycle.isEmpty { rehearseGuitar(on: graph) }
            if separateJacks {
                onSignal("fallback-mic") {
                    AudioEngine.shared.updateInputPort(.init(id: "other", name: "Other microphone", channelCount: 2))
                }
            }
            onSignal("speaker") {
                AudioEngine.shared.silenceInputIfNeeded(inputs: [.builtInMic], outputs: [.builtInSpeaker])
            }
            onSignal("headphones") {
                AudioEngine.shared.silenceInputIfNeeded(inputs: [.builtInMic], outputs: [.headphones])
            }
        }
        if scenario == "replace" {
            // Hold the selected synth until the player has chosen a different
            // instrument. The other instruments still use the real AU loader.
            return AudioEngine(engine: graph, usesAudioSession: false, pluginLoadTimeout: 30) { description, complete in
                if description.componentSubType == kAudioUnitSubType_MIDISynth {
                    onSignal("finish-synth") { complete(nil, nil) }
                } else {
                    AVAudioUnit.instantiate(with: description, options: [], completionHandler: complete)
                }
            }
        }
        if scenario == "duo-guitar", ProcessInfo.processInfo.environment["KEYFRAME_UI_RETRY_BLOOM"] == "1" {
            // Fail one load deterministically, then use the actual extension when the player retries.
            var firstInsert = true
            return AudioEngine(engine: graph, usesAudioSession: false, pluginLoadTimeout: 30) { description, complete in
                if description.componentType == kAudioUnitType_Effect && firstInsert {
                    firstInsert = false
                    complete(nil, PluginLoadError.timedOut)
                } else {
                    AVAudioUnit.instantiate(with: description, options: [], completionHandler: complete)
                }
            }
        }
        if scenario == "insert" {
            return AudioEngine(engine: graph, usesAudioSession: false) { description, complete in
                let delay = description.componentType == kAudioUnitType_MusicDevice ? 0.0 : 5.0
                DispatchQueue.main.asyncAfter(deadline: .now() + delay) {
                    AVAudioUnit.instantiate(with: description, options: [], completionHandler: complete)
                }
            }
        }
        if scenario == "slow" || scenario == "missing" {
            let slow = scenario == "slow"
            var firstDelay = true
            return AudioEngine(engine: graph, usesAudioSession: false, pluginLoadTimeout: 30) { description, complete in
                // Only the first Delay load stalls or fails. Retry instantiates the real unit.
                if description.componentSubType == kAudioUnitSubType_Delay && firstDelay {
                    firstDelay = false
                    if slow {
                        DispatchQueue.main.asyncAfter(deadline: .now() + 18) { complete(nil, nil) }
                    } else { complete(nil, nil) }
                } else {
                    AVAudioUnit.instantiate(with: description, options: [], completionHandler: complete)
                }
            }
        }
        // Cold launching a separate AU process can take longer on Simulator
        // when several devices are running. Keep production timeouts intact.
        return AudioEngine(engine: graph, usesAudioSession: false,
                           pluginLoadTimeout: scenario == "duo-guitar" || guitarProbe ? 30 : 10)
    }

    static func library() -> SessionStore {
        if scenario == "recovery" {
            let backup = directory.appending(path: "Backups", directoryHint: .isDirectory)
            var saved = Session.defaultSession()
            saved.name = "Recovered show"
            try! FileManager.default.createDirectory(at: backup, withIntermediateDirectories: true)
            try! JSONEncoder().encode(saved).write(to: backup.appending(path: "CurrentSession.json"))
            try! Data("incomplete".utf8).write(to: directory.appending(path: "CurrentSession.json"))
        }
        let store = SessionStore(directory: directory)
        if scenario == "save-failure" {
            // A file where the directory for named copies should be makes the
            // real file store reject writes while the open session stays usable.
            try! FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let obstruction = directory.appending(path: "Sessions")
            try! Data("blocked".utf8).write(to: obstruction, options: .withoutOverwriting)
            onSignal("storage-ready") { try! FileManager.default.removeItem(at: obstruction) }
        }
        guard !["empty", "restore", "recovery"].contains(scenario) else { return store }
        if scenario == "duo-guitar" {
            do {
                store.currentSession = try SetlistConverter.acousticSession(
                    name: "Acoustic rehearsal", titles: ["Morning Light", "Mountain Road", "The Long Way Home"],
                    key: MusicalKey("G"), tempo: GuitarTestSignal.rehearsalBPM, master: 1,
                    plugins: DeviceInventory.Plugin.guitarPlugins()
                )
            } catch {
                store.recoveryMessage = error.localizedDescription
            }
            return store
        }
        if scenario == "probe" {
            let channel = ChannelConfiguration(kind: .audioInput, name: "Line check")
            let songs = ["Full", "Half", "Muted"].enumerated().map { index, title in
                let state = ChannelPresetState(channelId: channel.id, volume: index == 1 ? Float(0.5) : 1,
                                               muted: index == 2)
                return PerformanceSong(name: title, channelStates: [state], order: index)
            }
            store.currentSession = Session(name: "Sound check", channels: [channel], songs: songs,
                                           activeSongId: songs[0].id)
            return store
        }

        let sections = ["Intro", "Verse 1", "Chorus", "Verse 2", "Bridge", "Outro"]
        let songs = ["Open Skies", "All Things New", "The Light on the Other Side of the Valley"]
        let stress = scenario == "stress"
        let count = ["one": 1, "large": 72, "band": 72, "remote-six": 24, "thousand": 1_000][scenario ?? ""] ?? 12
        var presets = (0..<count).map { index -> PerformanceSong in
            let group = (index / sections.count) % songs.count
            return PerformanceSong(
                name: sections[index % sections.count],
                songName: songs[group],
                rootNote: [3, 7, 10][group],
                scaleType: group == 1 ? .minor : .major,
                transposeEnabled: group == 1, transposeBaseNote: 5,
                bpm: [82, 112, 68][group],
                order: index
            )
        }
        if scenario == "thousand" {
            // Exercise offscreen selection by the same controller that recalls
            // songs on stage. Both ends must scroll back into reach.
            for (index, note) in [(0, 36), (count - 1, 48)] {
                presets[index].triggerSourceName = "Foot controller"
                presets[index].triggerChannel = 3
                presets[index].triggerNote = note
            }
        }
        if stress {
            presets[0].name = "A"
            presets[0].songName = nil
            presets[1].name = "夜明けのリフレイン"
            presets[1].songName = "Sábado por la mañana"
            presets[2].name = "Final chorus · repeat after the drum break"
            presets[2].songName = "All the Light We Could Find at the End of the Road"
            presets[2].rootNote = 1
            presets[2].scaleType = .minor
            presets[2].transposeEnabled = true
            presets[2].transposeBaseNote = 3
            presets[2].bpm = 219
            presets[3].songName = "🎹"
            presets[3].name = "HammondSwirl_2025_Alternate02"
            presets[4].songName = nil
            presets[4].bpm = nil
        }
        let delay = PluginConfiguration(name: "Delay", manufacturerName: "Apple", componentType: kAudioUnitType_Effect,
                                        componentSubType: kAudioUnitSubType_Delay, componentManufacturer: kAudioUnitManufacturer_Apple,
                                        presetData: scenario == "unreadable" ? Data([0x00, 0x01, 0x02]) : nil)
        var names = stress ? ["Concert grand with strings and felt damper", "暖かいパッド", "B3", "🎻 Solo strings"] :
            ["Grand piano", "Warm pad", "Hammond", "Strings"]
        if scenario == "remote-six" { names += ["Bass", "Lead"] }
        if scenario == "band" {
            names += ["Bass", "Synth", "Lead", "Choir", "Marimba", "Organ", "Reeds", "Click"]
        }
        var channels = names.prefix(scenario == "one" ? 1 : names.count).enumerated().map { index, name in
            let sampler = PluginConfiguration(name: "Sampler", manufacturerName: "Apple", componentType: kAudioUnitType_MusicDevice,
                                              componentSubType: kAudioUnitSubType_Sampler, componentManufacturer: kAudioUnitManufacturer_Apple)
            return ChannelConfiguration(name: name, instrument: sampler, effects: index == 0 && scenario != "insert" ? [delay] : [],
                                        volume: [0.82, 0.55, 0.36, 0.72][index % 4], isMuted: index == 2, midiSourceName: nil)
        }
        if scenario == "switchboard" {
            // Run the real Mac import with Apple samplers, independent of installed AUv3s.
            var set = StudioDraft(name: "Sunday morning")
            for (index, title) in songs.enumerated() {
                var entry = StudioEntry(title: title)
                entry.song.key = try? MusicalKey(["Eb", "Gm", "Bb"][index])
                entry.song.bpm = [82, 112, 68][index]
                entry.song.timeSignature = "4/4"
                for (offset, part) in ["Intro", "Verse", "Chorus", "Ending"].enumerated() {
                    entry.song.addSection(part)
                    entry.song.sections?[offset].bars = [2, 4, 4, 2][offset]
                    entry.song.sections?[offset].fadeSeconds = [0, 0, 1.5, 3][offset]
                }
                for (number, name) in names.enumerated() {
                    _ = try? entry.song.addLayer(.existingChannel(name), in: 0)
                    for offset in 0..<4 {
                        let level = [0.82, 0.55, 0.36, 0.72][number]
                        entry.song.setLevel(offset == 2 || number <= offset % 3 ? level : nil, for: name, in: offset)
                    }
                }
                set.entries.append(entry)
            }
            var imported = SetlistConverter.convert(set.setlist, songs: set.entries.map(\.song),
                template: Session(channels: channels), plugins: []).session
            imported.activeSongId = imported.songs[2].id
            store.currentSession = imported
            return store
        }
        if scenario == "mac-show" {
            // Two named channels share one instrument. The show can both
            // reuse a named sound and create an independent channel by AU ID.
            channels = channels.prefix(2).map { channel in
                ChannelConfiguration(name: channel.name, instrument: channel.instrument, midiSourceName: "Stage keys")
            }
        }
        if scenario == "keys" {
            channels = [ChannelConfiguration(name: "Piano", instrument: channels[0].instrument, midiSourceName: "Stage keys")]
        }
        if scenario == "routes" {
            channels[1] = ChannelConfiguration(kind: .audioInput, name: "Guitar")
        }
        if scenario == "offline" {
            channels[0].midiSourceName = "Tour keyboard"
            channels[0].controlSourceName = "Stage pedals"
            channels[0].controlCC = 11
            channels[0].controlChannel = 3
            channels[1] = ChannelConfiguration(kind: .audioInput, name: "Guitar",
                audioInputPortUID: "test-interface", audioInputDisplayName: "Studio interface")
            presets[1].triggerSourceName = "Stage pedals"
            presets[1].triggerNote = 36
            presets[1].triggerChannel = 3
        }
        let title = stress ? "Christmas Eve · Candlelight service with orchestra · Second performance" : "Sunday morning"
        let selected = scenario == "thousand" ? count - 1 : min(2, count - 1)
        store.currentSession = Session(name: title, channels: channels, songs: presets, activeSongId: presets[selected].id)
        store.savedSessions = [store.currentSession, Session(name: "Rehearsal", songs: [presets[0]], activeSongId: presets[0].id)]
        return store
    }

    private static weak var probeGraph: AVAudioEngine?

    /// In the interactive simulator demo, keep Bloom and the meters receiving
    /// frames while the player switches displays. Never open an output device.
    /// Automated output probes advance the graph themselves.
    private static func rehearseGuitar(on graph: AVAudioEngine) {
        Task { @MainActor [weak graph] in
            guard let format = graph?.manualRenderingFormat,
                  let block = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 512) else { return }
            let interval = Duration.seconds(2_048 / format.sampleRate)
            while !Task.isCancelled {
                do { try await Task.sleep(for: interval) } catch { return }
                guard let graph else { return }
                guard graph.isRunning, UIApplication.shared.applicationState == .active else { continue }
                for _ in 0..<4 {
                    guard (try? graph.renderOffline(512, to: block)) == .success else { break }
                }
            }
        }
    }

    /// XCUITest asks the same running graph for output after each interaction.
    /// Return the peak from the final block, after the mixer's gain ramp has settled.
    struct OutputProbe: View {
        var stereo = false
        @State private var peak = "Unmeasured"

        var body: some View {
            Button("Measure output") {
                peak = "Render failed"
                guard let graph = probeGraph, graph.isRunning,
                      let block = AVAudioPCMBuffer(pcmFormat: graph.manualRenderingFormat, frameCapacity: 512)
                else { return }
                for _ in 0..<12 {
                    guard (try? graph.renderOffline(512, to: block)) == .success else { return }
                }
                guard let samples = block.floatChannelData, block.frameLength == 512 else { return }
                var levels = [Float](repeating: 0, count: Int(block.format.channelCount))
                for channel in levels.indices {
                    for frame in 0..<Int(block.frameLength) {
                        let value = samples[channel][frame]
                        guard value.isFinite else { return }
                        levels[channel] = max(levels[channel], abs(value))
                    }
                }
                peak = stereo ? levels.map { String($0) }.joined(separator: ",") : String(levels.max() ?? 0)
            }
            .frame(minHeight: 44)
            .accessibilityIdentifier("probe.render")
            .accessibilityValue(peak)
        }
    }

    static func populateRemote(_ remote: KeyframeRemote) {
        switch scenario {
        case "remote-search":
            remote.connectionState = .searching
            return
        case "remote-failed":
            remote.connectionState = .error("Disconnected")
            return
        case "remote-connecting":
            remote.connectionState = .connecting(name: "Studio iPad")
            return
        case "probe":
            remote.connectionState = .searching
            try! KeyframeRemoteHost.shared.startWalkthroughHost { port in
                let host = RemoteHost.fixture(port: port)
                remote.discoveredHosts = [host]
                remote.connectionState = .found(name: host.name)
            }
            return
        case "remote-loopback":
            let port = UInt16(ProcessInfo.processInfo.environment["KEYFRAME_UI_PORT"]!)!
            let host = RemoteHost.fixture(port: port)
            remote.discoveredHosts = [host]
            remote.connectionState = .found(name: host.name)
            return
        default: break
        }
        let session = SessionStore.shared.currentSession
        remote.connectionState = .connected(name: "Studio iPad")
        remote.activePresetIndex = 2
        remote.presets = session.songs.compactMap { song in
            RemotePreset(from: ["id": song.id.uuidString, "name": song.name, "songName": song.songName ?? "",
                                "order": song.order, "rootNote": song.rootNote, "scale": song.scaleType.rawValue, "bpm": song.bpm ?? 120])
        }
        if scenario == "remote-master" {
            remote.connectionState = .connected(name: "MacBook Pro")
            return
        }
        if scenario == "remote-empty" {
            remote.presets = []
            remote.activePresetIndex = nil
            return
        }
        remote.channels = session.channels.enumerated().compactMap { index, channel in
            RemoteChannel(from: ["id": channel.id.uuidString, "name": channel.name, "order": index,
                                 "volume": Double(channel.volume), "isMuted": channel.isMuted])
        }
    }
}
#endif
