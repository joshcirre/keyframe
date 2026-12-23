import SwiftUI

/// Work on a draft. Neither opening an existing preset nor editing its mix calls activateSong.
struct PerformanceSongEditorView: View {
    private enum Page: String, CaseIterable { case song = "Song", chords = "ChordPad", midi = "MIDI", mix = "Mix" }
    private enum Field { case name, song }

    @Environment(\.dismiss) private var dismiss
    @State private var sessionStore = SessionStore.shared
    @State private var midiEngine = MIDIEngine.shared
    @State var song: PerformanceSong
    let isNew: Bool
    let channels: [ChannelConfiguration]

    @State private var page: Page = .song
    @State private var showingDeleteConfirmation = false
    @State private var isLearningTrigger = false
    @State private var editingMessage: ExternalMIDIMessage?
    @State private var editedDefaultName = false
    @FocusState private var focus: Field?

    private var canSave: Bool { !song.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }

    var body: some View {
        VStack(spacing: 0) {
            EditorHeader(title: isNew ? "New preset" : "Edit preset", cancel: { dismiss() },
                         confirmTitle: "Save", canConfirm: canSave, confirm: saveSong)
            EditorTabs(selection: $page, pages: Page.allCases) { $0.rawValue }
            GeometryReader { proxy in
                ScrollView {
                    VStack(alignment: .leading, spacing: 16) {
                        switch page {
                        case .song: songPage(width: proxy.size.width)
                        case .chords: chordPad
                        case .midi: midiPage
                        case .mix: channelStates
                        }
                    }
                    .padding(proxy.size.width < 470 ? 12 : 20)
                    .frame(maxWidth: page == .song ? 1_040 : 740)
                    .frame(maxWidth: .infinity)
                }
                .id(page)
                .scrollDismissesKeyboard(.interactively)
                .scrollBounceBehavior(.basedOnSize)
            }
        }
        .foregroundStyle(ThemeColors.setup.primaryText)
        .background(ThemeColors.setup.windowBackground)
        .tint(ThemeColors.setup.accentInk)
        .preferredColorScheme(ThemeColors.setup.scheme)
        .onChange(of: page) {
            focus = nil
            stopLearning()
        }
        .onDisappear { stopLearning() }
        .alert("Delete preset?", isPresented: $showingDeleteConfirmation) {
            Button("Cancel", role: .cancel) {}
            Button("Delete preset", role: .destructive) {
                sessionStore.deleteSong(song)
                dismiss()
            }
        } message: {
            Text("Delete “\(song.name)” from this session? You can’t undo this.")
        }
        .sheet(item: $editingMessage) { message in
            let adding = !song.externalMIDIMessages.contains { $0.id == message.id }
            ExternalMIDIMessageEditorView(message: message, isNew: adding) { result in
                if adding {
                    song.externalMIDIMessages.append(result)
                } else if let index = song.externalMIDIMessages.firstIndex(where: { $0.id == result.id }) {
                    song.externalMIDIMessages[index] = result
                }
            }
            .presentationSizing(.page)
        }
    }

    // MARK: - Song

    @ViewBuilder
    private func songPage(width: CGFloat) -> some View {
        if width >= 770 {
            HStack(alignment: .top, spacing: 16) {
                VStack(alignment: .leading, spacing: 16) {
                    names
                    tempo
                    deleteButton
                }
                keySection(columns: 6)
            }
        } else {
            names
            keySection(columns: width < 356 ? 4 : 6)
            tempo
            deleteButton
        }
    }

    // Preserve the one-tap default. Typing replaces it immediately, without
    // opening the system text selection UI as the keyboard is sliding in.
    private var suggestsName: Bool { isNew && !editedDefaultName && song.name == "New Preset" }

