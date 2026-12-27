import SwiftUI

struct MixerView: View {
    @EnvironmentObject var audioEngine: MacAudioEngine
    @EnvironmentObject var midiEngine: MacMIDIEngine
    @EnvironmentObject var sessionStore: MacSessionStore
    @EnvironmentObject var discovery: KeyframeDiscovery
    @Environment(\.openWindow) private var openWindow
    @ObservedObject var themeProvider: ThemeProvider = .shared
    @State private var selectedChannelID: UUID?
    @State private var showingSongs = false
    @State private var showingRename = false
    @State private var editingName = ""
    @State private var showInspector = true
    @State private var pendingRemoval: MacChannelConfiguration?

    private var colors: ThemeColors { themeProvider.colors }
    private var session: MacSession { sessionStore.currentSession }
    private var currentChannel: MacChannelStrip? {
        audioEngine.channelStrips.first { $0.id == selectedChannelID }
    }

    var body: some View {
        Group {
            if audioEngine.isRestoringPlugins {
                LoadingScreen(audioEngine: audioEngine, colors: colors)
            } else {
                VStack(spacing: 0) {
                    header
                    Divider()
                    HStack(spacing: 0) {
                        HSplitView {
                            Group {
                                if showingSongs {
                                    PresetGridView(themeProvider: themeProvider)
                                } else if audioEngine.channelStrips.isEmpty {
                                    emptyState
                                } else {
                                    channelStrips
                                }
                            }
                            .frame(minWidth: 315, maxWidth: .infinity, maxHeight: .infinity)
                            if showInspector, let channel = currentChannel {
                                ChannelDetailView(channel: channel, config: binding(for: channel), colors: colors)
                                    .frame(minWidth: 324, idealWidth: 360, maxWidth: 480)
                                    .id(channel.id)
                            }
                        }
                        Divider()
                        master
                    }
                    Divider()
                    status
                }
                .foregroundStyle(colors.primaryText)
                .background(colors.windowBackground)
            }
        }
        .macAppearance(colors)
        .navigationTitle(session.displayName + (sessionStore.isDocumentDirty ? " — Edited" : ""))
        .onChange(of: session.id) { _, _ in
            selectedChannelID = nil
            pendingRemoval = nil
            showingRename = false
        }
        .alert("Remove channel?", isPresented: .init(
            get: { pendingRemoval != nil }, set: { if !$0 { pendingRemoval = nil } }
        ), presenting: pendingRemoval) { config in
            Button("Remove", role: .destructive) { removeChannel(id: config.id) }
            Button("Cancel", role: .cancel) {}
        } message: { config in
            Text("This removes “\(config.name)”, its plugins and its MIDI mappings from this session.")
        }
    }

