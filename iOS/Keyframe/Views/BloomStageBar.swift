import AVFAudio
import KeyframeKit
import SwiftUI

/// A first soundcheck can start on the phone without a paired Mac.
struct AcousticSetupView: View {
    enum Destination {
        case emptySession(UUID)
        case savedSessions(onSave: (String) -> Void)
    }

    let destination: Destination
    @Environment(\.dismiss) private var dismiss
    @State private var key = NoteName.g
    @State private var scale = ScaleType.major
    @State private var tempo = 86
    @State private var plugins: [DeviceInventory.Plugin]?
    @State private var scan = 0
    @State private var error: String?
    @State private var saving = false
    @State private var store = SessionStore.shared
    @State private var audio = AudioEngine.shared

    var body: some View {
        VStack(spacing: 0) {
            EditorHeader(title: "Acoustic guitar", cancel: { dismiss() }, confirmTitle: saveOnly ? "Save" : "Create",
                         canConfirm: plugins != nil && !saving, confirm: create)
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    if saving {
                        ProgressView("Saving session…")
                    } else if let error {
                        VStack(alignment: .leading, spacing: 10) {
                            EditorHelp(error, color: ThemeColors.editor.danger)
                                .accessibilityIdentifier("acoustic.error")
                            if plugins == nil {
                                Button("Check again") { scan += 1 }
                                    .buttonStyle(PanelButtonStyle())
                                    .accessibilityIdentifier("acoustic.retry")
                            }
                        }
                        .editorPanel()
                    } else if plugins == nil {
                        ProgressView("Checking for Bloom…")
                    } else if saveOnly {
                        EditorHelp("Save “\(store.nextAcousticName)” as a separate session. Your open session and audio stay as they are.")
                    }
                    VStack(alignment: .leading, spacing: 10) {
                        PanelTitle("Sounding key")
                        ChoiceGrid(selection: $key, choices: NoteName.allCases, columns: 6,
                                   identifier: "acoustic.key", accent: true,
                                   spokenTitle: { "Sounding key \($0.spokenName)" }) { $0.musicalName }
                        ChoiceGrid(selection: $scale, choices: ScaleType.allCases, columns: 2,
                                   identifier: "acoustic.scale") { $0.rawValue }
                        Divider()
                        NumberControl(label: "BPM", value: $tempo, range: 40...240, identifier: "acoustic.bpm")
                    }
                    .editorPanel()
                    VStack(alignment: .leading, spacing: 10) {
                        PanelTitle("Four cues")
                        LabeledContent("Intro", value: "Pad")
                        LabeledContent("Verse", value: "Pad, bass")
                        LabeledContent("Chorus", value: "Pad, bass, pulse, steel")
                        LabeledContent("Ending", value: "Pad, steel")
                        Divider()
                        EditorHelp(saveOnly
                            ? "When you’re ready to switch, save the current show, stop audio and choose Load session. Check the Acoustic input before starting audio."
                            : "Create stops audio. Connect your interface, check the Acoustic channel and restart audio in Edit. Bloom starts off.")
                    }
                    .panelFont(.subheadline)
                    .editorPanel()
                }
                .padding(16)
                .frame(maxWidth: 620)
                .frame(maxWidth: .infinity)
            }
            .scrollBounceBehavior(.basedOnSize)
        }
        .foregroundStyle(ThemeColors.editor.ink)
        .background(ThemeColors.editor.canvas)
        .preferredColorScheme(ThemeColors.setup.scheme)
        .disabled(saving)
        .interactiveDismissDisabled(saving)
        .task(id: scan) {
            plugins = nil
            error = nil
            let installed = await Task.detached(priority: .userInitiated) { DeviceInventory.Plugin.guitarPlugins() }.value
            guard !Task.isCancelled else { return }
            do {
                try SetlistConverter.checkGuitarPlugins(installed)
                plugins = installed
            } catch { self.error = error.localizedDescription }
        }
    }

    private var saveOnly: Bool {
        if case .savedSessions = destination { return true }
        return false
    }

    private func create() {
        guard let plugins, !saving else { return }
        do {
            let session = try store.makeAcousticSession(
                key: MusicalKey(key.displayName + (scale == .minor ? "m" : "")), tempo: tempo, plugins: plugins
            )
            switch destination {
            case .emptySession(let id):
                guard store.currentSession.id == id, store.currentSession.isBlankForGuitar,
                      audio.channelStrips.isEmpty, !audio.isRestoringPlugins else {
                    error = "The open session changed. Close this sheet and check the current setup."
                    return
                }
                audio.stop()
                dismiss()
                PerformanceCoordinator.shared.loadSession(session)
            case .savedSessions(let onSave):
                saving = true
                Task {
                    do {
                        try await store.importSession(session)
                        onSave(session.name)
                        dismiss()
                    } catch {
                        saving = false
                        self.error = "Couldn’t save the new session. Check device storage and tap Save again."
                    }
                }
            }
        } catch { self.error = error.localizedDescription }
    }
}

