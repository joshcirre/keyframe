import CoreMIDI
import SwiftUI

private enum SettingsPage: String, CaseIterable, Identifiable {
    case session = "Session"
    case mac = "Mac setlists"
    case audio = "Audio"
    case midi = "MIDI input"
    case output = "MIDI output"
    case chords = "Scale & ChordPad"
    case expression = "Expression"
    case plugins = "Plugins"
    case screen = "Screen"
    case appearance = "Appearance"
    case about = "About"

    var id: Self { self }

    var icon: String {
        switch self {
        case .session: "folder"
        case .mac: "laptopcomputer.and.ipad"
        case .audio: "speaker.wave.2"
        case .midi: "pianokeys"
        case .output: "arrow.up.right.square"
        case .chords: "music.quarternote.3"
        case .expression: "slider.vertical.3"
        case .plugins: "puzzlepiece.extension"
        case .screen: "rotate.right"
        case .appearance: "paintpalette"
        case .about: "info.circle"
        }
    }
}

struct PerformanceSettingsView: View {
    private enum LearnTarget: Equatable { case panic, axis(Int) }
    private enum OutputChoice: Hashable { case none, offline, port(MIDIEndpointRef) }

    @Environment(\.dismiss) private var dismiss
    @State private var audioEngine = AudioEngine.shared
    @State private var midiEngine = MIDIEngine.shared
    @State private var sessionStore = SessionStore.shared
    @State private var pluginManager = AUv3HostManager.shared
    @State private var orientationManager = OrientationManager.shared
    @Environment(\.dynamicTypeSize) private var textSize
    @ScaledMetric(relativeTo: .subheadline) private var sidebarWidth: CGFloat = 218
    @State private var selected: SettingsPage?
    @State private var learning: LearnTarget?
    @State private var showingSaveAs = false
    @State private var showingResetChannelsConfirmation = false
    @State private var showingResetPresetsConfirmation = false
    @State private var showingChordMap = false
    @State private var showingBluetoothMIDI = false
    @State private var showingSessionList = false
    @State private var showingAcousticSetup = false
    @State private var createdAcousticSession: String?
    @State private var toast: Notice?
    @State private var pendingConfirmation: UUID?
    @State private var selectedAxis = 1
    @State private var axisToRemove: ExpressionAxisMapping?

    private struct Notice: Identifiable {
        var id = UUID()
        var text: String
    }

    var body: some View {
        GeometryReader { proxy in
            // Keep long page names intact at accessibility sizes. Give the list
            // its own page when that would leave too little room for the editor.
            let sidebar = min(sidebarWidth, 440)
            let showIcons = proxy.size.width >= 440 || textSize < .accessibility3
            let wide = proxy.size.width >= max(690, sidebar + 470)
            VStack(spacing: 0) {
                if wide || selected == nil {
                    EditorHeader(title: "Settings") { dismiss() }
                } else {
                    EditorHeader(title: selected?.rawValue ?? "Settings", back: { selected = nil }) { dismiss() }
                }
                HStack(spacing: 0) {
                    if wide || selected == nil {
                        navigation(wide: wide, showIcons: showIcons)
                            .frame(width: wide ? sidebar : nil)
                        if wide { Divider() }
                    }
                    if wide || selected != nil {
                        detail(selected ?? .session)
                    }
                }
            }
        }
        .overlay(alignment: .bottom) {
            if let toast {
                Text(toast.text)
                    .panelFont(.subheadline.weight(.semibold))
                    .multilineTextAlignment(.center)
                    .foregroundStyle(ThemeColors.stage.primaryText)
                    .padding(.vertical, 12)
                    .padding(.horizontal, 18)
                    .background(ThemeColors.stage.sectionBackground, in: .rect(cornerRadius: ThemeStyle.radius(12)))
                    .padding(16)
                    .allowsHitTesting(false)
                    .task(id: toast.id) {
                        UIAccessibility.post(notification: .announcement, argument: toast.text)
                        try? await Task.sleep(for: .seconds(2))
                        if !Task.isCancelled { self.toast = nil }
                    }
            }
        }
        .background(ThemeColors.setup.windowBackground.ignoresSafeArea())
        .foregroundStyle(ThemeColors.setup.primaryText)
        .tint(ThemeColors.setup.accentInk)
        .preferredColorScheme(ThemeColors.setup.scheme)
        .onChange(of: selected) { stopLearning() }
        .onChange(of: selectedAxis) { stopLearning() }
        .onDisappear {
            pendingConfirmation = nil
            stopLearning()
        }
        .sheet(isPresented: $showingSaveAs) {
            SaveSessionSheet { name in
                sessionStore.saveSessionAs(name)
                confirmAfterSaving("Saved as “\(name)”")
            }
            .presentationDetents([.medium, .large])
        }
        .sheet(isPresented: $showingSessionList) {
            SessionListView { session in
                showingSessionList = false
                loadSession(session)
            }
        }
        .sheet(isPresented: $showingAcousticSetup) {
            AcousticSetupView(destination: .savedSessions { name in
                createdAcousticSession = name
                UIAccessibility.post(notification: .announcement, argument: "Saved \(name)")
            })
        }
        .sheet(isPresented: $showingChordMap) { ChordMapView().presentationSizing(.page) }
        .sheet(isPresented: $showingBluetoothMIDI) { BluetoothMIDIView() }
        .alert("Reset channels?", isPresented: $showingResetChannelsConfirmation) {
            Button("Cancel", role: .cancel) {}
            Button("Reset channels", role: .destructive) { resetChannels() }
        } message: {
            Text("This removes all channels and their instruments from the open session. You can’t undo this.")
        }
        .alert("Reset presets?", isPresented: $showingResetPresetsConfirmation) {
            Button("Cancel", role: .cancel) {}
            Button("Reset presets", role: .destructive) { resetPresets() }
        } message: {
            Text("This replaces every preset in the open session with one default preset. You can’t undo this.")
        }
        .alert("Remove expression axis?", isPresented: .init(
            get: { axisToRemove != nil }, set: { if !$0 { axisToRemove = nil } }
        ), presenting: axisToRemove) { axis in
            Button("Cancel", role: .cancel) {}
            Button("Remove", role: .destructive) {
                stopLearning()
                midiEngine.removeExpressionAxis(id: axis.id)
                selectedAxis = min(selectedAxis, midiEngine.expressionAxes.count + 4)
            }
        } message: { _ in Text("This removes the mapping for axis \(selectedAxis).") }
    }