    private var header: some View {
        HStack(spacing: 9) {
            KeyframeMark(height: 18, colors: colors)
            HStack(spacing: 2) {
                mode("Mixer", symbol: "slider.horizontal.3", songs: false)
                mode("Songs", symbol: "music.note.list", songs: true)
            }
            .fixedSize(horizontal: true, vertical: false)
            .padding(3)
            .background(colors.field, in: RoundedRectangle(cornerRadius: ThemeStyle.radius(9)))
            Button {
                editingName = session.name
                showingRename = true
            } label: {
                HStack(spacing: 6) {
                    if sessionStore.isDocumentDirty { Circle().fill(colors.accentInk).frame(width: 6, height: 6) }
                    Text(session.displayName).lineLimit(1).truncationMode(.middle)
                    Image(systemName: "pencil").panelFont(.caption).foregroundStyle(colors.secondaryText)
                }
                .frame(minHeight: 30)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .panelFont(.system(size: 14, weight: .semibold))
            .accessibilityLabel("Rename \(session.displayName)")
            .help("Rename \(session.displayName)")
            .popover(isPresented: $showingRename) { renameForm }
            CompactSaveButton(isDirty: sessionStore.isDocumentDirty, colors: colors, onSave: { MacShowController.shared.save() })
            Spacer(minLength: 0)
            controls
                .fixedSize(horizontal: true, vertical: false)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .background(colors.sectionBackground)
    }

    private func mode(_ title: String, symbol: String, songs: Bool) -> some View {
        Button { showingSongs = songs } label: { Label(title, systemImage: symbol) }
            .buttonStyle(MacButtonStyle(colors, showingSongs == songs ? .primary : .plain))
            .accessibilityAddTraits(showingSongs == songs ? .isSelected : [])
            .accessibilityIdentifier("mac.\(title)")
    }

    private var controls: some View {
        HStack(spacing: 7) {
            Button { openWindow(id: "setlist-studio") } label: { Label("Studio", systemImage: "ipad") }
                .buttonStyle(MacButtonStyle(colors))
                .accessibilityIdentifier("mac.studio")
                .help("Prepare setlists for your iPad (⇧⌘K)")
            Button { openWindow(id: "setlist") } label: { Label("Setlist", systemImage: "list.number") }
                .buttonStyle(MacButtonStyle(colors))
                .help("Open the setlist window (⌘L)")
            if !showingSongs {
                Menu {
                    Button("Instrument channel") { addChannel(kind: .instrument) }
                    Button("Audio channel") { addChannel(kind: .audioInput) }
                } label: {
                    Label("Channel", systemImage: "plus")
                        .panelFont(.system(size: 13, weight: .semibold))
                        .frame(minHeight: 30)
                }
                .menuStyle(.borderlessButton)
                .padding(.horizontal, 8)
                .frame(minHeight: 30)
                .background(colors.field, in: RoundedRectangle(cornerRadius: ThemeStyle.radius(7)))
                .overlay { RoundedRectangle(cornerRadius: ThemeStyle.radius(7)).strokeBorder(colors.border, lineWidth: colors.borderWidth) }
                .accessibilityLabel("Add channel")
            }
            Button {
                if currentChannel == nil {
                    selectedChannelID = audioEngine.channelStrips.first?.id
                    showInspector = true
                } else {
                    showInspector.toggle()
                }
            } label: {
                Image(systemName: "sidebar.trailing")
            }
            .buttonStyle(MacButtonStyle(colors, showInspector && currentChannel != nil ? .selected : .standard))
            .disabled(audioEngine.channelStrips.isEmpty)
            .help(showInspector && currentChannel != nil ? "Hide channel settings" : "Show channel settings")
            .accessibilityLabel("Channel settings")
            .accessibilityIdentifier("mac.inspector")
            SettingsLink { Image(systemName: "gearshape") }
                .buttonStyle(MacButtonStyle(colors, .plain))
                .accessibilityLabel("Settings")
                .help("Settings (⌘,)")
            Divider().frame(height: 22)
            Button(action: toggleEngine) {
                Image(systemName: audioEngine.isRunning ? "stop.fill" : "play.fill")
            }
            .buttonStyle(MacButtonStyle(colors, .primary))
            .accessibilityLabel(audioEngine.isRunning ? "Stop audio engine" : "Start audio engine")
            .help(audioEngine.isRunning ? "Stop audio engine (Space)" : "Start audio engine (Space)")
            .accessibilityIdentifier("mac.engine")
            Button("Panic") { audioEngine.panicAllNotesOff() }
                .buttonStyle(MacButtonStyle(colors, .mute))
                .help("All notes off (⌘.)")
                .accessibilityIdentifier("mac.panic")
        }
    }

    private var renameForm: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Session name").panelFont(.headline)
            TextField("Name", text: $editingName).macField(colors)
            HStack {
                Spacer()
                Button("Cancel") { showingRename = false }.keyboardShortcut(.cancelAction)
                Button("Save") {
                    sessionStore.currentSession.name = editingName.trimmingCharacters(in: .whitespacesAndNewlines)
                    sessionStore.saveCurrentSession()
                    showingRename = false
                }
                .keyboardShortcut(.defaultAction)
                .disabled(editingName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
        .padding(16)
        .frame(width: 315)
    }

    private var channelStrips: some View {
        ScrollViewReader { reader in
            ScrollView(.horizontal) {
                HStack(spacing: 10) {
                    ForEach(audioEngine.channelStrips) { channel in
                        TEChannelStripView(
                            channel: channel, config: binding(for: channel),
                            isSelected: showInspector && selectedChannelID == channel.id,
                            onSelect: {
                                selectedChannelID = channel.id
                                showInspector = true
                            },
                            onRemove: { pendingRemoval = session.channels.first { $0.id == channel.id } },
                            colors: colors
                        )
                    }
                }
                .padding(14)
            }
            .onChange(of: selectedChannelID) { _, id in
                if let id { reader.scrollTo(id) }
            }
        }
    }

    private var emptyState: some View {
        VStack(spacing: 12) {
            Image(systemName: "pianokeys")
                .panelFont(.system(size: 32, weight: .medium))
                .foregroundStyle(colors.accentInk)
            Text("Add your first channel").panelFont(.title2.bold())
            Text("Play an instrument with MIDI or bring in a live audio input.")
                .foregroundStyle(colors.secondaryText)
                .multilineTextAlignment(.center)
            HStack(spacing: 8) {
                Button { addChannel(kind: .instrument) } label: { Label("Instrument", systemImage: "plus") }
                    .buttonStyle(MacButtonStyle(colors, .primary))
                    .accessibilityIdentifier("mac.addInstrument")
                Button { addChannel(kind: .audioInput) } label: { Label("Audio", systemImage: "plus") }
                    .buttonStyle(MacButtonStyle(colors))
            }
            .padding(.top, 4)
        }
        .padding(16)
    }

    private var isLearningMaster: Bool {
        guard let target = midiEngine.learningTarget else { return false }
        return target.target == .masterVolume
    }

    private var hasMasterMapping: Bool {
        midiEngine.midiMappings.contains { $0.target == .masterVolume }
    }

    private var master: some View {
        VStack(spacing: 10) {
            Text("Master").panelFont(.headline)
            HStack(spacing: 8) {
                TEVerticalFader(value: $audioEngine.masterVolume, colors: colors, label: "Master volume")
                    .overlay { mappingOutline(learning: isLearningMaster, mapped: hasMasterMapping, colors: colors) }
                    .contextMenu {
                        if isLearningMaster {
                            Button("Cancel Learn") { midiEngine.cancelMIDILearn() }
                        } else {
                            Button("MIDI Learn Master Volume") { midiEngine.startMIDILearn(for: .masterVolume) }
                                .disabled(!midiEngine.isAvailable)
                            if let mapping = midiEngine.midiMappings.first(where: { $0.target == .masterVolume }) {
                                Button("Clear Master Mapping") { midiEngine.removeMapping(mapping) }
                            }
                        }
                    }
                    .accessibilityIdentifier("mac.master")
                TEMeterView(level: audioEngine.peakLevel, colors: colors)
            }
            Text(audioEngine.masterVolume.percentLabel)
                .font(TEFonts.mono(16, weight: .bold))
            Divider()
            Text(audioEngine.isRunning ? "CPU \(Int(audioEngine.cpuUsage))%" : "CPU —")
                .help("Keyframe’s share of the Mac’s total CPU capacity while audio is running")
                .font(TEFonts.mono(12, weight: .semibold))
                .foregroundStyle(audioEngine.cpuUsage > 80 ? colors.warning : colors.secondaryText)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 18)
        .frame(width: 96)
        .background(colors.sectionBackground)
    }

    private var selectionSummary: String? {
        if let id = sessionStore.currentSongId, let song = session.songs.first(where: { $0.id == id }) {
            if let index = sessionStore.currentSectionIndex, song.sections.indices.contains(index) {
                return "\(song.name)  ›  \(song.sections[index].name)"
            }
            return song.name
        }
        if let index = sessionStore.currentPresetIndex, session.presets.indices.contains(index) {
            return session.presets[index].name
        }
        return nil
    }

    private var status: some View {
        HStack(spacing: 14) {
            if let problem = audioEngine.startFailure {
                Label("Audio failed", systemImage: "exclamationmark.triangle")
                    .foregroundStyle(colors.warning)
                    .help(problem + " Check Audio settings and press Play to try again.")
            } else {
                HStack(spacing: 6) {
                    Circle().fill(audioEngine.isRunning ? colors.success : colors.secondaryText).frame(width: 7, height: 7)
                    Text(audioEngine.isRunning ? "Audio on" : "Audio off")
                }
            }
            if midiEngine.isAvailable {
                MacMIDIStatus(lastActivity: midiEngine.lastActivity, count: midiEngine.connectedSources.count, colors: colors)
            } else {
                Label("MIDI unavailable", systemImage: "exclamationmark.triangle")
                    .foregroundStyle(colors.warning)
                    .help("Open MIDI settings for recovery steps.")
                    .fixedSize()
            }
            if let target = midiEngine.learningTarget {
                Text("Learning \(target.displayName)").foregroundStyle(colors.accentInk).lineLimit(1)
                Button("Cancel", action: midiEngine.cancelMIDILearn).controlSize(.small)
            } else if !midiEngine.midiMappings.isEmpty {
                Text("\(midiEngine.midiMappings.count) mapped")
            }
            Spacer(minLength: 0)
            if let selectionSummary {
                Label(selectionSummary, systemImage: "speaker.wave.2.fill")
                    .fontWeight(.semibold)
                    .foregroundStyle(colors.primaryText)
                    .lineLimit(1)
            }
            Text("\(midiEngine.currentBPM) BPM").monospacedDigit()
            Text("\(NoteName.from(midiValue: midiEngine.currentRootNote)?.musicalName ?? "?") \(midiEngine.currentScaleType.rawValue)")
        }
        .panelFont(.system(size: 12, weight: .medium))
        .foregroundStyle(colors.secondaryText)
        .padding(.horizontal, 16)
        .frame(height: 34)
        .background(colors.sectionBackground)
    }

    // MARK: - Actions

    private func toggleEngine() {
        if audioEngine.isRunning {
            audioEngine.stop()
        } else {
            audioEngine.start()
        }
    }

    private func addChannel(kind: MacChannelKind) {
        let channel = audioEngine.addChannel(kind: kind)

        let config = MacChannelConfiguration(
            id: channel.id,
            kind: kind,
            name: kind == .audioInput
                ? "AUD \(audioEngine.channelStrips.count)"
                : "Channel \(audioEngine.channelStrips.count)",
            audioInputDisplayName: kind == .audioInput ? audioEngine.currentInputName : nil
        )
        sessionStore.addChannel(config)
        discovery.broadcastState()

        selectedChannelID = channel.id
        showInspector = true
    }

    private func removeChannel(id: UUID) {
        guard let strip = audioEngine.channelStrips.firstIndex(where: { $0.id == id }),
              let config = session.channels.firstIndex(where: { $0.id == id }) else { return }
        if selectedChannelID == id { selectedChannelID = nil }
        audioEngine.removeChannel(at: strip)
        sessionStore.removeChannel(at: config)
        midiEngine.loadMappings(from: sessionStore.currentSession, removingChannel: id)
        discovery.broadcastState()
    }

    private func binding(for channel: MacChannelStrip) -> Binding<MacChannelConfiguration> {
        Binding(
            get: {
                session.channels.first { $0.id == channel.id } ?? MacChannelConfiguration(id: channel.id, name: channel.name)
            },
            set: { updated in
                // An AU can finish loading after a different show has opened.
                guard audioEngine.channelStrips.contains(where: { $0 === channel }) else { return }
                sessionStore.updateChannel(updated)
                if updated.kind == .audioInput, channel.kind != .audioInput {
                    audioEngine.useAudioInput(for: channel)
                } else if updated.kind == .instrument, channel.kind != .instrument {
                    audioEngine.useInstrumentSource(for: channel)
                }
                discovery.broadcastChannelState()
            }
        )
    }
}

/// Expire even if audio is stopped and no more MIDI events arrive.
private struct MacMIDIStatus: View {
    let lastActivity: Date?
    let count: Int
    let colors: ThemeColors
    @State private var active = false

    var body: some View {
        HStack(spacing: 6) {
            Circle().fill(active ? colors.success : colors.border).frame(width: 7, height: 7)
                .accessibilityHidden(true)
            Text("MIDI \(count)")
                .accessibilityLabel(count == 1 ? "1 MIDI input" : "\(count) MIDI inputs")
                .accessibilityValue(active ? "Receiving" : "Idle")
        }
        .task(id: lastActivity) {
            let remaining = (lastActivity?.timeIntervalSinceNow ?? -1) + 1
            guard remaining > 0 else { active = false; return }
            active = true
            do { try await Task.sleep(for: .seconds(min(remaining, 1))) }
            catch { return }
            active = false
        }
    }
}

private func mappingOutline(learning: Bool, mapped: Bool, colors: ThemeColors) -> some View {
    RoundedRectangle(cornerRadius: ThemeStyle.radius(7)).strokeBorder(learning ? colors.accent : (mapped ? colors.input : Color.clear), lineWidth: 2)
        .allowsHitTesting(false)
}

private extension Float {
    var percentLabel: String { "\(Int(((isFinite ? self : 0) * 100).rounded()))%" }
}

struct TEChannelStripView: View {
    @ObservedObject var channel: MacChannelStrip
    @Binding var config: MacChannelConfiguration
    @EnvironmentObject var midiEngine: MacMIDIEngine
    var isSelected: Bool
    var onSelect: () -> Void
    var onRemove: () -> Void
    let colors: ThemeColors

    @State private var showingPluginBrowser = false
    @State private var unavailable = false
    @ObservedObject private var editors = PluginWindowManager.shared

    /// Check if this channel is the current MIDI learn target
    private var isLearningVolume: Bool {
        guard let target = midiEngine.learningTarget else { return false }
        return target.target == .channelVolume && target.channelId == channel.id
    }

    private var isLearningMute: Bool {
        guard let target = midiEngine.learningTarget else { return false }
        return target.target == .channelMute && target.channelId == channel.id
    }

    private var hasVolumeMapping: Bool {
        midiEngine.midiMappings.contains { $0.target == .channelVolume && $0.targetChannelId == channel.id }
    }

    private var hasMuteMapping: Bool {
        midiEngine.midiMappings.contains { $0.target == .channelMute && $0.targetChannelId == channel.id }
    }


    private var inputMissing: Bool {
        config.kind == .instrument && midiEngine.isSourceMissing(channel.midiSourceName)
    }

    private var sourceStatus: String {
        if inputMissing { return MacInputWarning.message(for: channel.midiSourceName) }
        return config.kind == .audioInput ? "Audio input" : (channel.midiSourceName ?? "All MIDI inputs")
    }

    private var effectWarning: String? {
        let affected = channel.effectSlots.compactMap { slot -> String? in
            if slot.keepsSavedState { return "\(slot.info.name) · Saved settings unavailable" }
            if slot.unit == nil && !channel.isLoading { return "\(slot.info.name) · Not loaded" }
            return nil
        }
        return affected.isEmpty ? nil : affected.joined(separator: ", ")
    }

    private var marker: String { String(format: "%02d", channel.index + 1) }

    var body: some View {
        VStack(spacing: 9) {
            Button(action: onSelect) {
                VStack(alignment: .leading, spacing: 5) {
                    HStack(spacing: 5) {
                        Image(systemName: config.kind == .instrument ? "pianokeys" : "waveform")
                        Text(marker).font(TEFonts.mono(12, weight: .semibold))
                        Spacer(minLength: 0)
                        Image(systemName: "slider.horizontal.3")
                    }
                    .foregroundStyle(isSelected ? colors.accentInk : colors.secondaryText)
                    Text(config.name)
                        .panelFont(.system(size: 14, weight: .semibold))
                        .lineLimit(2, reservesSpace: true)
                        .multilineTextAlignment(.leading)
                    // Reserve the same height for both states so one missing
                    // keyboard cannot move a single channel's fader.
                    Group {
                        if inputMissing {
                            HStack(spacing: 3) {
                                Image(systemName: "exclamationmark.triangle.fill")
                                Text("Input offline")
                            }
                            .foregroundStyle(colors.warning)
                        } else {
                            Text(sourceStatus).foregroundStyle(colors.secondaryText)
                        }
                    }
                    .lineLimit(1)
                    .minimumScaleFactor(0.88)
                    .frame(height: 15)
                    .help(sourceStatus)
                }
                .panelFont(.system(size: 11, weight: .medium))
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Edit \(config.name)")
            .accessibilityValue(sourceStatus)
            .accessibilityIdentifier("mac.channel.\(channel.index + 1)")
            .accessibilityAddTraits(isSelected ? .isSelected : [])
            .help("Edit \(config.name)")
            instrumentSlot
            HStack(spacing: 10) {
                TEVerticalFader(value: $channel.volume, colors: colors, label: "\(config.name) volume")
                    .overlay { mappingOutline(learning: isLearningVolume, mapped: hasVolumeMapping, colors: colors) }
                    .contextMenu { volumeContextMenu }
                    .accessibilityIdentifier("mac.channel.\(channel.index + 1).volume")
                TEMeterView(level: channel.peakLevel, colors: colors)
            }
            .padding(.horizontal, 8)
            Text(channel.volume.percentLabel)
                .font(TEFonts.mono(15, weight: .bold))
                .accessibilityHidden(true)
            HStack(spacing: 5) {
                Button { channel.isMuted.toggle() } label: { Text("M").frame(maxWidth: .infinity) }
                    .buttonStyle(MacButtonStyle(colors, channel.isMuted ? .mute : .standard))
                    .overlay { mappingOutline(learning: isLearningMute, mapped: hasMuteMapping, colors: colors) }
                    .contextMenu { muteContextMenu }
                    .help(channel.isMuted ? "Unmute \(config.name)" : "Mute \(config.name)")
                    .accessibilityLabel("Mute \(config.name)")
                    .accessibilityValue(channel.isMuted ? "On" : "Off")
                    .accessibilityIdentifier("mac.channel.\(channel.index + 1).mute")
                Button { channel.isSoloed.toggle() } label: { Text("S").frame(maxWidth: .infinity) }
                    .buttonStyle(MacButtonStyle(colors, channel.isSoloed ? .selected : .standard))
                    .help(channel.isSoloed ? "Unsolo \(config.name)" : "Solo \(config.name)")
                    .accessibilityLabel("Solo \(config.name)")
                    .accessibilityValue(channel.isSoloed ? "On" : "Off")
                    .accessibilityIdentifier("mac.channel.\(channel.index + 1).solo")
            }
            HStack(spacing: 4) {
                let warning = effectWarning
                Button(action: onSelect) {
                    HStack(spacing: 4) {
                        if warning != nil { Image(systemName: "exclamationmark.triangle.fill") }
                        Text("\(config.effects.count) FX")
                    }
                    .font(TEFonts.mono(12, weight: .medium))
                    .foregroundStyle(warning == nil ? colors.secondaryText : colors.warning)
                }
                .help(warning ?? "Channel effects")
                .accessibilityLabel("Effects for \(config.name)")
                .accessibilityValue(warning ?? "\(config.effects.count)")
                Spacer(minLength: 0)
                Button(action: onRemove) { Image(systemName: "trash") }
                    .help("Remove \(config.name)…")
                    .accessibilityLabel("Remove \(config.name)")
            }
            .buttonStyle(MacButtonStyle(colors, .plain))
            .foregroundStyle(colors.secondaryText)
        }
        .padding(11)
        .frame(width: 132)
        .background(colors.sectionBackground, in: RoundedRectangle(cornerRadius: ThemeStyle.radius(12)))
        .overlay {
            RoundedRectangle(cornerRadius: ThemeStyle.radius(12))
                .strokeBorder(isSelected ? colors.accentInk : colors.border, lineWidth: isSelected ? 2 : colors.borderWidth)
                .allowsHitTesting(false)
        }
        .alert("No plugin editor", isPresented: $unavailable) {
            Button("OK", role: .cancel) {}
        } message: {
            Text("This Audio Unit didn’t provide an editor. You can still use its sound in the mixer.")
        }
        .sheet(isPresented: $showingPluginBrowser) { PluginBrowserSheet(channel: channel, config: $config, colors: colors) }
    }

    private var openingInstrument: Bool { editors.waiting.contains(channel.instrumentWindowId) }

    private var instrumentSlot: some View {
        Button(action: instrumentSlotAction) {
            Group {
                if config.kind == .audioInput {
                    Text(config.audioInputDisplayName ?? "System input")
                } else if openingInstrument {
                    Label("Cancel", systemImage: "xmark.circle")
                } else if let info = channel.instrumentInfo {
                    Text(info.name).foregroundStyle(channel.hasUnreadableInstrumentState ? colors.warning : colors.primaryText)
                } else if let missing = config.instrument {
                    Label(missing.name, systemImage: "exclamationmark.triangle")
                        .foregroundStyle(colors.warning)
                        .help("“\(missing.name)” is not loaded on this Mac. It stays in the session.")
                } else {
                    Label("Instrument", systemImage: "plus")
                }
            }
            .panelFont(.system(size: 12, weight: .medium))
            .multilineTextAlignment(.center)
            .lineLimit(2)
            .padding(.horizontal, 4)
            .frame(maxWidth: .infinity, minHeight: 38)
            .background(colors.field, in: RoundedRectangle(cornerRadius: ThemeStyle.radius(7)))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(config.kind == .audioInput)
        .help(instrumentLabel)
        .accessibilityLabel(instrumentLabel)
        .accessibilityIdentifier("mac.channel.\(channel.index + 1).plugin")
    }

    private var instrumentLabel: String {
        if config.kind == .audioInput {
            return "Input for \(config.name), \(config.audioInputDisplayName ?? "System input")"
        }
        if let info = channel.instrumentInfo, channel.isInstrumentLoaded {
            if openingInstrument { return "Cancel opening \(info.name) for \(config.name)" }
            return "Open \(info.name) for \(config.name)"
        }
        if let missing = config.instrument {
            return "Choose an instrument for \(config.name). \(missing.name) is unavailable."
        }
        return "Choose an instrument for \(config.name)"
    }

    private func instrumentSlotAction() {
        guard config.kind == .instrument else { return }
        if openingInstrument {
            editors.cancelOpening(id: channel.instrumentWindowId)
        } else if channel.isInstrumentLoaded {
            editors.openInstrumentEditor(for: channel, channelName: config.name) { unavailable = true }
        } else {
            // Show plugin browser to add instrument
            showingPluginBrowser = true
        }
    }

    @ViewBuilder
    private var volumeContextMenu: some View {
        if isLearningVolume {
            Button("Cancel Learn") {
                midiEngine.cancelMIDILearn()
            }
        } else {
            Button("MIDI Learn Volume") {
                midiEngine.startMIDILearn(for: .channelVolume(channelId: channel.id, name: config.name))
            }
            .disabled(!midiEngine.isAvailable)

            if hasVolumeMapping {
                Button("Clear Volume Mapping") {
                    if let mapping = midiEngine.midiMappings.first(where: {
                        $0.target == .channelVolume && $0.targetChannelId == channel.id
                    }) {
                        midiEngine.removeMapping(mapping)
                    }
                }
            }
        }
    }

    @ViewBuilder
    private var muteContextMenu: some View {
        if isLearningMute {
            Button("Cancel Learn") {
                midiEngine.cancelMIDILearn()
            }
        } else {
            Button("MIDI Learn Mute") {
                midiEngine.startMIDILearn(for: .channelMute(channelId: channel.id, name: config.name))
            }
            .disabled(!midiEngine.isAvailable)

            if hasMuteMapping {
                Button("Clear Mute Mapping") {
                    if let mapping = midiEngine.midiMappings.first(where: {
                        $0.target == .channelMute && $0.targetChannelId == channel.id
                    }) {
                        midiEngine.removeMapping(mapping)
                    }
                }
            }
        }
    }

}

// The visible thumb and pointer share the same travel, including at 0 and 100%.
struct TEVerticalFader: View {
    @Binding var value: Float
    let colors: ThemeColors
    let label: String
    private var level: CGFloat { value.isFinite ? CGFloat(min(max(value, 0), 1)) : 0 }

    var body: some View {
        GeometryReader { proxy in
            let height = max(1, proxy.size.height - 20)
            ZStack(alignment: .top) {
                Canvas { context, size in
                    for i in 0...20 {
                        let long = i.isMultiple(of: 5)
                        let inset: CGFloat = long ? 1 : 6
                        let tick = CGRect(x: inset, y: height * CGFloat(i) / 20 + 10, width: size.width - inset * 2, height: 1)
                        context.fill(Path(tick), with: .color(colors.primaryText.opacity(long ? 0.30 : 0.14)))
                    }
                }
                Capsule().fill(colors.rail)
                    .frame(width: 8)
                    .overlay(alignment: .bottom) {
                        Capsule().fill(colors.railFill).frame(width: 4, height: height * level)
                    }
                    .padding(.vertical, 10)
                FaderCap(colors: colors)
                    .frame(maxWidth: 44)
                    .frame(height: 20)
                    .offset(y: height * (1 - level))
            }
            .contentShape(Rectangle())
            .gesture(DragGesture(minimumDistance: 0).onChanged { drag in
                value = min(1, max(0, 1 - Float((drag.location.y - 10) / height)))
            })
        }
        .frame(minWidth: 42, minHeight: 64)
        .focusable()
        .onKeyPress(.upArrow) { adjust(0.01) }
        .onKeyPress(.downArrow) { adjust(-0.01) }
        // Keep the custom drawing and mouse gesture. AppKit needs a slider
        // role and a numeric range as well as the spoken percentage.
        .accessibilityRepresentation {
            Slider(value: $value, in: 0...1) { Text(label) }
                .accessibilityLabel(label)
                .accessibilityValue(value.percentLabel)
                .accessibilityAdjustableAction { direction in
                    // A stepped slider rounds the saved level before moving it.
                    _ = adjust(direction == .increment ? 0.01 : -0.01)
                }
        }
        .help("\(label) · Right-click for MIDI Learn")
    }

    private func adjust(_ step: Float) -> KeyPress.Result {
        // The macOS key callback can run inside a SwiftUI view update.
        // Read the live binding on the next turn so repeated steps accumulate.
        DispatchQueue.main.async { value = min(1, max(0, value + step)) }
        return .handled
    }
}

struct TEMeterView: View {
    let level: Float
    let colors: ThemeColors

    var body: some View {
        let fraction = level.isFinite ? CGFloat(min(1, max(0, (level + 60) / 60))) : 0
        MeterLights(fraction: fraction, colors: colors, steps: 24, warningStart: 0.8, clipStart: 0.9)
            .frame(width: 7)
            .padding(.vertical, 10)
    }
}


struct CompactSaveButton: View {
    let isDirty: Bool
    let colors: ThemeColors
    let onSave: () -> Bool
    @State private var saved = false
    @State private var reset: Task<Void, Never>?

    var body: some View {
        Button {
            guard onSave() else { return }
            reset?.cancel()
            saved = true
            reset = Task {
                try? await Task.sleep(for: .seconds(1.4))
                if !Task.isCancelled { saved = false }
            }
        } label: {
            Image(systemName: saved && !isDirty ? "checkmark" : "square.and.arrow.down")
                .foregroundStyle(saved && !isDirty ? colors.success : (isDirty ? colors.accentInk : colors.secondaryText))
        }
        .buttonStyle(MacButtonStyle(colors, .plain))
        .accessibilityLabel(saved && !isDirty ? "Saved" : "Save session")
        .help(isDirty ? "Save session (unsaved changes)" : "Save session")
        .onDisappear { reset?.cancel() }
    }
}

struct LoadingScreen: View {
    @ObservedObject var audioEngine: MacAudioEngine
    let colors: ThemeColors
    @State private var takingTime = false

    var body: some View {
        VStack(spacing: 20) {
            HStack(spacing: 10) {
                KeyframeMark(height: 18, colors: colors)
                Text("KEYFRAME")
                    .panelFont(.system(size: 23, weight: .black))
                    .tracking(1.5)
                    .foregroundStyle(colors.primaryText)
            }
            ProgressView().controlSize(.small)
            Text(audioEngine.restorationProgress.isEmpty ? "Preparing audio…" : audioEngine.restorationProgress)
                .foregroundStyle(colors.secondaryText)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 420)
            if takingTime {
                let waiting = audioEngine.channelStrips.flatMap(\.pendingPluginNames)
                if !waiting.isEmpty {
                    VStack(spacing: 8) {
                        Text("Waiting for \(waiting.joined(separator: ", "))")
                            .fontWeight(.medium)
                            .lineLimit(2)
                            .help(waiting.joined(separator: ", "))
                        Text("You can skip the remaining plugins for now. Their settings stay in the session.")
                            .foregroundStyle(colors.secondaryText)
                    }
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: 370)
                    Button("Continue with loaded plugins", action: audioEngine.continueWithLoadedPlugins)
                        .buttonStyle(MacButtonStyle(colors))
                }
            }
        }
        .task {
            do { try await Task.sleep(for: .seconds(5)) } catch { return }
            takingTime = true
        }
        .padding(22)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(colors.windowBackground)
    }
}