/// The acoustic path stays open while the player brings the arrangement in
/// or out. Never arm on session load, after panic, or after stopping audio.
struct BloomStageBar: View {
    let book: StageDivision?
    @State private var audio = AudioEngine.shared
    @State private var store = SessionStore.shared
    @State private var setup = false
    private var bloom: BloomRouter { audio.bloom }
    private var session: Session { store.currentSession }
    private var position: Int { session.songs.firstIndex { $0.id == session.activeSongId } ?? 0 }
    private var insert: (channel: ChannelStrip, slot: PluginSlot)? {
        guard let scene = bloom.scene, let channel = audio.channel(id: scene.inputID),
              let slot = channel.effectSlots.first(where: { $0.id == scene.effectID }) else { return nil }
        return (channel, slot)
    }
    private var active: [String] {
        (bloom.scene?.lanes ?? []).compactMap { lane in
            guard let strip = audio.channel(id: lane.channelID), !strip.isMuted, strip.volume > 0 else { return nil }
            return strip.name
        }
    }

    private var unavailable: String? {
        if audio.isRestoringPlugins { return "Loading sounds…" }
        if audio.inputPermission == .denied { return "Mic access off" }
        if audio.isInputSilenced { return "Feedback protection" }
        if !audio.isRunning { return "Audio off" }
        if insert?.channel.jackUnavailable == true { return "Input jack offline" }
        if bloom.issue != nil { return "Check Bloom" }
        return audio.canArmBloom ? nil : "Check guitar input"
    }

    @ViewBuilder
    private var guitarControl: some View {
        if let insert, insert.slot.isFailed || insert.slot.status == .loading {
            let loading = insert.slot.status == .loading
            Button {
                Task { await insert.channel.retryPlugin(id: insert.slot.id) }
            } label: {
                Label(loading ? "Loading…" : "Retry Bloom", systemImage: "arrow.clockwise")
                    .lineLimit(1)
                    .minimumScaleFactor(0.75)
            }
            .buttonStyle(PanelButtonStyle(.live))
            .disabled(loading)
            .accessibilityHint("Reload the guitar effect. Accompaniment stays off.")
            .accessibilityIdentifier("bloom.retry")
        } else {
            Button { PerformanceCoordinator.shared.guitarAction(.bloom) } label: {
                Label(bloom.isEnabled ? "Bloom on" : "Guitar only", systemImage: bloom.isEnabled ? "waveform" : "guitars")
                    .lineLimit(1)
                    .minimumScaleFactor(0.75)
            }
            .buttonStyle(PanelButtonStyle(bloom.isEnabled ? .lit : .live))
            .disabled(!audio.canArmBloom)
            .accessibilityLabel("Bloom accompaniment")
            .accessibilityValue(bloom.isEnabled ? "On" : "Off, guitar only")
            .accessibilityHint(bloom.isEnabled ? "Silence the layers" : "Play layers from the next chord")
            .accessibilityIdentifier("bloom.arm")
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 7) {
                HStack(spacing: 7) {
                    guitarControl

                    let parts = active
                    ViewThatFits(in: .horizontal) {
                        if let unavailable {
                            Text(unavailable).accessibilityIdentifier("bloom.unavailable")
                        } else {
                            Text(parts.isEmpty ? "Dry guitar" : (bloom.isEnabled ? "" : "Ready  ·  ") + parts.joined(separator: "  ·  "))
                            Text(parts.count == 1 ? "1 part" : "\(parts.count) parts")
                        }
                        Color.clear.frame(width: 0, height: 0)
                    }
                    .panelFont(.footnote.weight(.medium))
                    .foregroundStyle(ThemeColors.stage.secondaryText)
                    .lineLimit(1)
                    .layoutPriority(-1)
                    Spacer(minLength: 0)
                }
                .frame(width: book.map { $0.start - 12 }, alignment: .leading)
                if book != nil { Spacer(minLength: 0) }
                Button { setup = true } label: { Image(systemName: "slider.horizontal.3") }
                    .buttonStyle(PanelButtonStyle(.live))
                    .accessibilityLabel("Bloom parts and footswitches")
                    .accessibilityIdentifier("bloom.controls")
                step(.previous, disabled: position == 0)
                step(.next, disabled: position + 1 >= session.songs.count)
            }
            .dynamicTypeSize(...DynamicTypeSize.xLarge)
            .fixedSize(horizontal: false, vertical: true)
            if let issue = bloom.issue ?? bloom.warning, insert?.slot.isFailed != true, insert?.slot.status != .loading {
                Label(issue, systemImage: "exclamationmark.triangle")
                    .panelFont(.footnote)
                    .foregroundStyle(ThemeColors.stage.primaryText)
                    .frame(maxWidth: book.map { $0.start - 12 }, alignment: .leading)
            }
        }
        .padding(.horizontal, 12)
        .padding(.bottom, 6)
        .sheet(isPresented: $setup) { BloomControls() }
    }

    private func step(_ action: MIDIEngine.GuitarAction, disabled: Bool) -> some View {
        Button { PerformanceCoordinator.shared.guitarAction(action) } label: {
            Image(systemName: action == .next ? "chevron.right" : "chevron.left")
        }
        .buttonStyle(PanelButtonStyle(.live))
        .disabled(disabled)
        .accessibilityLabel(action.name)
        .accessibilityIdentifier("bloom." + action.rawValue)
    }
}

