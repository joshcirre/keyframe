import SwiftUI
import UniformTypeIdentifiers
import AppKit

@main
struct KeyframeMacApp: App {

    // Engine singletons
    @StateObject private var audioEngine = MacAudioEngine.shared
    @StateObject private var midiEngine = MacMIDIEngine.shared
    @StateObject private var sessionStore = MacSessionStore.shared
    @StateObject private var pluginManager = MacPluginManager.shared
    @StateObject private var themeProvider = ThemeProvider.shared
    @StateObject private var discovery = KeyframeDiscovery.shared
    @StateObject private var pluginWindows = PluginWindowManager.shared

    // App delegate for handling app termination
    @NSApplicationDelegateAdaptor(AppDelegate.self) var appDelegate

    @Environment(\.openWindow) private var openWindow

    init() {
        // Creating the show controller connects the session, audio and MIDI engines
        MacShowController.shared.onShowRestored = {
            KeyframeDiscovery.shared.broadcastState()
        }
        MacShowController.shared.onMixerChanged = {
            KeyframeDiscovery.shared.broadcastChannelState()
        }

        MacSessionStore.shared.onSectionListChanged = {
            KeyframeDiscovery.shared.broadcastState()
        }

        // Set up section change broadcast to iOS (new song→section model)
        MacSessionStore.shared.onSectionChanged = { globalIndex in
            // Broadcast via TCP to connected iOS devices
            KeyframeDiscovery.shared.broadcastActivePreset(globalIndex)
        }

        // Set up master volume broadcast to iOS (when Mac user changes volume)
        MacAudioEngine.shared.onMasterVolumeChanged = { volume in
            // Only broadcast if not suppressed (to prevent infinite loops)
            if !MacSessionStore.shared.suppressBroadcast {
                KeyframeDiscovery.shared.broadcastMasterVolume(volume)
                // Also save to session
                MacSessionStore.shared.currentSession.masterVolume = volume
                MacSessionStore.shared.markDirty()
            }
        }

        // Set up external MIDI controller preset trigger handler
        MacMIDIEngine.shared.onExternalPresetTrigger = { presetIndex in
            DispatchQueue.main.async {
                let sessionStore = MacSessionStore.shared
                let audioEngine = MacAudioEngine.shared
                let midiEngine = MacMIDIEngine.shared

                if sessionStore.currentSession.presets.indices.contains(presetIndex) {
                    // Smooth note-off: release all active notes before switching
                    midiEngine.releaseAllActiveNotes()

                    sessionStore.currentPresetIndex = presetIndex
                    let preset = sessionStore.currentSession.presets[presetIndex]

                    // Apply preset settings
                    if let bpm = preset.bpm {
                        audioEngine.setTempo(bpm)
                        midiEngine.currentBPM = Int(bpm)
                        midiEngine.sendTapTempo(bpm: Int(bpm))
                    }

                    if let scale = preset.scale, let rootNote = preset.rootNote {
                        midiEngine.currentRootNote = rootNote.midiValue
                        midiEngine.currentScaleType = scale
                    }

                    // Apply channel states
                    audioEngine.applyChannelStates(preset.channelStates)

                    // Send external MIDI messages (to Helix, etc.)
                    midiEngine.sendExternalMIDIMessages(preset.externalMIDIMessages)

                    print("KeyframeMacApp: External MIDI controller selected preset '\(preset.name)' (index \(presetIndex))")
                }
            }
        }

        // Set up remote preset change handler (iOS remote control)
        MacMIDIEngine.shared.onRemotePresetChange = { presetIndex in
            DispatchQueue.main.async {
                let sessionStore = MacSessionStore.shared
                let audioEngine = MacAudioEngine.shared
                let midiEngine = MacMIDIEngine.shared

                if sessionStore.currentSession.presets.indices.contains(presetIndex) {
                    // Smooth note-off: release all active notes before switching
                    midiEngine.releaseAllActiveNotes()

                    // Suppress broadcast since this change came from iOS
                    sessionStore.suppressBroadcast = true
                    sessionStore.currentPresetIndex = presetIndex
                    sessionStore.suppressBroadcast = false

                    let preset = sessionStore.currentSession.presets[presetIndex]

                    // Apply preset settings
                    if let bpm = preset.bpm {
                        audioEngine.setTempo(bpm)
                        midiEngine.currentBPM = Int(bpm)
                        // Send tap tempo to external devices (Helix, etc.)
                        midiEngine.sendTapTempo(bpm: Int(bpm))
                    }

                    if let scale = preset.scale, let rootNote = preset.rootNote {
                        midiEngine.currentRootNote = rootNote.midiValue
                        midiEngine.currentScaleType = scale
                    }

                    // Apply channel states
                    audioEngine.applyChannelStates(preset.channelStates)

                    // Send external MIDI messages
                    midiEngine.sendExternalMIDIMessages(preset.externalMIDIMessages)

                    print("KeyframeMacApp: iOS remote selected preset '\(preset.name)' (index \(presetIndex))")
                }
            }
        }

        // Set up KeyframeDiscovery callbacks for iOS remote control
        // iOS sends a global section index - convert to song/section
        KeyframeDiscovery.shared.onPresetSelected = { globalIndex in
            DispatchQueue.main.async {
                let sessionStore = MacSessionStore.shared
                let audioEngine = MacAudioEngine.shared
                let midiEngine = MacMIDIEngine.shared

                // Convert global index to song/section indices
                guard let (songIndex, sectionIndex) = KeyframeDiscovery.shared.findSongAndSection(at: globalIndex) else {
                    print("KeyframeMacApp: Invalid section index \(globalIndex)")
                    return
                }

                let songs = sessionStore.currentSession.songs
                guard songIndex < songs.count else { return }
                let song = songs[songIndex]
                guard sectionIndex < song.sections.count else { return }
                let section = song.sections[sectionIndex]

                // Smooth note-off: release all active notes before switching
                midiEngine.releaseAllActiveNotes()

                // Suppress broadcast since this change came from iOS
                sessionStore.suppressBroadcast = true
                sessionStore.currentSongId = song.id
                sessionStore.currentSectionIndex = sectionIndex
                sessionStore.suppressBroadcast = false

                // Apply song-level settings (BPM, key)
                if let bpm = song.bpm {
                    audioEngine.setTempo(bpm)
                    midiEngine.currentBPM = Int(bpm)
                    midiEngine.sendTapTempo(bpm: Int(bpm))
                }

                if let scale = song.scale, let rootNote = song.rootNote {
                    midiEngine.currentRootNote = rootNote.midiValue
                    midiEngine.currentScaleType = scale
                }

                // Apply section-level settings (channel states, external MIDI)
                audioEngine.applyChannelStates(
                    section.channelStates,
                    spilloverEnabled: sessionStore.currentSession.spilloverEnabled
                )

                // Send section's external MIDI messages
                midiEngine.sendExternalMIDIMessages(section.externalMIDIMessages)
                // Also send song-level external MIDI messages
                midiEngine.sendExternalMIDIMessages(song.externalMIDIMessages)

                print("KeyframeMacApp: iOS remote selected '\(song.name) > \(section.name)' (global index \(globalIndex))")
            }
        }

        KeyframeDiscovery.shared.onMasterVolumeChanged = { volume in
            DispatchQueue.main.async {
                // Suppress broadcast to prevent loops (iOS sent this, don't broadcast back)
                MacSessionStore.shared.suppressBroadcast = true
                MacAudioEngine.shared.masterVolume = volume
                MacSessionStore.shared.currentSession.masterVolume = volume
                MacSessionStore.shared.suppressBroadcast = false
            }
        }


        KeyframeDiscovery.shared.onChannelVolumeChanged = { channelID, volume in
            DispatchQueue.main.async {
                let store = MacSessionStore.shared
                guard let index = store.currentSession.channels.firstIndex(where: { $0.id == channelID }),
                      MacAudioEngine.shared.channelStrips.indices.contains(index) else { return }
                MacAudioEngine.shared.channelStrips[index].volume = min(max(volume, 0), 1)
            }
        }

        KeyframeDiscovery.shared.onChannelPanChanged = { channelID, pan in
            DispatchQueue.main.async {
                let store = MacSessionStore.shared
                guard let index = store.currentSession.channels.firstIndex(where: { $0.id == channelID }),
                      MacAudioEngine.shared.channelStrips.indices.contains(index) else { return }
                MacAudioEngine.shared.channelStrips[index].pan = min(max(pan, -1), 1)
            }
        }

        KeyframeDiscovery.shared.onChannelMuteChanged = { channelID, isMuted in
            DispatchQueue.main.async {
                let store = MacSessionStore.shared
                guard let index = store.currentSession.channels.firstIndex(where: { $0.id == channelID }),
                      MacAudioEngine.shared.channelStrips.indices.contains(index) else { return }
                MacAudioEngine.shared.channelStrips[index].isMuted = isMuted
            }
        }

        #if DEBUG && KEYFRAME_REHEARSAL
        if CommandLine.arguments.contains("--check") { MacRehearsal.check() }
        #endif
        // Plugin scan happens automatically in MacPluginManager.init()
    }

