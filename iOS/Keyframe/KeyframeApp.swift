import SwiftUI

class AppDelegate: NSObject, UIApplicationDelegate {
    static var orientationLock: UIInterfaceOrientationMask = .all

    func application(_ application: UIApplication, supportedInterfaceOrientationsFor window: UIWindow?) -> UIInterfaceOrientationMask {
        return AppDelegate.orientationLock
    }
}

#if !KEYFRAME_TESTS
@main
#endif
struct KeyframeApp: App {
    @UIApplicationDelegateAdaptor(AppDelegate.self) var appDelegate
    @Environment(\.scenePhase) private var scenePhase

    init() {
        #if DEBUG && targetEnvironment(simulator)
        if Walkthrough.enabled { _ = Walkthrough.preferences }
        if Walkthrough.scenario == "variants" { Walkthrough.registerEffectVariants() }
        #endif
        // The saved stage orientation applies before the first window is shown.
        _ = OrientationManager.shared
    }

    static var preferences: UserDefaults {
        #if DEBUG && targetEnvironment(simulator)
        if Walkthrough.enabled { return Walkthrough.preferences }
        #endif
        return .standard
    }

    var body: some Scene {
        WindowGroup {
            ModeSelectionView()
                .panelFont(.body)
                .tint(ThemeColors.editor.accent)
                .defaultAppStorage(KeyframeApp.preferences)
        }
        // On every screen, so a setlist also arrives before anyone taps Play
        .onChange(of: scenePhase, initial: true) { _, phase in
            if phase == .active { OrientationManager.shared.restoreLock() }
            #if DEBUG && targetEnvironment(simulator)
            if Walkthrough.enabled { return }
            #endif
            switch phase {
            case .active: MacSync.shared.start()
            case .background: MacSync.shared.stop()
            default: break
            }
        }
    }
}

// MARK: - Performance Coordinator

/// The one place that activates sessions and songs.
///
/// Startup, Settings, touch, MIDI triggers and the remote all come through here, so each
/// of them restores the same things.
@Observable
@MainActor
final class PerformanceCoordinator {

    static let shared = PerformanceCoordinator(audioEngine: .shared)

    enum SessionActivation {
        case launch
        case load
        /// The system reset audio in the middle of a show. Live mixer moves win over the song's.
        case recovery
    }

    enum Broadcast {
        case state
        case channels
        case masterVolume(Float)
    }

    /// False until the first session has been restored.
    private(set) var isReady = false

    /// Saving edits, removing a preset or resetting the list does not switch audio.
    /// Keep the last recall for the stage readout until a pad, MIDI or a remote recalls another.
    private(set) var lastRecalledSong: PerformanceSong?

    private(set) var isFreeModeEnabled: Bool {
        didSet { defaults.set(isFreeModeEnabled, forKey: "performFreeModeEnabled") }
    }
    private(set) var freeModeRootNote: Int {
        didSet { defaults.set(freeModeRootNote, forKey: "performFreeModeRootNote") }
    }

    @ObservationIgnored private let audioEngine: AudioEngine
    @ObservationIgnored private let midiEngine = MIDIEngine.shared
    @ObservationIgnored private let sessionStore: SessionStore
    @ObservationIgnored private let remoteHost = KeyframeRemoteHost.shared
    @ObservationIgnored private let defaults = KeyframeApp.preferences
    @ObservationIgnored private var hasLaunched = false
    @ObservationIgnored private var activation = 0
    @ObservationIgnored private var backgroundSave: BackgroundSave?

    // Replaced in tests to count side effects
    @ObservationIgnored var save: () -> Void
    @ObservationIgnored var beginBackgroundTask = UIApplication.beginSaveTask
    @ObservationIgnored var broadcast: (Broadcast) -> Void = { broadcast in
        switch broadcast {
        case .state: KeyframeRemoteHost.shared.broadcastState()
        case .channels: KeyframeRemoteHost.shared.broadcastChannelState()
        case .masterVolume(let volume): KeyframeRemoteHost.shared.broadcastMasterVolume(volume)
        }
    }

    init(audioEngine: AudioEngine, sessionStore: SessionStore? = nil) {
        let sessionStore = sessionStore ?? .shared
        self.audioEngine = audioEngine
        self.sessionStore = sessionStore
        save = { sessionStore.saveCurrentSession() }
        isFreeModeEnabled = defaults.bool(forKey: "performFreeModeEnabled")
        freeModeRootNote = defaults.integer(forKey: "performFreeModeRootNote")
    }