private struct BloomControls: View {
    @Environment(\.dismiss) private var dismiss
    @State private var audio = AudioEngine.shared
    @State private var midi = MIDIEngine.shared
    @State private var learning: MIDIEngine.GuitarAction?
    @State private var notice: String?

    var body: some View {
        VStack(spacing: 0) {
            EditorHeader(title: "Bloom") { dismiss() }
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    if let scene = audio.bloom.scene {
                        VStack(alignment: .leading, spacing: 10) {
                            PanelTitle("Guitar and layers")
                            if let strip = audio.channel(id: scene.inputID) {
                                LabeledContent(strip.name, value: strip.isMuted ? "Guitar muted" : "Guitar through Keyframe")
                            }
                            ForEach(scene.lanes, id: \.slot) { lane in
                                if let strip = audio.channel(id: lane.channelID) {
                                    Divider()
                                    LabeledContent("\(lane.slot)  ·  \(strip.name)", value: strip.isMuted ? "Muted" : strip.volume.formatted(.percent.precision(.fractionLength(0))))
                                }
                            }
                            EditorHelp("Section changes recall the layer mix and leave the guitar fader alone. Panic turns Bloom off.")
                        }.editorPanel()
                    }
                    VStack(alignment: .leading, spacing: 12) {
                        PanelTitle("Footswitches")
                        EditorHelp("Tap Learn, then press a momentary MIDI switch. Use notes or a CC that sends 127 on press and 0 on release. These mappings apply to guitar sets on this device.")
                        ForEach(MIDIEngine.GuitarAction.allCases, id: \.self) { action in
                            Divider()
                            mapping(action)
                        }
                        if let notice { EditorHelp(notice, color: ThemeColors.editor.danger) }
                    }.editorPanel()
                }.padding(20)
            }
        }
        .panelFont(.body)
        .foregroundStyle(ThemeColors.editor.ink)
        .background(ThemeColors.setup.windowBackground)
        .preferredColorScheme(ThemeColors.setup.scheme)
        .onDisappear { if learning != nil { midi.cancelControlBindingLearn() } }
    }

    private func mapping(_ action: MIDIEngine.GuitarAction) -> some View {
        let input = midi.guitarInputs[action.rawValue]
        return HStack {
            VStack(alignment: .leading) {
                Text(action.name).panelFont(.body.weight(.medium))
                if learning == action {
                    EditorHelp("Press a switch…")
                } else if let input {
                    EditorHelp([input.sourceName, input.displayName].compactMap { $0 }.joined(separator: " · "))
                }
            }
            Spacer(minLength: 0)
            if input != nil && learning == nil {
                Button {
                    notice = midi.mapGuitarAction(action, input: nil)
                } label: { Image(systemName: "xmark.circle") }
                    .buttonStyle(PanelButtonStyle(.quiet))
                    .accessibilityLabel("Clear " + action.name)
            }
            Button(learning == action ? "Cancel" : "Learn") {
                if learning == action {
                    midi.cancelControlBindingLearn()
                    learning = nil
                } else {
                    notice = nil
                    learning = action
                    midi.startGuitarActionLearn(action) { issue in
                        learning = nil
                        notice = issue
                    }
                }
            }
            .buttonStyle(PanelButtonStyle(learning == action ? .primary : .secondary))
            .disabled(learning != nil && learning != action)
            .accessibilityIdentifier("bloom.learn." + action.rawValue)
        }
    }
}