    var body: some Scene {
        WindowGroup {
            MixerView()
                #if DEBUG && KEYFRAME_REHEARSAL
                .safeAreaInset(edge: .bottom, spacing: 0) {
                    Text("Offline rehearsal · No speakers, hardware MIDI or network · Use copies for file edits")
                        .font(.callout.weight(.medium))
                        .padding(6)
                        .frame(maxWidth: .infinity)
                        .background(.bar)
                }
                #endif
                .environmentObject(discovery)
                .environmentObject(audioEngine)
                .environmentObject(midiEngine)
                .environmentObject(sessionStore)
                .environmentObject(pluginManager)
                .frame(minWidth: 800, minHeight: 500)
                .onAppear {
                    // After the window is up, in case there is something to report
                    DispatchQueue.main.async {
                        MacShowController.shared.restoreAtLaunch()
                    }
                }
        }
        .windowStyle(.automatic)
        .defaultSize(width: 1200, height: 700)
        .commands {
            // File menu - replace default new item
            CommandGroup(replacing: .newItem) {
                Button("New Session") {
                    MacShowController.shared.newShow()
                }
                .keyboardShortcut("n", modifiers: .command)

                Divider()

                Button("Open…") {
                    MacShowController.shared.openShow()
                }
                .keyboardShortcut("o", modifiers: .command)

                // Recent documents submenu
                Menu("Open Recent") {
                    ForEach(sessionStore.recentDocuments, id: \.path) { url in
                        Button(url.lastPathComponent) {
                            MacShowController.shared.openRecentShow(url)
                        }
                    }

                    if !sessionStore.recentDocuments.isEmpty {
                        Divider()
                        Button("Clear Menu") {
                            sessionStore.clearRecentDocuments()
                        }
                    }
                }
                .disabled(sessionStore.recentDocuments.isEmpty)
            }

            CommandGroup(replacing: .saveItem) {
                Button("Save") {
                    MacShowController.shared.save()
                }
                .keyboardShortcut("s", modifiers: .command)
                .disabled(!sessionStore.isDocumentDirty && !pluginWindows.mayHaveUnsavedEdits && sessionStore.currentFileURL != nil)

                Button("Save As…") {
                    MacShowController.shared.saveAs()
                }
                .keyboardShortcut("s", modifiers: [.command, .shift])
            }

            // Playback menu
            CommandMenu("Playback") {
                Button(audioEngine.isRunning ? "Stop Engine" : "Start Engine") {
                    if audioEngine.isRunning {
                        audioEngine.stop()
                    } else {
                        audioEngine.start()
                    }
                }
                .keyboardShortcut(" ", modifiers: [])

                Divider()

                Button("Panic (All Notes Off)") {
                    audioEngine.panicAllNotesOff()
                }
                .keyboardShortcut(".", modifiers: .command)
            }

            // MIDI menu
            CommandMenu("MIDI") {
                Button("Panic (All Notes Off)") {
                    audioEngine.panicAllNotesOff()
                }
                .keyboardShortcut(".", modifiers: [.command, .shift])

                Divider()

                Toggle("Scale Filter", isOn: Binding(
                    get: { midiEngine.isScaleFilterEnabled },
                    set: { midiEngine.isScaleFilterEnabled = $0 }
                ))
                .keyboardShortcut("f", modifiers: .command)
            }

            // Setlist menu
            CommandMenu("Setlist") {
                Button("iPad Sounds…") { openWindow(id: "ipad-sounds") }
                    .keyboardShortcut("i", modifiers: [.command, .shift])
                Button("Show Setlist") {
                    openWindow(id: "setlist")
                }

                Divider()

                Button("Next Preset") {
                    nextSetlistSong()
                }
                .keyboardShortcut(.rightArrow, modifiers: .command)
                .disabled(sessionStore.currentSession.activeSetlist?.hasNext != true)

                Button("Previous Preset") {
                    previousSetlistSong()
                }
                .keyboardShortcut(.leftArrow, modifiers: .command)
                .disabled(sessionStore.currentSession.activeSetlist?.hasPrevious != true)

                Divider()

                // Active setlist picker
                if sessionStore.currentSession.setlists.isEmpty {
                    Text("No Setlists")
                        .foregroundColor(.secondary)
                } else {
                    Picker("Select Setlist", selection: Binding(
                        get: { sessionStore.currentSession.activeSetlist?.id },
                        set: { id in
                            let next = sessionStore.currentSession.setlists.first { $0.id == id }
                            sessionStore.setActiveSetlist(next)
                        }
                    )) {
                        Text("None").tag(UUID?.none)
                        Divider()
                        ForEach(sessionStore.currentSession.setlists) { setlist in
                            Text(setlist.name).tag(Optional(setlist.id))
                        }
                    }
                    .pickerStyle(.menu)
                }
            }

            // Keep the standard View menu and its native window commands.
            CommandGroup(after: .toolbar) {
                Button("Show Setlist") {
                    openWindow(id: "setlist")
                }
            }
        }

        // Setlist performance window
        Window("Setlist", id: "setlist") {
            SetlistView()
                .environmentObject(sessionStore)
                .environmentObject(audioEngine)
                .environmentObject(midiEngine)
                .frame(minWidth: 600, minHeight: 500)
        }
        .defaultSize(width: 800, height: 600)
        .keyboardShortcut("l", modifiers: .command)

        Window("iPad Sounds", id: "ipad-sounds") {
            IPadSoundsView()
                .frame(minWidth: 780, minHeight: 510)
        }
        .defaultSize(width: 1000, height: 690)

        // Settings window
        Settings {
            SettingsView()
                .environmentObject(sessionStore)
                .environmentObject(discovery)
                .environmentObject(midiEngine)
                .environmentObject(audioEngine)
        }
    }