    // MARK: - Setup

    func launchIfNeeded() {
        guard !hasLaunched else { return }
        hasLaunched = true
        connect()
        activateSession(.launch)
    }

    /// Route engine, MIDI and remote events here.
    func connect() {
        midiEngine.setAudioEngine(audioEngine)
        midiEngine.onGuitarAction = { [weak self] action in self?.guitarAction(action) }

        audioEngine.onChannelMixerChanged = { [weak self] strip in
            guard let self else { return }
            self.copyMixerToSession(from: strip)
            self.save()
            self.broadcast(.channels)
        }
        audioEngine.onMasterVolumeChanged = { [weak self] volume in
            guard let self else { return }
            self.sessionStore.currentSession.masterVolume = volume
            self.save()
            self.broadcast(.masterVolume(volume))
        }
        audioEngine.onMediaServicesReset = { [weak self] in
            // The old instruments are gone, so nothing they were holding may reach the new ones
            self?.midiEngine.panicAllNotesOff()
            self?.activateSession(.recovery)
        }

        // The switch is finished when this returns, so a note that follows the trigger
        // already plays in the new song.
        midiEngine.onSongTrigger = { [weak self] note, channel, sourceName in
            guard let self, let song = self.songTriggered(by: note, channel: channel, sourceName: sourceName) else {
                return false
            }
            self.activateSong(song)
            self.playImpact()
            return true
        }
        midiEngine.onVolumeNoteControl = { [weak self] note, velocity, channel, sourceName in
            self?.setVolume(Float(velocity) / 127, channel: channel, sourceName: sourceName) { $0.controlNote == note }
        }
        midiEngine.onFaderControl = { [weak self] cc, value, channel, sourceName in
            self?.setVolume(Float(value) / 127, channel: channel, sourceName: sourceName) { $0.controlCC == cc }
        }

        remoteHost.onPresetSelected = { [weak self] index in
            guard let self, let song = self.sessionStore.currentSession.songs[safe: index] else { return }
            self.activateSong(song)
            self.playImpact()
        }
        remoteHost.onMasterVolumeChanged = { [weak audioEngine] volume in
            audioEngine?.masterVolume = min(max(volume, 0), 1)
        }
        remoteHost.onChannelVolumeChanged = { [weak audioEngine] channelID, volume in
            audioEngine?.channel(id: channelID)?.volume = min(max(volume, 0), 1)
        }
        remoteHost.onChannelPanChanged = { [weak audioEngine] channelID, pan in
            audioEngine?.channel(id: channelID)?.pan = min(max(pan, -1), 1)
        }
        remoteHost.onChannelMuteChanged = { [weak audioEngine] channelID, isMuted in
            audioEngine?.channel(id: channelID)?.isMuted = isMuted
        }
    }

    // MARK: - Sessions

    func loadSession(_ session: Session) {
        midiEngine.panicAllNotesOff()
        sessionStore.loadSession(session)
        activateSession(.load)
    }

    /// Choose what `launchIfNeeded` starts with. Unlike a normal launch, someone picked it, so
    /// Free Mode from the last performance does not carry over.
    func prepareSession(_ session: Session) {
        leaveFreeMode()
        sessionStore.loadSession(session)
    }

    /// Rebuild every channel from the current session and apply its active song.
    /// External MIDI is not sent, because nobody chose a song.
    func activateSession(_ reason: SessionActivation) {
        activation += 1
        let current = activation
        finishBackgroundSave()

        if reason == .load {
            leaveFreeMode()
        }

        audioEngine.restorePlugins(from: sessionStore.currentSession.channels) { [weak self] in
            guard let self, current == self.activation else { return }
            let session = self.sessionStore.currentSession

            self.audioEngine.performMixerBatch {
                self.audioEngine.masterVolume = session.masterVolume
            }
            if let song = session.activeSong {
                self.apply(song)
            } else {
                self.lastRecalledSong = nil
            }
            if reason == .recovery {
                self.audioEngine.performMixerBatch {
                    for config in session.channels {
                        self.audioEngine.channel(id: config.id)?.apply(config)
                    }
                }
            }
            self.audioEngine.channelStrips.forEach { self.copyMixerToSession(from: $0) }

            self.isReady = true
            if reason == .load {
                self.save()
            }
            if reason != .recovery {
                self.sessionStore.reportUnreadablePresets(in: self.audioEngine.channelStrips)
            }
            self.broadcast(.state)
        }

        // Loading and recovery leave the engine stopped if the performer had stopped it
        if reason == .launch {
            audioEngine.start()
        }
    }