    private var names: some View {
        VStack(alignment: .leading, spacing: 12) {
            PanelTitle("Preset name")
            TextField(suggestsName ? song.name : "Verse, chorus, bridge…", text: Binding(
                get: { suggestsName ? "" : song.name },
                set: { value in
                    // iPad can write the empty display value back on focus.
                    // Keep the suggested name until the first actual keystroke.
                    guard !suggestsName || !value.isEmpty else { return }
                    editedDefaultName = true
                    song.name = value
                }
            ))
                .focused($focus, equals: .name)
                .submitLabel(.next)
                .onSubmit { focus = .song }
                .accessibilityLabel("Preset name")
                .accessibilityHint(suggestsName ? "Save without typing to keep this name." : "")
                .accessibilityIdentifier("song.name")
                .editorField(focused: focus == .name)
            PanelTitle("Song name")
            TextField("Optional", text: Binding(
                get: { song.songName ?? "" },
                set: { song.songName = $0.isEmpty ? nil : $0 }
            ))
            .focused($focus, equals: .song)
            .submitLabel(.done)
            .onSubmit { focus = nil }
            .accessibilityLabel("Song name")
            .accessibilityIdentifier("song.title")
            .editorField(focused: focus == .song)
        }
        .editorPanel()
    }

    private func keySection(columns: Int) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                PanelTitle("Sounding key")
                Spacer()
                Text(song.musicalKey).panelFont(.headline).foregroundStyle(ThemeColors.setup.accentInk)
                    .accessibilityLabel(song.spokenKey)
            }
            ChoiceGrid(selection: Binding(
                get: { song.rootNote },
                set: { note in
                    song.rootNote = note
                    if !song.transposeEnabled { song.transposeBaseNote = note }
                }
            ), choices: NoteName.allCases.map(\.rawValue), columns: columns, identifier: "song.key", accent: true,
               spokenTitle: { "Sounding key \(NoteName(rawValue: $0)?.spokenName ?? "unknown")" }) {
                NoteName(rawValue: $0)?.musicalName ?? "?"
            }
            ChoiceGrid(selection: $song.scaleType, choices: ScaleType.allCases, columns: 2, identifier: "song.scale") { $0.rawValue }
            Divider()
            TEToggle(label: "Transpose", isOn: Binding(
                get: { song.transposeEnabled },
                set: { enabled in
                    if enabled && !song.transposeEnabled { song.transposeBaseNote = song.rootNote }
                    song.transposeEnabled = enabled
                }
            ))
            .accessibilityIdentifier("song.transpose")
            if song.transposeEnabled {
                PanelTitle("Play in")
                ChoiceGrid(selection: $song.transposeBaseNote, choices: NoteName.allCases.map(\.rawValue),
                           columns: columns, identifier: "song.play",
                           spokenTitle: { "Play in \(NoteName(rawValue: $0)?.spokenName ?? "unknown")" }) {
                    NoteName(rawValue: $0)?.musicalName ?? "?"
                }
                EditorHelp("Play \(song.playedKey) to sound in \(song.musicalKey) (\(song.transposeSemitoneDisplay)).")
            }
            Divider()
            PanelTitle("Scale filter")
            ChoiceGrid(selection: $song.filterMode, choices: FilterMode.allCases, columns: 3, identifier: "song.filter") { $0.rawValue }
            EditorHelp(song.filterMode.description)
        }
        .editorPanel()
    }

    private var tempo: some View {
        VStack(alignment: .leading, spacing: 10) {
            TEToggle(label: "Set tempo", isOn: Binding(
                get: { song.bpm != nil },
                set: { song.bpm = $0 ? 120 : nil }
            ))
            .accessibilityIdentifier("song.tempo")
            if song.bpm != nil {
                let bpm = Binding(get: { song.bpm ?? 120 }, set: { song.bpm = $0 })
                NumberControl(label: "BPM", value: bpm, range: 40...240, identifier: "song.bpm")
                ChoiceGrid(selection: bpm, choices: [80, 100, 120, 140, 160], columns: 5, identifier: "song.tempo") { String($0) }
            } else {
                EditorHelp("This preset will keep the current tempo.")
            }
        }
        .editorPanel()
    }

    @ViewBuilder
    private var deleteButton: some View {
        if !isNew {
            Button { showingDeleteConfirmation = true } label: { Label("Delete preset", systemImage: "trash") }
                .buttonStyle(PanelButtonStyle(.destructive))
                .accessibilityIdentifier("song.delete")
        }
    }

    // MARK: - ChordPad

    private var chordPad: some View {
        VStack(alignment: .leading, spacing: 14) {
            PanelTitle("How chords play")
            ChoiceGrid(selection: $song.chordPadPerformanceMode, choices: ChordPadPerformanceMode.allCases,
                       columns: 3, identifier: "song.chordMode") { $0.rawValue }
            PanelTitle("Notes per chord")
            ChoiceGrid(selection: $song.chordPadNoteCount, choices: ChordPadNoteCount.allCases,
                       columns: 3, identifier: "song.noteCount") { $0.displayName }
            switch song.chordPadPerformanceMode {
            case .hit:
                EditorHelp("All notes in the chord play together.")
            case .strum:
                Divider()
                LabeledContent("Time between notes", value: "\(Int(song.chordPadStrumIntervalMs)) ms")
                    .monospacedDigit()
                Slider(value: $song.chordPadStrumIntervalMs, in: 0...120, step: 2)
                    .frame(minHeight: 44)
                    .accessibilityLabel("Strum interval")
                    .accessibilityValue("\(Int(song.chordPadStrumIntervalMs)) milliseconds")
                    .accessibilityIdentifier("song.strum")
            case .arp:
                Divider()
                PanelTitle("Arpeggio rate")
                ChoiceGrid(selection: $song.chordPadArpRate, choices: ChordPadArpRate.allCases,
                           columns: 3, identifier: "song.rate") { $0.rawValue }
                TEPicker(label: "Pattern", selection: $song.chordPadArpPattern,
                         orderedOptions: ChordPadArpPattern.allCases.map { ($0, $0.rawValue) })
            }
        }
        .editorPanel()
    }

    // MARK: - MIDI

    @ViewBuilder
    private var midiPage: some View {
        if let failure = midiEngine.startupFailure { MIDIStartupWarning(failure: failure) }
        VStack(alignment: .leading, spacing: 8) {
            PanelTitle("Select this preset")
            EditorHelp("Learn a note to switch presets from a keyboard, pad or pedal.")
            triggerSource
            TEPicker(label: "Trigger channel", selection: $song.triggerChannel,
                     orderedOptions: [(nil, "Any channel")] + (1...16).map { (number: Int) in
                         (Optional(number), "Channel \(number)")
                     })
                .onChange(of: song.triggerChannel) { stopLearning() }
            Divider()
            HStack {
                if let note = song.triggerNote {
                    Text("Note \(note)").monospacedDigit()
                    Button {
                        stopLearning()
                        song.triggerNote = nil
                        song.triggerChannel = nil
                    } label: { Image(systemName: "xmark") }
                    .buttonStyle(PanelButtonStyle(.quiet))
                    .accessibilityLabel("Clear trigger note")
                } else {
                    Text("No note assigned").panelFont(.subheadline).foregroundStyle(ThemeColors.setup.secondaryText)
                }
                Spacer(minLength: 0)
                Button(isLearningTrigger ? "Stop" : "Learn note", action: toggleLearning)
                    .buttonStyle(PanelButtonStyle(isLearningTrigger ? .lit : .secondary))
                    .accessibilityIdentifier("song.learn")
                    .disabled(midiEngine.startupFailure != nil)
            }
            if isLearningTrigger { EditorHelp("Play a note on your controller…", color: ThemeColors.setup.accentInk) }
        }
        .editorPanel()

        VStack(alignment: .leading, spacing: 12) {
            PanelTitle("External MIDI")
            EditorHelp("Send these messages in order when you select the preset.")
            if midiEngine.selectedDestinationEndpoint == nil && midiEngine.startupFailure == nil {
                EditorHelp("Choose a destination in Settings → MIDI output to send messages.", color: ThemeColors.setup.accentInk)
            }
            ForEach(Array(song.externalMIDIMessages.enumerated()), id: \.element.id) { index, message in
                Divider()
                HStack(spacing: 8) {
                    Button {
                        stopLearning()
                        editingMessage = message
                    } label: {
                        HStack(spacing: 10) {
                            Text(String(format: "%02d", index + 1)).foregroundStyle(ThemeColors.setup.secondaryText)
                            Text(message.displayDescription).fontWeight(.semibold)
                            Spacer(minLength: 4)
                            Image(systemName: "pencil")
                        }
                        .panelFont(.body.monospacedDigit())
                        .multilineTextAlignment(.leading)
                        .frame(minHeight: 44)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(PressFeedback())
                    .accessibilityLabel("Edit \(message.displayDescription)")
                    .accessibilityIdentifier("song.message.\(index + 1)")
                    Button {
                        song.externalMIDIMessages.removeAll { $0.id == message.id }
                    } label: { Image(systemName: "trash") }
                    .buttonStyle(PanelButtonStyle(.destructive))
                    .accessibilityLabel("Remove \(message.displayDescription)")
                    .accessibilityIdentifier("song.removeMessage.\(index + 1)")
                }
            }
            Button {
                stopLearning()
                editingMessage = ExternalMIDIMessage()
            } label: { Label("Add MIDI message", systemImage: "plus").frame(maxWidth: .infinity) }
            .buttonStyle(PanelButtonStyle())
            .accessibilityIdentifier("song.addMessage")
        }
        .editorPanel()
    }

    private var triggerSource: some View {
        let names = Set(midiEngine.connectedSources.map(\.name))
        var options: [(key: String?, value: String)] = [(nil, "Any source")]
        options += names.sorted().map { ($0, $0) }
        if let source = song.triggerSourceName, !names.contains(source) {
            options.append((source, "\(source) (offline)"))
        }
        return TEPicker(label: "Trigger source", selection: $song.triggerSourceName, orderedOptions: options)
            .onChange(of: song.triggerSourceName) { stopLearning() }
    }

    private func toggleLearning() {
        if isLearningTrigger { stopLearning(); return }
        isLearningTrigger = true
        midiEngine.onNoteLearn = { note, channel, source in
            guard isLearningTrigger,
                  song.triggerSourceName == nil || song.triggerSourceName == source,
                  song.triggerChannel == nil || song.triggerChannel == channel else { return }
            song.triggerNote = note
            song.triggerChannel = channel
            if song.triggerSourceName == nil { song.triggerSourceName = source }
            stopLearning()
        }
        midiEngine.isLearningMode = true
    }

    private func stopLearning() {
        guard isLearningTrigger else { return }
        midiEngine.isLearningMode = false
        midiEngine.onNoteLearn = nil
        isLearningTrigger = false
    }

    // MARK: - Channel mix

    @ViewBuilder
    private var channelStates: some View {
        if channels.isEmpty {
            ContentUnavailableView("No channels", systemImage: "slider.vertical.3",
                                   description: Text("Add a channel in Edit to save its mix in this preset."))
        } else {
            EditorHelp("Turn on the channels this preset should change. The rest keep their live settings.")
            ForEach(Array(channels.enumerated()), id: \.element.id) { index, channel in
                ChannelStateEditor(channel: channel, number: index + 1, state: binding(for: channel))
            }
        }
    }

    private func saveSong() {
        if isNew {
            sessionStore.addSong(song)
        } else {
            sessionStore.updateSong(song)
        }
        dismiss()
    }

    private func binding(for channel: ChannelConfiguration) -> Binding<ChannelPresetState?> {
        Binding(
            get: {
                song.channelStates.first { $0.channelId == channel.id }
            },
            set: { newState in
                if let newState = newState {
                    if let index = song.channelStates.firstIndex(where: { $0.channelId == channel.id }) {
                        song.channelStates[index] = newState
                    } else {
                        song.channelStates.append(newState)
                    }
                } else {
                    song.channelStates.removeAll { $0.channelId == channel.id }
                }
            }
        )
    }
}