    // MARK: - Setlist Navigation

    private func nextSetlistSong() {
        if let preset = sessionStore.nextSetlistEntry() {
            activatePreset(preset)
        }
    }

    private func previousSetlistSong() {
        if let preset = sessionStore.previousSetlistEntry() {
            activatePreset(preset)
        }
    }

    private func activatePreset(_ preset: MacPreset) {
        // Apply scale settings
        if let scale = preset.scale, let rootNote = preset.rootNote {
            midiEngine.currentRootNote = rootNote.midiValue
            midiEngine.currentScaleType = scale
        }

        // Apply BPM
        if let bpm = preset.bpm {
            audioEngine.setTempo(bpm)
            midiEngine.currentBPM = Int(bpm)
            midiEngine.sendTapTempo(bpm: Int(bpm))
        }

        // Apply channel states with spillover support
        audioEngine.applyChannelStates(
            preset.channelStates,
            spilloverEnabled: sessionStore.currentSession.spilloverEnabled
        )

        // Send external MIDI messages
        midiEngine.sendExternalMIDIMessages(preset.externalMIDIMessages)

        // Handle backing track
        if let backingTrack = preset.backingTrack, backingTrack.autoStart {
            audioEngine.loadAndPlayBackingTrack(backingTrack)
        } else {
            audioEngine.unloadBackingTrack()
        }

        print("KeyframeMacApp: Activated preset '\(preset.name)'")
    }
}

// MARK: - App Delegate for Unsaved Changes Prompt

class AppDelegate: NSObject, NSApplicationDelegate {

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        MacShowController.shared.resolveUnsavedChanges(before: "quit") ? .terminateNow : .terminateCancel
    }
}