    private func navigation(wide: Bool, showIcons: Bool) -> some View {
        ScrollView {
            VStack(spacing: 4) {
                ForEach(SettingsPage.allCases) { page in
                    let active = wide && (selected ?? .session) == page
                    if [.audio, .plugins].contains(page) { Divider().padding(.vertical, 6) }
                    Button {
                        selected = page
                    } label: {
                        HStack(spacing: showIcons ? 10 : 6) {
                            if showIcons {
                                Image(systemName: page.icon)
                                    .panelFont(.system(size: 17, weight: .medium))
                                    .frame(width: 26)
                                    .foregroundStyle(active ? ThemeColors.setup.accentInk : ThemeColors.setup.detailText)
                            }
                            Text(page.rawValue).panelFont(.subheadline.weight(.semibold))
                            Spacer(minLength: 0)
                            if !wide {
                                Image(systemName: "chevron.right")
                                    .panelFont(.footnote)
                                    .dynamicTypeSize(...DynamicTypeSize.xxxLarge)
                                    .foregroundStyle(ThemeColors.setup.secondaryText)
                            }
                        }
                        .padding(.horizontal, showIcons ? 12 : 6)
                        .padding(.vertical, 8)
                        .frame(minHeight: wide ? 46 : 52)
                        .background(active ? ThemeColors.setup.windowBackground : Color.clear, in: .rect(cornerRadius: ThemeStyle.radius(10)))
                        .multilineTextAlignment(.leading)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(PressFeedback())
                    .accessibilityLabel(page.rawValue)
                    .accessibilityAddTraits(active ? .isSelected : [])
                    .accessibilityIdentifier("settings.\(page.rawValue)")
                }
            }
            .padding(10)
        }
        .scrollBounceBehavior(.basedOnSize)
        .background(ThemeColors.setup.sectionBackground)
    }

    private func detail(_ page: SettingsPage) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                switch page {
                case .session: sessionSection
                case .mac: MacSyncSection(onOpen: loadSession)
                case .audio: audioSection
                case .midi: midiSection
                case .output: midiOutputSection
                case .chords: scaleFilterSection
                case .expression: expressionSection
                case .plugins: pluginsSection
                case .screen: screenSection
                case .appearance: AppearanceOptions()
                case .about: aboutSection
                }
            }
            .padding(16)
            .frame(maxWidth: 740)
            .frame(maxWidth: .infinity)
        }
        .scrollBounceBehavior(.basedOnSize)
        .id(page)
    }

    // MARK: - Sessions

    @ViewBuilder
    private var sessionSection: some View {
        VStack(alignment: .leading, spacing: 14) {
            PanelTitle("Open session")
            Text(sessionStore.currentSession.name)
                .panelFont(.title2.bold())
                .fixedSize(horizontal: false, vertical: true)
            EditorHelp(sessionStore.currentSession.contentsSummary)
            if sessionStore.currentSaveFailed {
                VStack(alignment: .leading, spacing: 4) {
                    Label("Couldn’t save changes", systemImage: "exclamationmark.triangle")
                        .panelFont(.subheadline.bold())
                        .foregroundStyle(ThemeColors.editor.danger)
                    EditorHelp("Keep this session open. Check the storage on your device, then tap Save again.")
                }
                .accessibilityElement(children: .combine)
                .accessibilityIdentifier("session.unsaved")
            }
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 8) { saveActions }
                VStack(alignment: .leading, spacing: 8) { saveActions }
            }
        }
        .editorPanel()

        VStack(alignment: .leading, spacing: 12) {
            PanelTitle("Saved sessions")
            if sessionStore.savedSessions.isEmpty {
                EditorHelp("Use Save as to keep a named copy of the current session.")
            } else {
                Button { showingSessionList = true } label: {
                    HStack {
                        Label("Load session", systemImage: "folder")
                        Spacer()
                        Text("\(sessionStore.savedSessions.count)").monospacedDigit()
                        Image(systemName: "chevron.right")
                    }
                }
                .buttonStyle(PanelButtonStyle())
                .accessibilityIdentifier("session.load")
            }
            Button { showingAcousticSetup = true } label: {
                Label("New acoustic session", systemImage: "guitars")
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(PanelButtonStyle())
            .accessibilityIdentifier("session.acoustic")
            if let name = createdAcousticSession, sessionStore.savedSessions.contains(where: { $0.name == name }) {
                EditorHelp("Saved “\(name)”. Your open session is unchanged. Save your edits and stop audio before loading it.")
                    .accessibilityIdentifier("session.acousticSaved")
            }
        }
        .editorPanel()

        VStack(alignment: .leading, spacing: 12) {
            PanelTitle("Reset")
            EditorHelp("Only the open session changes. Save a copy first if you want to keep this setup.")
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 8) { resetActions }
                VStack(alignment: .leading, spacing: 8) { resetActions }
            }
        }
        .editorPanel()
    }

    @ViewBuilder
    private var saveActions: some View {
        Button("Save") {
            if sessionStore.updateSavedSession() { confirmAfterSaving("Session saved") }
            else { showingSaveAs = true }
        }
        .buttonStyle(PanelButtonStyle(.primary))
        .accessibilityIdentifier("session.save")
        Button("Save as…") { showingSaveAs = true }
            .buttonStyle(PanelButtonStyle())
            .accessibilityIdentifier("session.saveAs")
    }

    @ViewBuilder
    private var resetActions: some View {
        Button("Reset channels") { showingResetChannelsConfirmation = true }
            .buttonStyle(PanelButtonStyle(.destructive))
            .accessibilityIdentifier("session.resetChannels")
        Button("Reset presets") { showingResetPresetsConfirmation = true }
            .buttonStyle(PanelButtonStyle(.destructive))
            .accessibilityIdentifier("session.resetPresets")
    }


    // MARK: - Audio and MIDI

    @ViewBuilder
    private var audioSection: some View {
        VStack(alignment: .leading, spacing: 16) {
            PanelTitle("Audio engine")
            LabeledContent("Status") {
                Label(audioEngine.status.displayName, systemImage: audioEngine.isRunning ? "speaker.wave.2" : "speaker.slash")
                    .foregroundStyle(audioEngine.isRunning ? ThemeColors.setup.success : ThemeColors.setup.error)
            }
            if case .failed(let reason) = audioEngine.status {
                EditorHelp(reason, color: ThemeColors.setup.error)
            } else if case .outputLost(let name) = audioEngine.status {
                EditorHelp("Reconnect \(name) or return to the mixer to resume on \(audioEngine.currentOutputName).", color: ThemeColors.setup.error)
            }
            if let warning = audioEngine.liveInputWarning {
                EditorHelp(warning.detail, color: ThemeColors.setup.accentInk)
                    .accessibilityIdentifier("settings.inputWarning")
            }
            LabeledContent("Channels", value: "\(audioEngine.channelStrips.count)")
            if audioEngine.channelStrips.contains(where: { $0.kind == .audioInput }) {
                LabeledContent("Input", value: audioEngine.currentInputName)
            }
            LabeledContent("Output", value: audioEngine.currentOutputName)
            if audioEngine.isRunning, let io = audioEngine.ioFormat {
                LabeledContent("Sample rate", value: "\(io.sampleRate.formatted(.number.precision(.fractionLength(0)))) Hz")
                let duration = (io.bufferDuration * 1_000).formatted(.number.precision(.fractionLength(1)))
                LabeledContent("I/O buffer", value: "\(io.frames) frames · \(duration) ms")
                    .accessibilityIdentifier("audio.buffer")
            }
            Divider()
            LabeledContent("Master volume", value: "\(Int((audioEngine.masterVolume * 100).rounded()))%")
                .monospacedDigit()
            TESlider(value: $audioEngine.masterVolume, label: "Master volume")
                .accessibilityIdentifier("audio.master")
        }
        .editorPanel()
        if audioEngine.channelStrips.contains(where: { $0.kind == .audioInput }) {
            VStack(alignment: .leading, spacing: 12) {
                PanelTitle("Input monitoring")
                TEToggle(label: "Short buffer", isOn: Binding(
                    get: { audioEngine.inputBuffer == .short },
                    set: { audioEngine.setInputBuffer($0 ? .short : .standard) }
                ))
                .disabled(!audioEngine.canChangeInputSetup)
                .accessibilityIdentifier("audio.shortBuffer")
                EditorHelp("Requests 5 ms instead of 10 ms. Your interface sets the actual buffer. Turn this off if you hear clicks or dropouts.")
                if !audioEngine.canChangeInputSetup {
                    EditorHelp("Use the power button in Edit to stop audio before changing this.")
                }
            }
            .editorPanel()
        }
    }

    @ViewBuilder
    private var midiSection: some View {
        if let failure = midiEngine.startupFailure {
            MIDIStartupWarning(failure: failure)
        } else {
            VStack(alignment: .leading, spacing: 12) {
                PanelTitle("MIDI sources")
                if midiEngine.connectedSources.isEmpty {
                    EditorHelp("No MIDI sources connected. Connect a controller or pair a Bluetooth device under MIDI output.")
                }
                ForEach(midiEngine.connectedSources) { source in
                    Label(source.name, systemImage: "pianokeys")
                        .foregroundStyle(ThemeColors.setup.primaryText, ThemeColors.setup.success)
                }
                if let last = midiEngine.lastReceivedMessage {
                    Divider()
                    LabeledContent("Last message", value: last)
                        .panelFont(.subheadline.monospacedDigit())
                }
            }
            .editorPanel()
        }

        VStack(alignment: .leading, spacing: 12) {
            PanelTitle("Stuck notes")
            EditorHelp("Panic releases all notes. You can also assign a MIDI controller to it.")
            Button {
                midiEngine.panicAllNotesOff()
                showToast("All notes off")
            } label: {
                Label("Panic", systemImage: "speaker.slash.fill").frame(maxWidth: .infinity)
            }
            .buttonStyle(PanelButtonStyle(.panic))
            .accessibilityIdentifier("settings.panic")
            Divider()
            if let cc = midiEngine.panicCC {
                HStack {
                    Text("CC \(cc)").panelFont(.body.monospacedDigit())
                    Spacer()
                    Button("Clear") {
                        stopLearning()
                        midiEngine.panicCC = nil
                        midiEngine.panicCCSourceName = nil
                        showToast("Panic mapping cleared")
                    }
                    .buttonStyle(PanelButtonStyle(.secondary))
                }
            }
            learnButton(.panic) { cc, channel, source in
                midiEngine.panicCC = cc
                midiEngine.panicCCChannel = channel
                midiEngine.panicCCSourceName = source
            }
        }
        .editorPanel()
    }

    private var destinationPicker: some View {
        var options: [(key: OutputChoice, value: String)] = [(.none, "None")]
        if let name = midiEngine.offlineDestinationName {
            options.append((.offline, "\(name) (offline)"))
        }
        options += midiEngine.availableDestinations.map { (.port($0.endpoint), $0.name) }
        let selection = Binding<OutputChoice>(
            get: {
                if let port = midiEngine.selectedDestinationEndpoint { return .port(port) }
                return midiEngine.offlineDestinationName == nil ? .none : .offline
            },
            set: { choice in
                switch choice {
                case .none: midiEngine.selectedDestinationEndpoint = nil
                case .offline: break
                case .port(let port):
                    guard midiEngine.availableDestinations.contains(where: { $0.endpoint == port }) else { return }
                    midiEngine.selectedDestinationEndpoint = port
                }
            }
        )
        return TEPicker(label: "Send to", selection: selection, orderedOptions: options)
    }

    @ViewBuilder
    private var midiOutputSection: some View {
        if let failure = midiEngine.startupFailure { MIDIStartupWarning(failure: failure) }
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                PanelTitle("MIDI destination")
                Spacer()
                Button { midiEngine.refreshDestinations() } label: {
                    Label("Scan", systemImage: "arrow.clockwise")
                }
                .buttonStyle(PanelButtonStyle())
                .accessibilityLabel("Scan MIDI destinations")
                .accessibilityIdentifier("output.scan")
                .disabled(midiEngine.startupFailure != nil)
            }
            destinationPicker
            if midiEngine.selectedDestinationEndpoint != nil {
                TEPicker(label: "Output channel", selection: $midiEngine.externalMIDIChannel,
                         orderedOptions: (1...16).map { ($0, "Channel \($0)") })
                Divider()
                TEToggle(label: "Tempo sync", isOn: $midiEngine.isExternalTempoSyncEnabled)
                EditorHelp("Sends tap tempo when you choose a preset with a BPM. Helix uses CC 64 by default.")
                if midiEngine.isExternalTempoSyncEnabled {
                    TEPicker(label: "Tap tempo CC", selection: $midiEngine.tapTempoCC,
                             orderedOptions: [64, 1, 10, 20, 30, 40, 50, 60, 70, 80, 90, 100, 110, 120].map {
                                ($0, $0 == 64 ? "CC 64 (Helix)" : "CC \($0)")
                             })
                }
            } else if midiEngine.offlineDestinationName != nil && midiEngine.startupFailure == nil {
                EditorHelp("Output is paused. Reconnect the saved device and scan again, or choose another destination.",
                           color: ThemeColors.setup.accentInk)
            } else if midiEngine.startupFailure == nil {
                EditorHelp(midiEngine.availableDestinations.isEmpty
                           ? "No destinations found. Connect a device below and scan again."
                           : "Select a destination to set the output channel and tempo sync.")
            }
        }
        .editorPanel()
        VStack(alignment: .leading, spacing: 10) {
            PanelTitle("Wireless MIDI")
            TEToggle(label: "Network session", isOn: $midiEngine.isNetworkSessionEnabled)
            EditorHelp("Allow devices on the same Wi-Fi network to send MIDI to this device.")
            if midiEngine.isNetworkSessionEnabled {
                LabeledContent("Session", value: midiEngine.networkSessionName)
            }
            Divider()
            Button { showingBluetoothMIDI = true } label: {
                Label("Pair Bluetooth device", systemImage: "antenna.radiowaves.left.and.right")
            }
            .buttonStyle(PanelButtonStyle())
            .accessibilityIdentifier("output.bluetooth")
        }
        .editorPanel()
    }

    @ViewBuilder
    private var scaleFilterSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            PanelTitle("Scale")
            TEToggle(label: "Scale filter", isOn: $midiEngine.isScaleFilterEnabled)
                .accessibilityIdentifier("settings.scaleFilter")
            if midiEngine.isScaleFilterEnabled {
                let played = NoteName(rawValue: midiEngine.currentRootNote)?.musicalName ?? "C"
                let scale = midiEngine.currentScaleType.rawValue
                if midiEngine.currentTransposeSemitones != 0 {
                    let sounding = NoteName(rawValue: midiEngine.currentChordRootNote)?.musicalName ?? "C"
                    LabeledContent("Play in", value: "\(played) \(scale)")
                    LabeledContent("Sounding key", value: "\(sounding) \(scale)")
                } else {
                    LabeledContent("Current key", value: "\(played) \(scale)")
                }
            }
        }
        .editorPanel()
        VStack(alignment: .leading, spacing: 10) {
            PanelTitle("ChordPad")
            midiSource("ChordPad source", selection: $midiEngine.chordPadSourceName)
            if midiEngine.chordPadSourceName != nil {
                EditorHelp("This source sends notes only to ChordPad and single note targets. Choose targets on each instrument’s MIDI tab.")
                let channels = [(0, "Any channel")] + (1...16).map { ($0, "Channel \($0)") }
                TEPicker(label: "Chord channel", selection: $midiEngine.chordZoneChannel, orderedOptions: channels)
                TEPicker(label: "Single note channel", selection: $midiEngine.singleNoteZoneChannel, orderedOptions: channels)
                Button { showingChordMap = true } label: {
                    Label("Edit chord map", systemImage: "pianokeys").frame(maxWidth: .infinity)
                }
                .buttonStyle(PanelButtonStyle(.primary))
                .accessibilityIdentifier("settings.map")
            } else {
                EditorHelp("Select a source to map chord triggers and single notes.")
            }
        }
        .editorPanel()
    }

    /// Show saved offline sources by name so that disconnecting a cable doesn't read as “None”.
    private func midiSource(_ label: String, selection: Binding<String?>, fallback: String = "None") -> some View {
        let names = Set(midiEngine.connectedSources.map(\.name))
        var choices: [(key: String?, value: String)] = [(nil, fallback)]
        choices += names.sorted().map { ($0, $0) }
        if let saved = selection.wrappedValue, !names.contains(saved) {
            choices.append((saved, "\(saved) (offline)"))
        }
        let current = choices.first { $0.key == selection.wrappedValue }?.value ?? fallback
        return TEPicker(label: label, selection: selection, options: choices, displayValue: current,
                        valueColor: selection.wrappedValue.map { names.contains($0) ? ThemeColors.setup.primaryText : ThemeColors.setup.accentInk } ?? ThemeColors.setup.secondaryText)
    }

    @ViewBuilder
    private func learnButton(_ target: LearnTarget, apply: @escaping (Int, Int, String?) -> Void) -> some View {
        let listening = learning == target
        Button(listening ? "Stop listening" : "Learn MIDI CC") {
            stopLearning()
            guard !listening else { return }
            learning = target
            midiEngine.isCCLearningMode = true
            midiEngine.onCCLearn = { cc, channel, source in
                guard learning == target else { return }
                apply(cc, channel, source)
                stopLearning()
                showToast("Learned CC \(cc) on channel \(channel)")
            }
        }
        .buttonStyle(PanelButtonStyle(listening ? .lit : .secondary))
        .accessibilityIdentifier("settings.learn")
        .disabled(midiEngine.startupFailure != nil)
        if listening { EditorHelp("Move a MIDI control…", color: ThemeColors.setup.accentInk) }
    }

    private func stopLearning() {
        guard learning != nil else { return }
        midiEngine.onCCLearn = nil
        midiEngine.isCCLearningMode = false
        learning = nil
    }


    // MARK: - Expression

    @ViewBuilder
    private var expressionSection: some View {
        if let failure = midiEngine.startupFailure { MIDIStartupWarning(failure: failure) }
        VStack(alignment: .leading, spacing: 10) {
            PanelTitle("Global expression")
            midiSource("Expression source", selection: $midiEngine.globalExpressionSourceName)
                .onChange(of: midiEngine.globalExpressionSourceName) { stopLearning() }
            if midiEngine.globalExpressionSourceName != nil {
                TEToggle(label: "Apply axes 1–4 to chord sounds", isOn: $midiEngine.legacyExpressionAffectChordTargets)
            } else {
                EditorHelp("Select a controller to set up expression axes.")
            }
        }
        .editorPanel()
        if midiEngine.globalExpressionSourceName != nil {
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    PanelTitle("Expression axes")
                    Spacer()
                    if midiEngine.expressionAxes.count < midiEngine.maxExpressionAxes {
                        Button {
                            midiEngine.addExpressionAxis()
                            selectedAxis = 4 + midiEngine.expressionAxes.count
                        } label: { Label("Add axis", systemImage: "plus") }
                        .buttonStyle(PanelButtonStyle())
                        .accessibilityIdentifier("expression.add")
                    }
                }
                EditorTabs(selection: $selectedAxis, pages: Array(1...(midiEngine.expressionAxes.count + 4))) { "\($0)" }
                    .accessibilityLabel("Expression axes")
                PanelTitle("Axis \(selectedAxis)")
                switch selectedAxis {
                case 1:
                    axisInput(enabled: $midiEngine.globalExpressionEnabled, cc: $midiEngine.globalExpressionInputCC,
                              channel: $midiEngine.globalExpressionInputChannel)
                    ccPicker("Output CC", selection: $midiEngine.globalExpressionOutputCC)
                    ramp($midiEngine.globalExpressionRampTime)
                case 2:
                    axisInput(enabled: $midiEngine.globalExpression2Enabled, cc: $midiEngine.globalExpression2InputCC,
                              channel: $midiEngine.globalExpression2InputChannel)
                    ccPicker("Output CC", selection: $midiEngine.globalExpression2OutputCC)
                    TEToggle(label: "Invert (127 to 0)", isOn: $midiEngine.globalExpression2Invert)
                    ramp($midiEngine.globalExpression2RampTime)
                case 3:
                    axisInput(enabled: $midiEngine.globalExpression3Enabled, cc: $midiEngine.globalExpression3InputCC,
                              channel: $midiEngine.globalExpression3InputChannel)
                    pitchOutput(bend: $midiEngine.globalExpression3OutputPitchBend,
                                down: $midiEngine.globalExpression3PitchBendDown,
                                output: $midiEngine.globalExpression3OutputCC, scale: $midiEngine.globalExpression3Scale)
                case 4:
                    axisInput(enabled: $midiEngine.globalExpression4Enabled, cc: $midiEngine.globalExpression4InputCC,
                              channel: $midiEngine.globalExpression4InputChannel)
                    pitchOutput(bend: $midiEngine.globalExpression4OutputPitchBend,
                                down: $midiEngine.globalExpression4PitchBendDown,
                                output: $midiEngine.globalExpression4OutputCC, scale: $midiEngine.globalExpression4Scale)
                default:
                    if let axis = midiEngine.expressionAxes[safe: selectedAxis - 5] { additionalAxis(axis) }
                }
            }
            .editorPanel()
        }
    }

    @ViewBuilder
    private func axisInput(enabled: Binding<Bool>, cc: Binding<Int>, channel: Binding<Int>) -> some View {
        TEToggle(label: "Enabled", isOn: enabled)
        HStack {
            ccPicker("Input CC", selection: cc)
            learnButton(.axis(selectedAxis)) { number, input, source in
                cc.wrappedValue = number
                channel.wrappedValue = input
                if midiEngine.globalExpressionSourceName == nil, let source {
                    midiEngine.globalExpressionSourceName = source
                }
            }
        }
    }

    @ViewBuilder
    private func pitchOutput(bend: Binding<Bool>, down: Binding<Bool>, output: Binding<Int>, scale: Binding<Double>) -> some View {
        TEToggle(label: "Output as pitch bend", isOn: bend)
            .accessibilityIdentifier("expression.pitch")
        if bend.wrappedValue {
            TEToggle(label: "Bend down (vibrato)", isOn: down)
        } else {
            ccPicker("Output CC", selection: output)
        }
        let label = bend.wrappedValue ? "Bend range" : "Scale"
        LabeledContent(label, value: scale.wrappedValue.formatted(.percent.precision(.fractionLength(0))))
            .monospacedDigit()
        Slider(value: scale, in: 0.05...1, step: 0.05)
            .accessibilityLabel(label)
            .frame(minHeight: 44)
    }

    @ViewBuilder
    private func ramp(_ value: Binding<Double>) -> some View {
        LabeledContent("Ramp time", value: String(format: "%.1f s", value.wrappedValue))
            .monospacedDigit()
        Slider(value: value, in: 0...2, step: 0.1)
            .accessibilityLabel("Ramp time")
            .accessibilityValue(String(format: "%.1f seconds", value.wrappedValue))
            .frame(minHeight: 44)
    }

    private func ccPicker(_ label: String, selection: Binding<Int>) -> some View {
        let options = [(1, "CC 1 · Modulation"), (2, "CC 2 · Breath"), (7, "CC 7 · Volume"),
                       (11, "CC 11 · Expression"), (64, "CC 64 · Sustain"), (74, "CC 74 · Filter")]
        let current = options.first { $0.0 == selection.wrappedValue }?.1 ?? "CC \(selection.wrappedValue)"
        return TEPicker(label: label, selection: selection, options: options, displayValue: current)
    }

    @ViewBuilder
    private func additionalAxis(_ axis: ExpressionAxisMapping) -> some View {
        // Resolve the live axis by ID on every read and write. Removing another row can move it.
        let binding = Binding(
            get: { midiEngine.expressionAxes.first { $0.id == axis.id } ?? axis },
            set: { midiEngine.updateExpressionAxis($0) }
        )
        TEToggle(label: "Enabled", isOn: binding.enabled)
        midiSource("Source", selection: binding.sourceName, fallback: "Global source")
        HStack {
            ccPicker("Input CC", selection: binding.inputCC)
            learnButton(.axis(selectedAxis)) { number, channel, source in
                var updated = binding.wrappedValue
                updated.inputCC = number
                updated.inputChannel = channel
                if let source { updated.sourceName = source }
                binding.wrappedValue = updated
            }
        }
        pitchOutput(bend: binding.outputAsPitchBend, down: binding.pitchBendDown,
                    output: binding.outputCC, scale: binding.scale)
        TEToggle(label: "Apply to chord sounds", isOn: binding.affectChordTargets)
        Button { axisToRemove = axis } label: { Label("Remove axis", systemImage: "trash") }
            .buttonStyle(PanelButtonStyle(.destructive))
            .accessibilityIdentifier("expression.remove")
    }

    // MARK: - Device

    private var pluginsSection: some View {
        VStack(alignment: .leading, spacing: 16) {
            PanelTitle("Installed plugins")
            LabeledContent("Instruments", value: "\(pluginManager.availableInstruments.count)")
            LabeledContent("Effects", value: "\(pluginManager.availableEffects.count)")
            Divider()
            EditorHelp("If an AUv3 plugin is missing, open its app once, then scan again.")
            Button { pluginManager.scanForPlugins() } label: {
                Label(pluginManager.isScanning ? "Scanning…" : "Rescan plugins", systemImage: "arrow.clockwise")
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(PanelButtonStyle())
            .accessibilityIdentifier("plugins.rescan")
            .disabled(pluginManager.isScanning)
        }
        .editorPanel()
    }

    private var screenSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            PanelTitle("Screen orientation")
            TEToggle(label: "Lock orientation", isOn: $orientationManager.isOrientationLocked)
                .accessibilityIdentifier("settings.orientation")
            if orientationManager.isOrientationLocked {
                ForEach(LockedOrientation.allCases, id: \.self) { orientation in
                    let chosen = orientation == orientationManager.lockedOrientation
                    Button { orientationManager.lockedOrientation = orientation } label: {
                        HStack {
                            Label(orientation.rawValue, systemImage: orientation.icon)
                            Spacer()
                            if chosen { Image(systemName: "checkmark") }
                        }
                    }
                    .buttonStyle(PanelButtonStyle(chosen ? .primary : .secondary))
                    .accessibilityAddTraits(chosen ? .isSelected : [])
                    .accessibilityIdentifier("screen.\(orientation.rawValue)")
                }
                if orientationManager.lockUnavailable {
                    EditorHelp("Your preference is saved. This window can’t rotate right now. Try opening Keyframe full screen.", color: ThemeColors.setup.accentInk)
                        .accessibilityIdentifier("screen.lockUnavailable")
                }
            } else {
                EditorHelp("The screen follows the device when you rotate it.")
            }
        }
        .editorPanel()
    }

    private var aboutSection: some View {
        VStack(alignment: .leading, spacing: 18) {
            KeyframeWordmark().padding(22)
                .frame(maxWidth: .infinity, alignment: .leading)
                .stagePanel()
            LabeledContent("Version", value: Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "")
            LabeledContent("Build", value: Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "")
        }
        .editorPanel()
    }

    // MARK: - Reset Functions

    private func resetChannels() {
        // Remove all channel strips from audio engine
        audioEngine.removeAllChannels()
        // Clear channels from session
        sessionStore.currentSession.channels.removeAll()
        sessionStore.saveCurrentSession()
    }

    private func resetPresets() {
        // Reset to single default preset
        let defaultPreset = PerformanceSong(name: "DEFAULT", rootNote: 0, scaleType: .major, bpm: 120, order: 0)
        sessionStore.currentSession.songs = [defaultPreset]
        sessionStore.currentSession.activeSongId = defaultPreset.id
        sessionStore.saveCurrentSession()
    }

    private func loadSession(_ session: Session) {
        PerformanceCoordinator.shared.loadSession(session)
        UINotificationFeedbackGenerator().notificationOccurred(.success)

        // Back to the loading screen, which shows progress and can skip a stuck plugin
        dismiss()
    }

    /// An explicit Save is only confirmed after both the working file and the
    /// named copy have been written. Neither operation blocks the main queue.
    private func confirmAfterSaving(_ message: String) {
        let request = UUID()
        let sessionID = sessionStore.currentSession.id
        pendingConfirmation = request
        toast = nil
        sessionStore.writePendingSave()
        sessionStore.afterPendingWrites {
            guard pendingConfirmation == request, sessionStore.currentSession.id == sessionID else { return }
            pendingConfirmation = nil
            if sessionStore.currentSaveFailed {
                UINotificationFeedbackGenerator().notificationOccurred(.error)
                UIAccessibility.post(notification: .announcement, argument: "Couldn’t save changes. Tap Save to try again.")
            } else if sessionStore.savedSessions.contains(where: { $0.id == sessionID }) {
                showToast(message)
            }
        }
    }

    private func showToast(_ message: String) {
        UINotificationFeedbackGenerator().notificationOccurred(.success)
        toast = Notice(text: message)
    }
}