    // MARK: - Background Save

    private final class BackgroundSave {
        let sessionID: UUID
        var plugins: ArraySlice<(strip: ChannelStrip, slotID: UUID)>
        var endTask: (() -> Void)?

        init(sessionID: UUID, plugins: [(strip: ChannelStrip, slotID: UUID)]) {
            self.sessionID = sessionID
            self.plugins = plugins[...]
        }

        func end() {
            endTask?()
            endTask = nil
        }
    }

    /// Music keeps playing in the background and MIDI arrives on the main queue, so read one
    /// plugin per turn and never wait for the disk. Coming back to the front changes nothing.
    func saveForBackground() {
        guard isReady else { return }
        finishBackgroundSave()

        let work = BackgroundSave(
            sessionID: sessionStore.currentSession.id,
            plugins: audioEngine.channelStrips.flatMap { strip in strip.loadedSlotIDs.map { (strip, $0) } }
        )
        backgroundSave = work
        work.endTask = beginBackgroundTask { [weak self] in
            guard let self else { return }
            if work === self.backgroundSave {
                self.backgroundSave = nil
                self.save()
            }
            self.sessionStore.flushPendingSave()
            work.end()
        }

        sessionStore.writePendingSave()
        captureNextPlugin(for: work)
    }

    private func captureNextPlugin(for work: BackgroundSave) {
        DispatchQueue.main.async { [weak self] in
            guard let self, work === self.backgroundSave else { return }
            guard self.sessionStore.currentSession.id == work.sessionID, let plugin = work.plugins.popFirst() else {
                self.finishBackgroundSave()
                return
            }
            // Channel ids survive a rebuild and Save As, so compare the strip itself
            if self.audioEngine.channel(id: plugin.strip.id) === plugin.strip {
                self.sessionStore.capturePluginState(ofSlot: plugin.slotID, from: plugin.strip)
            }
            self.captureNextPlugin(for: work)
        }
    }

    /// Write whatever has been captured. Plugins not reached yet keep their last saved state.
    private func finishBackgroundSave() {
        guard let work = backgroundSave else { return }
        backgroundSave = nil
        save()
        sessionStore.writePendingSave()
        sessionStore.afterPendingWrites { work.end() }
    }

    // MARK: - Songs

    func guitarAction(_ action: MIDIEngine.GuitarAction) {
        let session = sessionStore.currentSession
        guard isReady, !audioEngine.isRestoringPlugins, session.activeSong?.bloom != nil,
              let index = session.songs.firstIndex(where: { $0.id == session.activeSongId }) else { return }
        switch action {
        case .bloom:
            guard audioEngine.isRunning, !audioEngine.isInputSilenced else { return }
            audioEngine.bloom.setEnabled(!audioEngine.bloom.isEnabled)
        case .next, .previous:
            let next = index + (action == .next ? 1 : -1)
            guard session.songs.indices.contains(next) else { return }
            activateSong(session.songs[next])
        }
    }

    /// Switch to a song someone picked by touch, MIDI or remote.
    func activateSong(_ song: PerformanceSong) {
        leaveFreeMode()
        apply(song)

        if let bpm = song.bpm {
            // Send tap tempo to external devices (e.g., Helix)
            midiEngine.sendTapTempo(bpm: bpm)
        }
        if !song.externalMIDIMessages.isEmpty {
            midiEngine.sendExternalMIDIMessages(song.externalMIDIMessages)
        }

        // Saving is the slow part, so it comes after everything audible
        sessionStore.currentSession.activeSongId = song.id
        audioEngine.channelStrips.forEach { copyMixerToSession(from: $0) }
        save()
        broadcast(.state)
    }

    private func apply(_ song: PerformanceSong) {
        applyMusicalSettings(song)
        audioEngine.recall(song)
        lastRecalledSong = song
    }

