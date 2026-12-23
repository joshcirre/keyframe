import AVFAudio
import SwiftUI

/// The acoustic path stays open while the player brings the arrangement in
/// or out. Never arm on session load, after panic, or after stopping audio.
struct BloomStageBar: View {
    @State private var audio = AudioEngine.shared
    @State private var store = SessionStore.shared
    @State private var setup = false
    private var bloom: BloomRouter { audio.bloom }
    private var session: Session { store.currentSession }
    private var position: Int { session.songs.firstIndex { $0.id == session.activeSongId } ?? 0 }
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
        if bloom.issue != nil { return "Check Bloom" }
        return audio.canArmBloom ? nil : "Check guitar input"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 7) {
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

                ViewThatFits(in: .horizontal) {
                    if let unavailable {
                        Text(unavailable).accessibilityIdentifier("bloom.unavailable")
                    } else {
                        Text(active.isEmpty ? "Dry guitar" : (bloom.isEnabled ? "" : "Ready  ·  ") + active.joined(separator: "  ·  "))
                        Text("\(active.count) parts")
                    }
                    Color.clear.frame(width: 0)
                }
                .panelFont(.footnote.weight(.medium))
                .foregroundStyle(ThemeColors.stage.secondaryText)
                .lineLimit(1)
                .layoutPriority(-1)
                Spacer(minLength: 0)
                Button { setup = true } label: { Image(systemName: "slider.horizontal.3") }
                    .buttonStyle(PanelButtonStyle(.live))
                    .accessibilityLabel("Bloom parts and footswitches")
                    .accessibilityIdentifier("bloom.controls")
                step(.previous, disabled: position == 0)
                step(.next, disabled: position + 1 >= session.songs.count)
            }
            .dynamicTypeSize(...DynamicTypeSize.xLarge)
            if let issue = bloom.issue ?? bloom.warning {
                Label(issue, systemImage: "exclamationmark.triangle")
                    .panelFont(.footnote)
                    .foregroundStyle(ThemeColors.stage.primaryText)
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