// MARK: - Named sessions

private struct SessionListView: View {
    @Environment(\.dismiss) private var dismiss
    @State private var store = SessionStore.shared
    @State private var deleting: Session?
    let onLoad: (Session) -> Void

    var body: some View {
        VStack(spacing: 0) {
            EditorHeader(title: "Saved sessions", confirmTitle: "Close") { dismiss() }
            if store.savedSessions.isEmpty {
                ContentUnavailableView("No saved sessions", systemImage: "folder",
                                       description: Text("Use Save as to keep a copy of your open session."))
            } else {
                ScrollView {
                    LazyVStack(spacing: 10) {
                        EditorHelp("Loading a saved copy replaces the open session. Save any changes you want to keep first.")
                        ForEach(store.savedSessions) { session in
                            HStack(spacing: 12) {
                                VStack(alignment: .leading, spacing: 4) {
                                    Text(session.name).panelFont(.headline)
                                    EditorHelp(session.contentsSummary)
                                    if store.savedCopyNeedsRetry(session.id) {
                                        Label("Changes not saved", systemImage: "exclamationmark.triangle")
                                            .panelFont(.subheadline.weight(.medium))
                                            .foregroundStyle(ThemeColors.editor.danger)
                                    } else {
                                        Text(session.modifiedAt, format: .dateTime.month().day().year().hour().minute())
                                            .panelFont(.footnote)
                                            .foregroundStyle(ThemeColors.editor.secondary)
                                    }
                                }
                                Button("Load") { onLoad(session) }
                                    .buttonStyle(PanelButtonStyle(.primary))
                                    .accessibilityLabel("Load \(session.name)")
                                    .accessibilityIdentifier("session.load.\(session.name)")
                                Button { deleting = session } label: { Image(systemName: "trash") }
                                    .buttonStyle(PanelButtonStyle(.destructive))
                                    .accessibilityLabel("Delete \(session.name)")
                                    .accessibilityIdentifier("session.delete.\(session.name)")
                            }
                            .editorPanel()
                        }
                    }
                    .padding(16)
                }
                .scrollBounceBehavior(.basedOnSize)
            }
        }
        .foregroundStyle(ThemeColors.setup.primaryText)
        .background(ThemeColors.setup.windowBackground)
        .preferredColorScheme(ThemeColors.setup.scheme)
        .alert("Delete saved session?", isPresented: .init(
            get: { deleting != nil }, set: { if !$0 { deleting = nil } }
        ), presenting: deleting) { session in
            Button("Cancel", role: .cancel) {}
            Button("Delete", role: .destructive) { store.deleteSession(session) }
        } message: { session in
            Text("Delete the saved copy of “\(session.name)”? You can’t undo this.")
        }
    }
}