private struct ChannelStateEditor: View {
    let channel: ChannelConfiguration
    let number: Int
    @Binding var state: ChannelPresetState?
    @State private var expanded = false

    private var volume: Float { state?.volume ?? channel.volume }
    private var muted: Bool { state?.muted ?? channel.isMuted }
    private var enabled: Binding<Bool> {
        Binding(
            get: { state != nil },
            set: { on in
                state = on ? ChannelPresetState(
                    channelId: channel.id, volume: channel.volume, muted: channel.isMuted,
                    effectBypasses: channel.effects.map(\.isBypassed)
                ) : nil
                expanded = on
            }
        )
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 12) {
                if state == nil {
                    summary.accessibilityElement(children: .combine)
                } else {
                    Button { expanded.toggle() } label: { summary }
                        .buttonStyle(PressFeedback())
                        .accessibilityLabel("\(channel.name) mix")
                        .accessibilityValue(expanded ? "Expanded" : "Collapsed")
                        .accessibilityIdentifier("mix.\(number).expand")
                }
                TEToggle(label: "Recall \(channel.name)", isOn: enabled)
                    .labelsHidden()
                    .accessibilityIdentifier("mix.\(number).recall")
            }

            if expanded && state != nil {
                Divider()
                LabeledContent("Volume", value: "\(Int((volume * 100).rounded()))%")
                    .monospacedDigit()
                TESlider(value: Binding(get: { volume }, set: { state?.volume = $0 }), label: "\(channel.name) volume")
                    .accessibilityIdentifier("mix.\(number).level")
                TEToggle(label: "Mute", isOn: Binding(get: { muted }, set: { state?.muted = $0 }))
                    .accessibilityIdentifier("mix.\(number).mute")
                if !channel.effects.isEmpty {
                    Divider()
                    PanelTitle("Effects")
                    ForEach(Array(channel.effects.enumerated()), id: \.element.id) { index, effect in
                        TEToggle(label: effect.name, isOn: effectEnabled(at: index))
                            .accessibilityIdentifier("mix.\(number).effect.\(index + 1)")
                    }
                }
            }
        }
        .editorPanel()
    }

    private var summary: some View {
        HStack(spacing: 12) {
            Image(systemName: channel.kind == .audioInput ? "waveform" : "pianokeys")
                .foregroundStyle(ThemeColors.setup.accentInk)
            VStack(alignment: .leading, spacing: 3) {
                Text(channel.name).panelFont(.headline)
                if state != nil {
                    Text("\(Int((volume * 100).rounded()))%\(muted ? " · Muted" : "")")
                        .panelFont(.subheadline.monospacedDigit())
                        .foregroundStyle(muted ? ThemeColors.setup.error : ThemeColors.setup.detailText)
                } else {
                    Text("Keep live settings").panelFont(.subheadline).foregroundStyle(ThemeColors.setup.secondaryText)
                }
            }
            Spacer(minLength: 0)
            if state != nil {
                Image(systemName: expanded ? "chevron.up" : "chevron.down")
                    .panelFont(.footnote.bold()).foregroundStyle(ThemeColors.setup.secondaryText)
            }
        }
        .multilineTextAlignment(.leading)
        .frame(minHeight: 44)
        .contentShape(Rectangle())
    }

    /// Only change the field the musician touched. An edited fader must not clear a saved pan.
    private func effectEnabled(at index: Int) -> Binding<Bool> {
        Binding(
            get: { !(state?.effectBypasses?[safe: index] ?? channel.effects[index].isBypassed) },
            set: { on in
                var bypasses = state?.effectBypasses ?? channel.effects.map(\.isBypassed)
                while bypasses.count <= index { bypasses.append(false) }
                bypasses[index] = !on
                state?.effectBypasses = bypasses
            }
        )
    }
}

#Preview { PerformanceSongEditorView(song: PerformanceSong(name: "Test"), isNew: true, channels: []) }