    /// Key, scale, ChordPad and tempo, without touching the mixer.
    private func applyMusicalSettings(_ song: PerformanceSong) {
        midiEngine.applySongSettings(Song(
            name: song.name,
            rootNote: song.rootNote,
            scaleType: song.scaleType,
            filterMode: song.filterMode,
            transposeEnabled: song.transposeEnabled,
            transposeBaseNote: song.transposeBaseNote,
            preset: .empty,
            bpm: song.bpm
        ))

        // Each of these writes settings to disk when set
        if midiEngine.chordPadPerformanceMode != song.chordPadPerformanceMode {
            midiEngine.chordPadPerformanceMode = song.chordPadPerformanceMode
        }
        if midiEngine.chordPadNoteCount != song.chordPadNoteCount {
            midiEngine.chordPadNoteCount = song.chordPadNoteCount
        }
        if midiEngine.chordPadStrumIntervalMs != song.chordPadStrumIntervalMs {
            midiEngine.chordPadStrumIntervalMs = song.chordPadStrumIntervalMs
        }
        if midiEngine.chordPadArpPattern != song.chordPadArpPattern {
            midiEngine.chordPadArpPattern = song.chordPadArpPattern
        }
        if midiEngine.chordPadArpRate != song.chordPadArpRate {
            midiEngine.chordPadArpRate = song.chordPadArpRate
        }
        applyFreeModeOverride(using: song)

        if let bpm = song.bpm {
            midiEngine.currentBPM = bpm
            audioEngine.setTempo(Double(bpm))
        }
    }

    private func songTriggered(by note: Int, channel: Int, sourceName: String?) -> PerformanceSong? {
        sessionStore.currentSession.songs.first { song in
            song.triggerNote == note
                && (song.triggerChannel == nil || song.triggerChannel == channel)
                && (song.triggerSourceName == nil || song.triggerSourceName == sourceName)
        }
    }

    // MARK: - Free Mode

    func toggleFreeMode() {
        releaseHeldNotes()
        guard let song = sessionStore.currentSession.activeSong else {
            isFreeModeEnabled.toggle()
            return
        }
        if !isFreeModeEnabled {
            freeModeRootNote = song.rootNote
        }
        isFreeModeEnabled.toggle()
        applyMusicalSettings(song)
    }

    func shiftFreeModeKey(_ delta: Int) {
        freeModeRootNote = (freeModeRootNote + delta + 12) % 12
        guard let song = sessionStore.currentSession.activeSong else { return }
        releaseHeldNotes()
        applyFreeModeOverride(using: song)
    }

    private func leaveFreeMode() {
        if isFreeModeEnabled {
            isFreeModeEnabled = false
        }
    }

    private func releaseHeldNotes() {
        if midiEngine.hasActiveNoteState {
            midiEngine.releaseAllNotes()
        }
    }

    private func applyFreeModeOverride(using song: PerformanceSong) {
        guard isFreeModeEnabled else { return }
        midiEngine.currentRootNote = freeModeRootNote
        midiEngine.currentChordRootNote = freeModeRootNote
        midiEngine.currentScaleType = song.scaleType
        midiEngine.filterMode = .off
        midiEngine.currentTransposeSemitones = 0
    }

    // MARK: - Mixer

    private func copyMixerToSession(from strip: ChannelStrip) {
        guard let index = sessionStore.currentSession.channels.firstIndex(where: { $0.id == strip.id }) else { return }
        sessionStore.currentSession.channels[index].volume = strip.volume
        sessionStore.currentSession.channels[index].pan = strip.pan
        sessionStore.currentSession.channels[index].isMuted = strip.isMuted
    }

    /// Move the fader of every channel mapped to this MIDI input.
    private func setVolume(
        _ volume: Float,
        channel: Int,
        sourceName: String?,
        where isMapped: (ChannelConfiguration) -> Bool
    ) {
        for config in sessionStore.currentSession.channels where isMapped(config) {
            guard config.controlChannel == nil || config.controlChannel == channel,
                  config.controlSourceName == nil || config.controlSourceName == sourceName else { continue }
            audioEngine.channel(id: config.id)?.volume = volume
        }
    }

    private func playImpact() {
        UIImpactFeedbackGenerator(style: .medium).impactOccurred()
    }
}