private struct SaveSessionSheet: View {
    @Environment(\.dismiss) private var dismiss
    @State private var name = ""
    @FocusState private var focused: Bool
    let onSave: (String) -> Void
    private var trimmed: String { name.trimmingCharacters(in: .whitespacesAndNewlines) }

    var body: some View {
        VStack(spacing: 0) {
            EditorHeader(title: "Save session as", cancel: { focused = false; dismiss() }, confirmTitle: "Save",
                         canConfirm: !trimmed.isEmpty, confirm: save)
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    PanelTitle("Session name")
                    TextField("Name", text: $name)
                        .padding(.horizontal, 12)
                        .frame(minHeight: 48)
                        .background(ThemeColors.setup.sectionBackground, in: .rect(cornerRadius: ThemeStyle.radius(9)))
                        .overlay { RoundedRectangle(cornerRadius: ThemeStyle.radius(9)).strokeBorder(focused ? ThemeColors.setup.accentInk : ThemeColors.setup.border,
                                lineWidth: focused ? 2 : ThemeColors.setup.borderWidth) }
                        .focused($focused)
                        .submitLabel(.done)
                        .onSubmit(save)
                        .accessibilityLabel("Session name")
                        .accessibilityIdentifier("session.name")
                    EditorHelp("You’ll switch to the new copy. Your original saved session stays the same.")
                }
                .padding(20)
            }
            .scrollBounceBehavior(.basedOnSize)
        }
        .foregroundStyle(ThemeColors.setup.primaryText)
        .background(ThemeColors.setup.windowBackground)
        .preferredColorScheme(ThemeColors.setup.scheme)
        .onAppear { focused = true }
    }

    private func save() {
        guard !trimmed.isEmpty else { return }
        focused = false
        onSave(trimmed)
        dismiss()
    }
}

#Preview { PerformanceSettingsView() }
