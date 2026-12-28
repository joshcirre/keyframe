import SwiftUI
import UniformTypeIdentifiers
import UIKit

// MARK: - View Mode

enum ViewMode: String, CaseIterable {
    case perform = "PERFORM"
    case edit = "EDIT"
}

private struct MIDIPluginPresentation: Identifiable {
    let id = UUID()
    let viewController: UIViewController
    let channel: ChannelStrip
    let pluginId: UUID
}

// MARK: - Main Performance View

struct PerformanceView: View {
    @State private var audioEngine = AudioEngine.shared
    @State private var midiEngine = MIDIEngine.shared
    @State private var sessionStore = SessionStore.shared
    @State private var pluginManager = AUv3HostManager.shared
    @State private var remoteHost = KeyframeRemoteHost.shared
    @State private var coordinator = PerformanceCoordinator.shared
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.verticalSizeClass) private var verticalSizeClass
    @Environment(\.dismiss) private var dismiss
    @State private var showingHomeConfirmation = false

    @State private var viewMode: ViewMode = .perform
    @State private var selectedChannel: ChannelConfiguration?
    @State private var showingSettings = false
    @State private var showingNewPresetEditor = false
    @State private var editPosition = ScrollPosition(edge: .top)
    @State private var editingPreset: PerformanceSong?
    @State private var isChannelsLocked = false
    @State private var showingAIGenerator = false
    @State private var showingAcousticSetup = false
    @State private var midiPluginPresentation: MIDIPluginPresentation?
    @State private var midiEditorRequest: UUID?
    @State private var wasIdleTimerDisabled = false
    @AppStorage("performModeSplitRatio") private var savedSplitRatio: Double?
    @AppStorage("isPresetsOnlyMode") private var isPresetsOnlyMode = false  // Hide faders, show only presets

    private var isFreeModeEnabled: Bool { coordinator.isFreeModeEnabled }
    private var freeModeRootNote: Int { coordinator.freeModeRootNote }

    var body: some View {
        ZStack {
            (viewMode == .perform ? ThemeColors.stage.windowBackground : ThemeColors.setup.windowBackground).ignoresSafeArea()
            if !coordinator.isReady || audioEngine.isRestoringPlugins {
                LoadingScreen(progress: audioEngine.restorationProgress) {
                    audioEngine.skipRemainingPlugins()
                }
            } else {
                GeometryReader { geometry in
                    let book = StageDivision(geometry).flatMap { $0.stacked ? nil : $0 }
                    VStack(spacing: 0) {
                        if viewMode == .perform {
                            performanceToolbar(book: book)
                            if audioEngine.bloom.scene != nil { BloomStageBar(book: book) }
                            performanceSurface
                        } else {
                            editHeader
                            editModeContent
                        }
                        EngineStoppedBanner(audioEngine: audioEngine)
                        PerformanceStatusBar(audioEngine: audioEngine, midiEngine: midiEngine, remoteHost: remoteHost,
                                             book: book)
                        #if DEBUG && targetEnvironment(simulator)
                        if Walkthrough.keyboardProbe || Walkthrough.scenario == "probe" ||
                            ProcessInfo.processInfo.environment["KEYFRAME_UI_PROBE"] == "guitar" {
                            Walkthrough.OutputProbe(stereo: ProcessInfo.processInfo.environment["KEYFRAME_UI_PROBE"] == "stereo")
                        }
                        #endif
                    }
                }
            }
        }
        .preferredColorScheme(viewMode == .perform ? ThemeColors.stage.scheme : ThemeColors.setup.scheme)
        .confirmationDialog("Return to the start screen?", isPresented: $showingHomeConfirmation, titleVisibility: .visible) {
            Button("Back to start") { dismiss() }
        } message: {
            Text("Remote controllers will disconnect. Your session stays open and the audio engine keeps its current state.")
        }
        .onAppear {
            // The screen must stay awake when playing hands-free.
            wasIdleTimerDisabled = UIApplication.shared.isIdleTimerDisabled
            UIApplication.shared.isIdleTimerDisabled = true
            setupEngines()
            updateMeterVisibility()
        }
        .alert("Session Recovery", isPresented: Binding(
            // A parent alert dismisses the presented Settings sheet. Save failures
            // are shown inline there so that the player can retry without navigating back.
            get: { !showingSettings && sessionStore.recoveryMessage != nil },
            set: { if !$0 { sessionStore.recoveryMessage = nil } }
        )) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(sessionStore.recoveryMessage ?? "")
        }
        .onDisappear {
            audioEngine.setMeterVisibility(levels: false, status: false)
            UIApplication.shared.isIdleTimerDisabled = wasIdleTimerDisabled
            remoteHost.stopAdvertising()
            midiEditorRequest = nil
            midiEngine.onPluginVisibilityRequested = nil
        }
        .onChange(of: viewMode) { updateMeterVisibility() }
        .onChange(of: isPresetsOnlyMode) { updateMeterVisibility() }
        .onChange(of: scenePhase) { _, phase in
            updateMeterVisibility()
            switch phase {
            case .background:
                coordinator.saveForBackground()
            case .active:
                audioEngine.recoverIfNeeded()
            default: break
            }
        }
        .sheet(item: $selectedChannel) { selected in
            if let channel = audioEngine.channel(id: selected.id),
               sessionStore.currentSession.channels.contains(where: { $0.id == selected.id }) {
                ChannelDetailView(
                    channel: channel, config: binding(for: selected),
                    onDelete: { deleteChannel(id: selected.id) }
                )
                .preferredColorScheme(viewMode == .perform ? ThemeColors.stage.scheme : ThemeColors.setup.scheme)
                .presentationSizing(.page)
            } else {
                MissingChannelDetailView { selectedChannel = nil }
            }
        }
        .sheet(isPresented: $showingSettings) {
            PerformanceSettingsView()
                .presentationSizing(.page)
        }
        .sheet(item: $editingPreset) { preset in
            // Edit existing preset - item binding ensures correct preset is passed
            PerformanceSongEditorView(
                song: preset,
                isNew: false,
                channels: sessionStore.currentSession.channels
            )
            .presentationSizing(.page)
        }
        .sheet(isPresented: $showingNewPresetEditor) {
            // New preset
            PerformanceSongEditorView(
                song: PerformanceSong(name: "New Preset"),
                isNew: true,
                channels: sessionStore.currentSession.channels
            )
            .presentationSizing(.page)
        }
        .sheet(isPresented: $showingAIGenerator) {
            AIPresetGeneratorView()
                .presentationSizing(.page)
        }
        .sheet(isPresented: $showingAcousticSetup) {
            AcousticSetupView(destination: .emptySession(sessionStore.currentSession.id))
                .presentationSizing(.page)
        }
        .onChange(of: midiPluginPresentation?.channel.loadedSlotIDs) { _, loaded in
            if let sheet = midiPluginPresentation, loaded?.contains(sheet.pluginId) == false {
                midiPluginPresentation = nil
            }
        }
        .sheet(item: $midiPluginPresentation, onDismiss: {
            sessionStore.syncPluginStateFromAudioEngine()
            sessionStore.saveCurrentSession()
        }) { presentation in
            PluginUIHostView(viewController: presentation.viewController)
                .onDisappear {
                    sessionStore.useCurrentSound(ofSlot: presentation.pluginId, in: presentation.channel)
                }
        }
    }
    
    // MARK: - Perform

    private func updateMeterVisibility() {
        let visible = scenePhase == .active
        audioEngine.setMeterVisibility(levels: visible && (viewMode == .edit || !isPresetsOnlyMode), status: visible)
    }

    private func performanceToolbar(book: StageDivision?) -> some View {
        Group {
            if let book {
                HStack(spacing: book.gap) {
                    HStack(spacing: 8) {
                        SessionHeader(store: sessionStore, freeKey: isFreeModeEnabled ? freeModeKeyDisplay : nil)
                        if isFreeModeEnabled { keyControls }
                    }
                    .frame(width: book.start - 12)
                    ViewThatFits(in: .horizontal) {
                        compactActions.dynamicTypeSize(...DynamicTypeSize.xxxLarge)
                        compactActions.dynamicTypeSize(...DynamicTypeSize.large)
                    }
                    .frame(maxWidth: .infinity, alignment: .trailing)
                }
                .dynamicTypeSize(...DynamicTypeSize.xxLarge)
            } else {
                standardToolbar
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(ThemeColors.stage.sectionBackground)
        .overlay(alignment: .bottom) { ThemeColors.stage.border.frame(height: 1) }
    }

    private var standardToolbar: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 16) {
                SessionHeader(store: sessionStore, freeKey: isFreeModeEnabled ? freeModeKeyDisplay : nil)
                    .avoidingWindowControls()
                    .frame(minWidth: 200, idealWidth: 232, maxWidth: .infinity)
                freeModePanel.frame(minWidth: 194, alignment: .trailing)
                performanceActions
            }
            .dynamicTypeSize(...(verticalSizeClass == .compact ? DynamicTypeSize.xxxLarge : .accessibility5))
            VStack(spacing: 8) {
                SessionHeader(store: sessionStore, freeKey: isFreeModeEnabled ? freeModeKeyDisplay : nil)
                    .avoidingWindowControls()
                    .dynamicTypeSize(...(verticalSizeClass == .compact ? DynamicTypeSize.xxxLarge : .accessibility3))
                ViewThatFits(in: .horizontal) {
                    // On a short screen keep Free, its key controls and Panic
                    // on one row, leaving the entire mixer in reach.
                    HStack(spacing: 8) {
                        freeButton
                        if isFreeModeEnabled { keyControls }
                        Spacer(minLength: 0)
                        performanceActions
                    }
                    .dynamicTypeSize(...DynamicTypeSize.xxxLarge)
                    .frame(minWidth: 495)

                    VStack(spacing: 8) {
                        ViewThatFits(in: .horizontal) {
                            compactActions.dynamicTypeSize(...DynamicTypeSize.xxxLarge)
                            compactActions.dynamicTypeSize(...DynamicTypeSize.large)
                        }
                        if isFreeModeEnabled {
                            keyControls.frame(maxWidth: .infinity, alignment: .leading)
                        }
                    }
                }
            }
        }
    }

    // All five actions need a visible label and a full tap target on narrow stages.
    private var compactActions: some View {
        HStack(spacing: 8) {
            freeButton.fixedSize(horizontal: true, vertical: false)
            Spacer(minLength: 0)
            performanceActions
        }
    }

    private var freeButton: some View {
        Button {
            coordinator.toggleFreeMode()
        } label: {
            Text("Free")
        }
        .buttonStyle(PanelButtonStyle(isFreeModeEnabled ? .lit : .live))
        .accessibilityLabel("Free mode")
        .accessibilityValue(isFreeModeEnabled ? "On" : "Off")
        .accessibilityHint("Play in a different key without editing the preset")
        .accessibilityIdentifier("performance.free")
    }

    private var keyControls: some View {
        HStack(spacing: 0) {
            Button { coordinator.shiftFreeModeKey(-1) } label: {
                Image(systemName: "minus").frame(width: 44, height: 44)
            }
            .accessibilityLabel("Key down")
            .accessibilityIdentifier("performance.lower")
            Text(freeModeKeyDisplay)
                .font(TEFonts.mono(18, weight: .bold))
                .foregroundStyle(ThemeColors.stage.accentInk)
                .frame(minWidth: 38)
                .accessibilityLabel("Free key \(NoteName(rawValue: freeModeRootNote)?.spokenName ?? "unknown")")
            Button { coordinator.shiftFreeModeKey(1) } label: {
                Image(systemName: "plus").frame(width: 44, height: 44)
            }
            .accessibilityLabel("Key up")
            .accessibilityIdentifier("performance.raise")
        }
        .panelFont(.subheadline.bold())
        .dynamicTypeSize(...DynamicTypeSize.xxxLarge)
        .foregroundStyle(ThemeColors.stage.primaryText)
        .buttonStyle(PressFeedback())
        .stagePanel(ThemeColors.stage.controlBackground, radius: 9)
    }

    private var freeModePanel: some View {
        HStack(spacing: 6) {
            if isFreeModeEnabled { keyControls }
            freeButton
        }
        .transaction { $0.animation = nil }
    }

    private var performanceActions: some View {
        HStack(spacing: 6) {
            if !isPresetsOnlyMode {
                Button {
                    isChannelsLocked.toggle()
                } label: {
                    Image(systemName: isChannelsLocked ? "lock.fill" : "lock.open")
                }
                .accessibilityLabel(isChannelsLocked ? "Unlock faders" : "Lock faders")
                .accessibilityIdentifier("performance.lock")
                .buttonStyle(PanelButtonStyle(isChannelsLocked ? .lit : .live))
            }
            Button { isPresetsOnlyMode.toggle() } label: {
                Image(systemName: isPresetsOnlyMode ? "slider.vertical.3" : "square.grid.2x2")
            }
            .accessibilityLabel(isPresetsOnlyMode ? "Show faders" : "Hide faders")
            .accessibilityIdentifier("performance.mixer")
            .buttonStyle(PanelButtonStyle(.live))

            Button("Edit") { viewMode = .edit }
                .buttonStyle(PanelButtonStyle(.live))
                .accessibilityIdentifier("performance.edit")

            Button {
                midiEngine.panicAllNotesOff()
                UINotificationFeedbackGenerator().notificationOccurred(.warning)
            } label: {
                Text("Panic").fontWeight(.bold)
            }
            .buttonStyle(PanelButtonStyle(.panic))
            .accessibilityLabel("Panic, all notes off")
            .accessibilityIdentifier("performance.panic")
        }
        .fixedSize(horizontal: true, vertical: false)
    }

    private var performanceSurface: some View {
        GeometryReader { geometry in
            let size = geometry.size
            let division = StageDivision(geometry)
            let guitar = audioEngine.bloom.scene != nil
            let stacked = division?.stacked ?? PerformanceSplit.stacks(size: size, guitar: guitar)
            let available = max(1, (stacked ? size.height : size.width) - 44)
            let limits = PerformanceSplit.limits(available: available, stacked: stacked)
            let fallback = PerformanceSplit.defaultRatio(available: available, stacked: stacked,
                                                          guitarChannels: guitar ? audioEngine.channelStrips.count : 0)
            let ratio = savedSplitRatio ?? fallback
            let length = division?.start ?? (available * min(max(ratio, limits.lowerBound), limits.upperBound))
            if isPresetsOnlyMode {
                presetGrid
            } else {
                let layout = stacked ? AnyLayout(VStackLayout(spacing: 0)) : AnyLayout(HStackLayout(spacing: 0))
                layout {
                    presetGrid.frame(width: stacked ? nil : length, height: stacked ? length : nil)
                    if let division {
                        // A hardware fold takes the place of the handle. Never save it as a user drag.
                        Color.clear
                            .frame(width: stacked ? nil : division.gap, height: stacked ? division.gap : nil)
                            .allowsHitTesting(false)
                            .accessibilityHidden(true)
                    } else {
                        DraggableDivider(splitRatio: Binding(get: { ratio }, set: { savedSplitRatio = $0 }),
                                         stacked: stacked, available: available, limits: limits)
                    }
                    if audioEngine.channelStrips.isEmpty {
                        noChannels
                    } else {
                        mixer
                    }
                }
            }
        }
    }

    private var mixer: some View {
        GeometryReader { geometry in
            let compact = geometry.size.height < 350
            let spacing = PerformanceSplit.stripSpacing(height: geometry.size.height)
            let count = max(1, audioEngine.channelStrips.count)
            let minimum = MixerStripLayout.stageMinimum(width: geometry.size.width, count: count, compact: compact,
                                                         guitar: audioEngine.bloom.scene != nil)
            let strips = MixerStripLayout(available: geometry.size.width, count: count, minimum: minimum, maximum: 216)
            ScrollView(.horizontal) {
                HStack(spacing: 8) {
                    ForEach(Array(audioEngine.channelStrips.enumerated()), id: \.element.id) { index, channel in
                        let config = sessionStore.currentSession.channels[safe: index]
                        PerformChannelStrip(
                            channel: channel, number: index + 1,
                            name: config?.name ?? "Channel \(index + 1)",
                            audioInput: config?.kind == .audioInput,
                            notice: config?.inputNotice(audio: audioEngine, midi: midiEngine),
                            bankSize: count > strips.visible ? count : nil,
                            compact: compact, narrow: strips.width < 82, spacing: spacing, isLocked: isChannelsLocked
                        ) { selectedChannel = sessionStore.currentSession.channels.first { $0.id == channel.id } }
                        .frame(width: strips.width)
                    }
                }
                .scrollTargetLayout()
                .background(LiveScrollTouches())
                .padding(.vertical, compact ? spacing * 1.5 : 14)
                .frame(minWidth: max(0, geometry.size.width - 16), minHeight: geometry.size.height)
            }
            .scrollTargetBehavior(.viewAligned(limitBehavior: .never))
            .scrollBounceBehavior(.basedOnSize)
            .scrollIndicatorsFlash(onAppear: count > strips.visible)
            // Keep the scroll view itself inside the safe area. In landscape
            // iOS otherwise draws half a fader beyond the trailing margin.
            .padding(.horizontal, 8)
        }
    }

    private var noChannels: some View {
        GeometryReader { proxy in
            ScrollView {
                VStack(spacing: 14) {
                    if proxy.size.height > 215 && proxy.size.width > 160 {
                        Image(systemName: "pianokeys")
                            .panelFont(.system(size: 36, weight: .medium))
                            .foregroundStyle(ThemeColors.stage.accentInk)
                    }
                    Text("No sounds yet")
                        .panelFont(.title3.bold())
                        .foregroundStyle(ThemeColors.stage.primaryText)
                    if proxy.size.height > 155 && proxy.size.width > 148 {
                        Text("In Edit, add an instrument or an audio input to this session.")
                            .panelFont(.subheadline)
                            .foregroundStyle(ThemeColors.stage.secondaryText)
                            .frame(maxWidth: 260)
                    }
                    Button("Add sounds") { viewMode = .edit }
                        .buttonStyle(PanelButtonStyle(.lit))
                        .accessibilityIdentifier("performance.addSounds")
                }
                .multilineTextAlignment(.center)
                .padding(8)
                .frame(maxWidth: .infinity, minHeight: proxy.size.height)
            }
            .scrollBounceBehavior(.basedOnSize)
            .stagePanel()
        }
        .padding(.vertical, 12)
        .padding(.trailing, 12)
    }

    // MARK: - Edit

    private var editHeader: some View {
        ViewThatFits(in: .horizontal) {
            editControls(inlineTitle: true)
            VStack(alignment: .leading, spacing: 4) {
                editControls(inlineTitle: false)
                sessionTitle
            }
        }
        .dynamicTypeSize(...DynamicTypeSize.xxLarge)
        .foregroundStyle(ThemeColors.setup.primaryText)
        .avoidingWindowControls()
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(ThemeColors.setup.sectionBackground)
    }

    private var sessionTitle: some View {
        Text(sessionStore.currentSession.name)
            .panelFont(.headline)
            .lineLimit(1)
            .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func editControls(inlineTitle: Bool) -> some View {
        HStack(spacing: 8) {
            Button {
                if remoteHost.connectedDeviceCount > 0 {
                    showingHomeConfirmation = true
                } else {
                    dismiss()
                }
            } label: {
                Image(systemName: "house")
            }
            .buttonStyle(PanelButtonStyle(.quiet))
            .accessibilityLabel("Back to start")
            .accessibilityHint("Your session stays open")
            .accessibilityIdentifier("edit.home")

            if inlineTitle { sessionTitle } else { Spacer(minLength: 0) }

            Button {
                if audioEngine.isRunning { audioEngine.stop() } else { audioEngine.start() }
            } label: {
                Image(systemName: "power")
                    .foregroundStyle(audioEngine.isRunning ? ThemeColors.setup.success : ThemeColors.setup.error)
            }
            .buttonStyle(PanelButtonStyle())
            .accessibilityLabel(audioEngine.isRunning ? "Stop audio" : "Start audio")
            .accessibilityIdentifier("edit.power")
            Button { showingSettings = true } label: { Image(systemName: "gearshape.fill") }
                .buttonStyle(PanelButtonStyle())
                .accessibilityLabel("Settings")
                .accessibilityIdentifier("edit.settings")
            Button("Perform") { viewMode = .perform }
                .buttonStyle(PanelButtonStyle(.primary))
                .accessibilityIdentifier("edit.perform")
                .fixedSize(horizontal: true, vertical: false)
        }
    }

    private struct EditedSet: Equatable {
        let id: UUID
        let cueCount: Int
    }

    private var editModeContent: some View {
        GeometryReader { proxy in
            if proxy.size.width >= 620 && proxy.size.height < 425 {
                // Leave both sections within reach on a phone in landscape and in short windows.
                HStack(alignment: .top, spacing: 0) {
                    ScrollView {
                        VStack(spacing: 0) {
                            editChannels(compact: true)
                            editSummary
                        }
                    }
                    .frame(width: min(380, proxy.size.width * 0.44))
                    Divider()
                    ScrollView { presetGrid }.scrollPosition($editPosition)
                }
            } else {
                ScrollView {
                    VStack(spacing: 0) {
                        editSummary
                        editChannels(compact: false)
                        Divider()
                        presetGrid
                    }
                }
                .scrollPosition($editPosition)
            }
        }
        .scrollBounceBehavior(.basedOnSize)
        .onChange(of: EditedSet(id: sessionStore.currentSession.id, cueCount: sessionStore.currentSession.songs.count)) { previous, next in
            // An entire new session opens at the input and channel controls.
            // Only follow an appended cue within the same session.
            if previous.id != next.id { editPosition.scrollTo(edge: .top) }
            else if next.cueCount > previous.cueCount { editPosition.scrollTo(edge: .bottom) }
        }
    }

    private var editSummary: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 12) {
                SessionHeader(store: sessionStore, freeKey: isFreeModeEnabled ? freeModeKeyDisplay : nil, editing: true)
                    .frame(minWidth: 320)
                Spacer(minLength: 0)
                freeModePanel
            }
            VStack(alignment: .leading, spacing: 10) {
                SessionHeader(store: sessionStore, freeKey: isFreeModeEnabled ? freeModeKeyDisplay : nil, editing: true)
                freeModePanel
            }
        }
        .dynamicTypeSize(...DynamicTypeSize.accessibility1)
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .background(ThemeColors.stage.sectionBackground)
    }

    @ViewBuilder
    private var channelActions: some View {
        Button { addChannel(kind: .instrument) } label: {
            Label("Instrument", systemImage: "plus")
        }
        .accessibilityLabel("Add instrument")
        .accessibilityIdentifier("edit.instrument")
        Button { addChannel(kind: .audioInput) } label: {
            Label("Audio", systemImage: "plus")
        }
        .accessibilityLabel("Add audio input")
        .accessibilityIdentifier("edit.audio")
        Button { showingAIGenerator = true } label: {
            Label("AI setup", systemImage: "sparkles")
        }
        .accessibilityIdentifier("edit.ai")
    }

    private func editChannels(compact: Bool) -> some View {
        VStack(spacing: 12) {
            ViewThatFits(in: .horizontal) {
                HStack {
                    PanelTitle("Channels")
                    Spacer()
                    channelActions
                }
                HStack {
                    PanelTitle("Channels")
                    Spacer()
                    Menu { channelActions } label: { Label("Add", systemImage: "plus") }
                        .accessibilityLabel("Add channel")
                        .accessibilityIdentifier("edit.addChannel")
                }
                .dynamicTypeSize(...DynamicTypeSize.accessibility1)
            }
            .buttonStyle(PanelButtonStyle())
            if audioEngine.channelStrips.isEmpty {
                VStack(alignment: .leading, spacing: 12) {
                    EditorHelp("Add an instrument for your keyboard or an audio input for a live source.")
                    if sessionStore.currentSession.isBlankForGuitar {
                        Button { showingAcousticSetup = true } label: {
                            Label("Set up acoustic guitar", systemImage: "guitars")
                                .frame(maxWidth: .infinity)
                        }
                        .buttonStyle(PanelButtonStyle())
                        .accessibilityIdentifier("edit.acoustic")
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .editorPanel()
            } else {
                ScrollViewReader { scroll in
                    ScrollView(.horizontal) {
                        HStack(spacing: 10) {
                            ForEach(Array(audioEngine.channelStrips.enumerated()), id: \.element.id) { index, channel in
                                EditChannelStripView(channel: channel, config: sessionStore.currentSession.channels[safe: index],
                                                     number: index + 1) {
                                    selectedChannel = sessionStore.currentSession.channels.first { $0.id == channel.id }
                                }
                            }
                        }
                    }
                    .scrollBounceBehavior(.basedOnSize)
                    .onChange(of: audioEngine.channelStrips.count) { old, count in
                        if count > old, let last = audioEngine.channelStrips.last {
                            scroll.scrollTo(last.id, anchor: .trailing)
                        }
                    }
                }
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, compact ? 10 : 16)
    }

    private var presetGrid: some View {
        SessionPresetGrid(
            presets: SessionPresets(sessionStore.currentSession), editing: viewMode == .edit,
            store: sessionStore, coordinator: coordinator,
            editingPreset: $editingPreset, showingNewPresetEditor: $showingNewPresetEditor
        )
    }

    // MARK: - Setup

    private func setupEngines() {
        midiEngine.onPluginVisibilityRequested = { [weak audioEngine] channelId, pluginId, isVisible in
            // An AU can finish opening after the pedal was released, or after a second
            // request. Only the most recent request can present its editor.
            midiEditorRequest = nil
            guard isVisible else {
                midiPluginPresentation = nil
                return
            }
            guard let channel = audioEngine?.channel(id: channelId),
                  let effectIndex = channel.effectIndex(id: pluginId) else { return }

            let requestID = UUID()
            midiEditorRequest = requestID
            channel.getEffectViewController(at: effectIndex) { [weak channel, weak audioEngine] viewController in
                guard midiEditorRequest == requestID else { return }
                midiEditorRequest = nil
                if let viewController, let channel, audioEngine?.channel(id: channelId) === channel,
                   channel.effectIndex(id: pluginId) != nil {
                    midiPluginPresentation = MIDIPluginPresentation(viewController: viewController, channel: channel, pluginId: pluginId)
                }
            }
        }
        coordinator.launchIfNeeded()
        #if DEBUG && targetEnvironment(simulator)
        if Walkthrough.enabled { return }
        #endif
        remoteHost.startAdvertising()
    }

    private func addChannel(kind: ChannelKind) {
        if let strip = audioEngine.addChannel(kind: kind) {
            let channelNumber = audioEngine.channelStrips.count
            let newConfig = ChannelConfiguration(
                id: strip.id,
                kind: kind,
                name: kind == .audioInput ? "AUD \(channelNumber)" : "CH \(channelNumber)",
                midiSourceName: "__none__",
                scaleFilterEnabled: kind == .instrument,
                isChordPadTarget: false,
                isSingleNoteTarget: false,
                audioOutputPairIndex: 0
            )
            sessionStore.currentSession.channels.append(newConfig)
            sessionStore.saveCurrentSession()
            strip.apply(newConfig)
            remoteHost.broadcastState()
        }
    }

    private var freeModeKeyDisplay: String {
        NoteName(rawValue: freeModeRootNote)?.musicalName ?? "?"
    }

    private func deleteChannel(id: UUID) {
        selectedChannel = nil
        guard let stripIndex = audioEngine.channelStrips.firstIndex(where: { $0.id == id }),
              let configIndex = sessionStore.currentSession.channels.firstIndex(where: { $0.id == id }) else { return }
        audioEngine.removeChannel(at: stripIndex)
        sessionStore.removeControlBindings(channelId: id)
        sessionStore.currentSession.channels.remove(at: configIndex)
        sessionStore.saveCurrentSession()
        audioEngine.setAudioInputEnabled(sessionStore.currentSession.channels.contains { $0.kind == .audioInput })
        remoteHost.broadcastState()
    }

    // Sheet dismissal and session restores can outlive a row index. Never write into its replacement.
    private func binding(for selected: ChannelConfiguration) -> Binding<ChannelConfiguration> {
        Binding(
            get: { sessionStore.currentSession.channels.first { $0.id == selected.id } ?? selected },
            set: { newValue in
                guard let index = sessionStore.currentSession.channels.firstIndex(where: { $0.id == selected.id }),
                      let strip = audioEngine.channel(id: selected.id) else { return }
                sessionStore.currentSession.channels[index] = newValue
                sessionStore.saveCurrentSession()
                audioEngine.setAudioInputEnabled(sessionStore.currentSession.channels.contains { $0.kind == .audioInput })
                audioEngine.setKind(newValue.kind, for: strip)
                strip.applyRouting(newValue)
            }
        )
    }
}

private struct MissingChannelDetailView: View {
    let onClose: () -> Void

    var body: some View {
        ContentUnavailableView {
            Label("Channel unavailable", systemImage: "waveform")
        } description: {
            Text("This channel was removed or is still syncing. Close this panel and try again.")
        } actions: {
            Button("Close", action: onClose).buttonStyle(PanelButtonStyle(.primary))
        }
        .background(ThemeColors.setup.windowBackground)
        .preferredColorScheme(ThemeColors.setup.scheme)
    }
}

// MARK: - Live mixer

struct PerformChannelStrip: View {
    @Bindable var channel: ChannelStrip
    let number: Int
    let name: String
    let audioInput: Bool
    let notice: ChannelConfiguration.InputNotice?
    let bankSize: Int?
    let compact: Bool
    let narrow: Bool
    let spacing: CGFloat
    let isLocked: Bool
    let onEdit: () -> Void

    private var accent: Color { audioInput ? ThemeColors.stage.input : ThemeColors.stage.accentInk }

    // A reconnect changes the text, never the fader's travel. Reuse the icon
    // line, or the second reserved line of the name in a compact strip.
    @ViewBuilder private var identity: some View {
        let issue = narrow && notice == .guitar ? nil : notice
        if !compact && !narrow {
            HStack(spacing: 3) {
                if let issue {
                    Image(systemName: issue.isWarning ? "exclamationmark.triangle.fill" : "square.grid.2x2.fill")
                    ViewThatFits(in: .horizontal) {
                        Text(issue.rawValue).fixedSize()
                        Text(issue.shortLabel).lineLimit(1).minimumScaleFactor(0.8)
                    }
                } else {
                    Image(systemName: audioInput ? "waveform" : "pianokeys")
                    let position = String(format: "%02d", number)
                    if let bankSize {
                        ViewThatFits(in: .horizontal) {
                            Text("\(position)/\(bankSize)").fixedSize()
                            Text(position)
                        }
                    } else {
                        Text(position)
                    }
                }
                Spacer(minLength: 0)
                Image(systemName: isLocked ? "lock.fill" : "slider.horizontal.3")
                    .foregroundStyle(ThemeColors.stage.secondaryText)
            }
            .font(TEFonts.mono(12, weight: .semibold))
            .foregroundStyle(issue?.isWarning == true ? ThemeColors.stage.warning : accent)
            .frame(height: 15)
        }
        Text(name)
            .lineLimit(2, reservesSpace: true)
            .frame(maxWidth: .infinity, alignment: .leading)
            .opacity((compact || narrow) && issue != nil ? 0 : 1)
            .overlay(alignment: .leading) {
                if compact || narrow, let issue {
                    VStack(alignment: .leading, spacing: 0) {
                        Text(name)
                        Text(issue.shortLabel).foregroundStyle(issue.isWarning ? ThemeColors.stage.warning : accent)
                    }
                    .lineLimit(1)
                }
            }
            .panelFont((compact || narrow ? Font.footnote : .subheadline).weight(.semibold))
            .allowsTightening(true)
            .minimumScaleFactor(0.82)
            .dynamicTypeSize(...DynamicTypeSize.xxLarge)
            .multilineTextAlignment(.leading)
    }

    var body: some View {
        VStack(spacing: spacing) {
            Button(action: onEdit) {
                VStack(spacing: 5) {
                    identity
                }
                .foregroundStyle(ThemeColors.stage.primaryText)
                .frame(minHeight: 44)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(isLocked)
            .accessibilityLabel("Edit \(name)")
            .accessibilityValue(notice?.rawValue ?? (audioInput ? "Audio input" : "Instrument"))
            .accessibilityHint(bankSize.map { "Channel \(number) of \($0)" } ?? "")
            .accessibilityIdentifier("channel.\(number).edit")

            PluginWarningButton(channel: channel)
                .dynamicTypeSize(...(compact ? DynamicTypeSize.xLarge : .xxLarge))
                .disabled(isLocked)

            HStack(spacing: narrow ? 4 : 6) {
                VerticalFader(value: $channel.volume, label: "\(name) volume",
                              accent: audioInput ? ThemeColors.stage.inputFill : ThemeColors.stage.railFill,
                              isLocked: isLocked)
                    .accessibilityIdentifier("channel.\(number).level")
                ChannelMeter(channel: channel)
                    .frame(width: 6)
                    .padding(.vertical, 10)
            }
            .frame(minHeight: 44)
            ChannelLevel(channel: channel, compact: compact)

            MuteButton(name: name, isMuted: channel.isMuted, isLocked: isLocked) {
                guard !isLocked else { return }
                channel.isMuted.toggle()
            }
            .accessibilityIdentifier("channel.\(number).mute")
        }
        .padding(.horizontal, narrow ? 4 : 8)
        .padding(.vertical, spacing)
        .stagePanel()
    }
}

/// Keep level updates local to the fader and the percentage below it.
private struct ChannelLevel: View {
    let channel: ChannelStrip
    let compact: Bool

    var body: some View {
        Text("\(Int((channel.volume * 100).rounded()))%")
            .font(TEFonts.mono(compact ? 13 : 17, weight: .bold))
            .foregroundStyle(ThemeColors.stage.primaryText)
            .accessibilityHidden(true)
    }
}

struct MuteButton: View {
    let name: String
    let isMuted: Bool
    var isLocked = false
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Text(isMuted ? "Muted" : "Mute")
                .panelFont(.subheadline.weight(.semibold))
                .dynamicTypeSize(...DynamicTypeSize.xxxLarge)
                .lineLimit(1)
                .minimumScaleFactor(0.8)
                .foregroundStyle(isMuted ? ThemeColors.stage.alarmText : ThemeColors.stage.primaryText)
                .frame(maxWidth: .infinity, minHeight: 44)
                .stagePanel(isMuted ? ThemeColors.stage.alarm : ThemeColors.stage.controlBackground, radius: 8)
        }
        .buttonStyle(PressFeedback())
        .disabled(isLocked)
        .accessibilityLabel((isMuted ? "Unmute " : "Mute ") + name)
        .accessibilityValue(isMuted ? "Muted" : "Unmuted")
    }
}

// MARK: - Plugin Warning

/// Shown on a strip when one of its plugins failed to load. Tap to try again. Also says when
/// a plugin loaded without its saved sound, which the channel's settings can resolve.
struct PluginWarningButton: View {
    var channel: ChannelStrip

    var body: some View {
        let failed = channel.failedSlots

        if let first = failed.first {
            Button {
                Task {
                    for slot in failed { await channel.retryPlugin(id: slot.id) }
                }
            } label: {
                VStack(spacing: 2) {
                    Text(failed.count > 1 ? "\(failed.count) failed" : first.name)
                        .panelFont(.caption)
                    ViewThatFits(in: .horizontal) {
                        Label("Retry", systemImage: "exclamationmark.triangle.fill")
                        Text("Retry")
                    }
                    .panelFont(.footnote.bold())
                }
                .lineLimit(1)
                .minimumScaleFactor(0.8)
                .foregroundStyle(ThemeColors.stage.alarmText)
                .padding(.horizontal, 4)
                .frame(maxWidth: .infinity, minHeight: 44)
                .background(ThemeColors.stage.alarm, in: .rect(cornerRadius: ThemeStyle.radius(8)))
            }
            .buttonStyle(PressFeedback())
            .accessibilityLabel("\(failed.map(\.name).joined(separator: ", ")) failed to load. Retry")
            .accessibilityHint("Open the channel for details and recovery steps.")
            .accessibilityIdentifier("channel.retry")
        } else if let unreadable = channel.unreadableSlots.first {
            Text("Default sound")
                .panelFont(.footnote.bold())
                .lineLimit(2)
                .multilineTextAlignment(.center)
                .foregroundStyle(ThemeColors.stage.error)
                .accessibilityLabel("The saved sound of \(unreadable.name) could not be read")
        } else if channel.isLoading {
            ProgressView()
                .tint(ThemeColors.stage.secondaryText)
                .accessibilityLabel("Loading plugins")
        }
    }
}

// MARK: - Engine stopped banner

/// A lost output needs explicit confirmation before playing through the new route.
struct EngineStoppedBanner: View {
    var audioEngine: AudioEngine

    private var status: EngineStatus { audioEngine.status }

    var body: some View {
        if let message = status.noticeTitle, let detail = status.recoveryHint(output: audioEngine.currentOutputName) {
            HStack(spacing: 12) {
                Image(systemName: "speaker.slash.fill")
                    .panelFont(.headline)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 2) {
                    Text(message).panelFont(.headline)
                        .lineLimit(2)
                        .truncationMode(.middle)
                    Text(detail).panelFont(.footnote).lineLimit(3)
                }
                .accessibilityElement(children: .combine)
                .accessibilityIdentifier("audio.status")
                .frame(maxWidth: .infinity, alignment: .leading)
                Button(status.actionTitle) { audioEngine.start() }
                    .buttonStyle(PanelButtonStyle())
                    .fixedSize(horizontal: true, vertical: false)
                    .accessibilityIdentifier("audio.resume")
            }
            .dynamicTypeSize(...DynamicTypeSize.xxxLarge)
            .foregroundStyle(ThemeColors.stage.alarmText)
            .padding(.horizontal, 16)
            .padding(.vertical, 8)
            .background(ThemeColors.stage.alarm)
        }
    }
}

// MARK: - Vertical fader

/// Decide which axis owns the gesture before it begins. Filtering inside
/// DragGesture.onChanged is too late: it already blocked the mixer scroll view.
private struct FaderPan: UIGestureRecognizerRepresentable {
    let adjust: (CGFloat) -> Void

    final class Direction: NSObject, UIGestureRecognizerDelegate {
        func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
            guard let pan = gestureRecognizer as? UIPanGestureRecognizer else { return false }
            // UIKit can zero the translation just as a slow drag crosses
            // the recognition threshold. Its velocity still gives the axis.
            let distance = pan.translation(in: pan.view)
            let movement = distance == .zero ? pan.velocity(in: pan.view) : distance
            return abs(movement.y) > abs(movement.x)
        }
    }

    func makeCoordinator(converter: CoordinateSpaceConverter) -> Direction { Direction() }

    func makeUIGestureRecognizer(context: Context) -> UIPanGestureRecognizer {
        let pan = UIPanGestureRecognizer()
        pan.maximumNumberOfTouches = 1
        pan.delegate = context.coordinator
        return pan
    }

    func handleUIGestureRecognizerAction(_ pan: UIPanGestureRecognizer, context: Context) {
        switch pan.state {
        case .began, .changed, .ended: adjust(context.converter.localLocation.y)
        default: break
        }
    }
}

/// Resizing changes the scale. Moving the thumb leaves it in place.
private struct FaderTicks: View {
    var body: some View {
        let ink = ThemeColors.stage.primaryText
        Canvas { context, size in
            let height = max(0, size.height - 24)
            for tick in 0...20 {
                let inset: CGFloat = tick % 5 == 0 ? 0 : 5
                let width = max(0, size.width - inset * 2)
                let rect = CGRect(x: inset, y: height * CGFloat(tick) / 20 + 12, width: width, height: 1)
                context.fill(Path(rect), with: .color(ink.opacity(tick % 5 == 0 ? 0.32 : 0.12)))
            }
        }
    }
}

struct VerticalFader: View {
    @Binding var value: Float
    let label: String
    var accent: Color = ThemeColors.stage.railFill
    var isLocked = false

    private var fraction: CGFloat { value.isFinite ? CGFloat(min(1, max(0, value))) : 0 }

    var body: some View {
        GeometryReader { geometry in
            let height = max(0, geometry.size.height - 24)
            let y = (1 - fraction) * height
            ZStack(alignment: .top) {
                FaderTicks()
                Capsule()
                    .fill(ThemeColors.stage.rail)
                    .frame(width: 10)
                    .overlay(alignment: .bottom) {
                        Capsule().fill(isLocked ? ThemeColors.stage.lockedFill : accent)
                            .frame(width: 4, height: height * fraction)
                    }
                    .padding(.vertical, 12)
                FaderCap(colors: .stage, locked: isLocked)
                    .frame(maxWidth: 50)
                    .frame(height: 24)
                    .shadow(color: ThemeColors.stage.shadow, radius: 3, y: 2)
                    .offset(y: y)
            }
            .contentShape(Rectangle())
            .gesture(FaderPan { set($0, height: height) })
            .onTapGesture { location in set(location.y, height: height) }
        }
        .frame(minWidth: 44, minHeight: 44)
        .allowsHitTesting(!isLocked)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(label)
        .accessibilityValue("\(Int((fraction * 100).rounded()))%\(isLocked ? ", locked" : "")")
        .accessibilityAdjustableAction { direction in
            guard !isLocked else { return }
            value = min(1, max(0, value + (direction == .increment ? 0.01 : -0.01)))
        }
        .disabled(isLocked)
    }

    private func set(_ location: CGFloat, height: CGFloat) {
        guard !isLocked, height > 0 else { return }
        value = Float(min(1, max(0, 1 - (location - 12) / height)))
    }
}

/// Observe peak level only in this leaf, never in the whole mixer or pad grid.
private struct ChannelMeter: View {
    let channel: ChannelStrip

    var body: some View {
        let level = channel.peakLevel
        let fraction = level.isFinite ? CGFloat(min(1, max(0, (level + 60) / 60))) : 0
        MeterLights(fraction: fraction, colors: .stage)
    }
}

// MARK: - Edit channels

struct EditChannelStripView: View {
    var channel: ChannelStrip
    let config: ChannelConfiguration?
    let number: Int
    let onTap: () -> Void

    private var name: String { config?.name ?? "Channel \(number)" }
    private var audioInput: Bool { config?.kind == .audioInput }
    private var notice: ChannelConfiguration.InputNotice? { config?.inputNotice(audio: .shared, midi: .shared) }
    private var detail: String {
        if let notice { return notice.rawValue }
        if audioInput { return config?.audioInputDisplayName ?? "Audio input" }
        return config?.instrument?.name ?? "Choose instrument"
    }

    var body: some View {
        Button(action: onTap) {
            HStack(spacing: 10) {
                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        Image(systemName: audioInput ? "waveform" : "pianokeys")
                        Text(String(format: "%02d", number))
                        Spacer()
                        if !channel.failedSlots.isEmpty {
                            Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(ThemeColors.stage.error)
                        }
                        Image(systemName: "chevron.right").foregroundStyle(ThemeColors.stage.secondaryText)
                    }
                    .font(TEFonts.mono(12, weight: .semibold))
                    .foregroundStyle(audioInput ? ThemeColors.stage.input : ThemeColors.stage.accentInk)
                    Text(name).panelFont(.headline).foregroundStyle(ThemeColors.stage.primaryText)
                    Text(detail)
                        .panelFont(.footnote)
                        .foregroundStyle(notice?.isWarning == true ? ThemeColors.stage.warning : ThemeColors.stage.secondaryText)
                    HStack(spacing: 8) {
                        Text("\(Int((channel.volume * 100).rounded()))%")
                        if channel.isMuted { Text("Muted").foregroundStyle(ThemeColors.stage.error) }
                        Spacer(minLength: 0)
                        if !channel.effects.isEmpty { Text("\(channel.effects.count) FX") }
                    }
                    .font(TEFonts.mono(12, weight: .bold))
                    .foregroundStyle(ThemeColors.stage.primaryText)
                    .padding(.top, 4)
                }
                .lineLimit(1)
                ChannelMeter(channel: channel).frame(width: 5, height: 88)
            }
            .padding(14)
            .frame(width: 192)
            .dynamicTypeSize(...DynamicTypeSize.accessibility1)
            .stagePanel()
        }
        .buttonStyle(PressFeedback())
        .accessibilityLabel("Edit \(name)")
        .accessibilityValue("\(detail), \(Int((channel.volume * 100).rounded()))%, \(channel.isMuted ? "muted" : "unmuted")")
        .accessibilityIdentifier("edit.channel.\(number)")
    }
}

// Fader moves update the session. Pass only the values used by the header
// and pads so SwiftUI can leave those views alone while the mixer changes.
private struct SessionPresets: Equatable {
    let name: String
    let songs: [PerformanceSong]
    let activeSongId: UUID?

    init(_ session: Session) {
        name = session.name
        songs = session.songs
        activeSongId = session.activeSongId
    }

    var activeSong: PerformanceSong? { songs.first { $0.id == activeSongId } }
}

private struct SessionHeader: View {
    let store: SessionStore
    let freeKey: String?
    var editing = false

    var body: some View {
        ActiveSongBanner(presets: SessionPresets(store.currentSession), freeKey: freeKey, editing: editing)
    }
}

private struct ActiveSongBanner: View {
    let presets: SessionPresets
    var freeKey: String?
    var editing = false
    private let midi = MIDIEngine.shared
    private var recalled: PerformanceSong? { PerformanceCoordinator.shared.lastRecalledSong }
    private var pending: Bool { presets.activeSong?.needsRecall(after: recalled) ?? false }
    private var liveSong: PerformanceSong? {
        if recalled?.id == presets.activeSongId { return presets.activeSong }
        return recalled ?? presets.activeSong
    }

    var body: some View {
        Group {
            if editing {
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 12) {
                        title.frame(minWidth: 160, idealWidth: 220)
                        details
                    }
                    VStack(alignment: .leading, spacing: 8) {
                        title
                        details
                    }
                }
            } else {
                HStack(spacing: 12) {
                    title
                    details
                }
            }
        }
        // Let titles truncate instead of shrinking the toolbar and moving
        // Panic and the live faders when a shorter title is recalled.
        .lineLimit(1, reservesSpace: true)
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("performance.current")
    }

    private var title: some View {
        let heading = liveSong.map { song in
            PresetTitles(presets.songs.lazy.map(\.songName)).heading(song.name, in: song.songName)
        }
        return VStack(alignment: .leading, spacing: 2) {
            Text(pending ? "Tap a preset to apply" : heading?.secondary ?? presets.name)
                .panelFont(.footnote.weight(.medium))
                .foregroundStyle(pending ? ThemeColors.stage.accentInk : ThemeColors.stage.secondaryText)
            Text(heading?.primary ?? "No preset selected")
                .panelFont(.title2.bold())
                .foregroundStyle(ThemeColors.stage.primaryText)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    @ViewBuilder private var details: some View {
        if let song = liveSong {
            HStack(spacing: 12) {
                data(freeKey == nil ? "Key" : "Free", freeKey ?? key(midi.currentChordRootNote),
                     spoken: spokenKey(midi.currentChordRootNote))
                if midi.currentTransposeSemitones != 0 && freeKey == nil {
                    data("Play", key(midi.currentRootNote), spoken: spokenKey(midi.currentRootNote))
                    if editing {
                        data("Shift", String(format: "%+d ST", midi.currentTransposeSemitones),
                             spoken: "\(midi.currentTransposeSemitones) semitones")
                    }
                }
                if song.bpm != nil || pending { data("BPM", String(midi.currentBPM)) }
                if editing { data("Filter", midi.isScaleFilterEnabled ? midi.filterMode.rawValue : "Off") }
            }
        }
    }

    private func key(_ note: Int) -> String {
        (NoteName(rawValue: note)?.musicalName ?? "?") + (midi.currentScaleType == .minor ? "m" : "")
    }

    private func spokenKey(_ note: Int) -> String {
        "\(NoteName(rawValue: note)?.spokenName ?? "unknown") \(midi.currentScaleType.rawValue)"
    }

    private func data(_ label: String, _ value: String, spoken: String? = nil) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(label).panelFont(.caption.weight(.medium)).foregroundStyle(ThemeColors.stage.secondaryText)
                .dynamicTypeSize(...DynamicTypeSize.xLarge)
            Text(value)
                .accessibilityLabel(spoken ?? value)
                .panelFont(.system(.body, design: .monospaced, weight: .bold))
                .dynamicTypeSize(...DynamicTypeSize.xxxLarge)
                .foregroundStyle(ThemeColors.stage.primaryText)
        }
        .frame(minWidth: 36)
        .fixedSize(horizontal: true, vertical: false)
    }
}

// MARK: - Presets

private struct SessionPresetGrid: View {
    let presets: SessionPresets
    let editing: Bool
    let store: SessionStore
    let coordinator: PerformanceCoordinator
    @Binding var editingPreset: PerformanceSong?
    @Binding var showingNewPresetEditor: Bool

    var body: some View {
        SongGridView(
            songs: presets.songs,
            titles: PresetTitles(presets.songs.lazy.map(\.songName)),
            activeSongId: presets.activeSongId,
            guitar: presets.activeSong?.bloom != nil,
            needsRecall: presets.activeSong?.needsRecall(after: coordinator.lastRecalledSong) ?? false,
            isFreeModeEnabled: coordinator.isFreeModeEnabled,
            freeModeRootNote: coordinator.freeModeRootNote,
            isEditMode: editing,
            onSelectSong: { song in
                UIImpactFeedbackGenerator(style: .medium).impactOccurred()
                coordinator.activateSong(song)
            },
            onEditSong: { editingPreset = $0 },
            onAddSong: { showingNewPresetEditor = true },
            onMoveSong: { store.moveSong(from: $0, to: $1) }
        )
    }
}

private struct SongGridView: View {
    let songs: [PerformanceSong]
    let titles: PresetTitles
    let activeSongId: UUID?
    let guitar: Bool
    let needsRecall: Bool
    let isFreeModeEnabled: Bool
    let freeModeRootNote: Int
    let isEditMode: Bool
    let onSelectSong: (PerformanceSong) -> Void
    let onEditSong: (PerformanceSong) -> Void
    let onAddSong: () -> Void
    let onMoveSong: (Int, Int) -> Void

    @State private var draggingSongId: UUID?
    @State private var isReorderMode = false

    var body: some View {
        if isEditMode {
            VStack(alignment: .leading, spacing: 12) {
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 8) {
                        PanelTitle("Presets")
                        Spacer(minLength: 0)
                        editActions
                    }
                    VStack(alignment: .leading, spacing: 8) {
                        PanelTitle("Presets")
                        HStack(spacing: 8) { editActions }
                            .dynamicTypeSize(...DynamicTypeSize.accessibility1)
                    }
                }
                if songs.isEmpty {
                    Text("Use New to save a key, tempo and mix for a song or section.")
                        .panelFont(.subheadline)
                        .foregroundStyle(ThemeColors.setup.secondaryText)
                } else {
                    Text(isReorderMode ? "Drag a preset to move it." : "Tap to play. Use the pencil or hold a preset to edit it.")
                        .panelFont(.subheadline)
                        .foregroundStyle(ThemeColors.setup.secondaryText)
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 162), spacing: 10)], spacing: 10) {
                        ForEach(Array(songs.enumerated()), id: \.element.id) { index, song in
                            editPad(song, index: index)
                        }
                    }
                }
            }
            .padding(14)
        } else if songs.isEmpty {
            ContentUnavailableView("No presets", systemImage: "square.grid.2x2", description: Text("Choose Edit, then New to set up your first preset."))
        } else {
            PerformanceGrid(items: songs, active: activeSongId, guitar: guitar) { index, song in
                button(song, index: index)
            }
        }
    }

    @ViewBuilder
    private var editActions: some View {
        if songs.count > 1 {
            Button(isReorderMode ? "Done" : "Reorder") {
                isReorderMode.toggle()
                draggingSongId = nil
            }
            .buttonStyle(PanelButtonStyle(isReorderMode ? .lit : .secondary))
            .accessibilityIdentifier("edit.reorder")
        }
        Button(action: onAddSong) { Label("New", systemImage: "plus") }
            .buttonStyle(PanelButtonStyle(.primary))
            .accessibilityLabel("New preset")
            .accessibilityIdentifier("edit.new")
    }

    private func editingLabel(_ song: PerformanceSong) -> String {
        guard let title = song.songName, !title.isEmpty, title != song.name else { return song.name }
        return "\(song.name) in \(title)"
    }

    @ViewBuilder
    private func editPad(_ song: PerformanceSong, index: Int) -> some View {
        if isReorderMode {
            pad(song, index: index)
                .frame(height: 132)
                .contentShape(Rectangle())
                .onDrag {
                    draggingSongId = song.id
                    return NSItemProvider(object: song.id.uuidString as NSString)
                }
                .onDrop(of: [.text], delegate: SongDropDelegate(
                    song: song, songs: songs, draggingSongId: $draggingSongId,
                    isReorderMode: isReorderMode, onMoveSong: onMoveSong
                ))
                .accessibilityElement(children: .combine)
                .accessibilityIdentifier("reorder.\(index + 1)")
                .accessibilityLabel("Move \(editingLabel(song))")
                .accessibilityValue("Position \(index + 1) of \(songs.count)")
                .accessibilityAdjustableAction { direction in
                    let target = index + (direction == .increment ? 1 : -1)
                    if songs.indices.contains(target) { onMoveSong(index, target) }
                }
        } else {
            ZStack(alignment: .topTrailing) {
                button(song, index: index)
                    .highPriorityGesture(LongPressGesture(minimumDuration: 0.5).onEnded { _ in
                        UIImpactFeedbackGenerator(style: .heavy).impactOccurred()
                        onEditSong(song)
                    })
                Button { onEditSong(song) } label: {
                    Image(systemName: "pencil")
                        .panelFont(.body.weight(.semibold))
                        .foregroundStyle(song.id == activeSongId && !needsRecall ? ThemeColors.setup.padText : ThemeColors.setup.detailText)
                        .frame(width: 44, height: 44)
                }
                .buttonStyle(PressFeedback())
                .accessibilityLabel("Edit \(editingLabel(song))")
                .accessibilityIdentifier("preset.\(index + 1).edit")
            }
            .frame(height: 132)
        }
    }

    private func button(_ song: PerformanceSong, index: Int) -> some View {
        let key = isFreeModeEnabled && song.id == activeSongId && !needsRecall
            ? "Free key \(NoteName(rawValue: freeModeRootNote)?.spokenName ?? song.spokenKey)"
            : song.spokenKey
        return Button { onSelectSong(song) } label: { pad(song, index: index) }
            .buttonStyle(PressFeedback())
            .accessibilityLabel([song.songName, song.name, key, song.bpm.map { "\($0) BPM" }]
                .compactMap { $0 }.joined(separator: ", "))
            .accessibilityValue(needsRecall && song.id == activeSongId ? "Tap to apply" : "")
            .accessibilityAddTraits(song.id == activeSongId && !needsRecall ? .isSelected : [])
            .accessibilityIdentifier("preset.\(index + 1)")
    }

    private func pad(_ song: PerformanceSong, index: Int) -> some View {
        PresetPad(number: index + 1, title: titles.heading(song.name, in: song.songName),
                  key: song.musicalKey, bpm: song.bpm,
                  playedKey: song.transposeEnabled ? song.playedKey : nil,
                  freeKey: isFreeModeEnabled && song.id == activeSongId && !needsRecall ? NoteName(rawValue: freeModeRootNote)?.musicalName : nil,
                  isActive: song.id == activeSongId && !needsRecall, editing: isEditMode, reordering: isReorderMode,
                  pending: song.id == activeSongId && needsRecall)
    }
}

/// The scroll view is only active when all the pads will not fit at a playable size.
/// Scroll just enough to reveal a selection made by a pedal or remote.
struct PerformanceGrid<Item: Identifiable, Content: View>: View {
    let items: [Item]
    let active: Item.ID?
    var guitar = false
    @ViewBuilder let content: (Int, Item) -> Content

    var body: some View {
        GeometryReader { proxy in
            // In pads-only mode the whole surface spans the hinge. Each bank
            // scrolls on its own side, retaining the setlist's cue numbers.
            if let fold = StageDivision(proxy) {
                let middle = (items.count + 1) / 2
                let layout = fold.stacked ? AnyLayout(VStackLayout(spacing: fold.gap)) : AnyLayout(HStackLayout(spacing: fold.gap))
                layout {
                    bank(items[..<middle])
                        .frame(width: fold.stacked ? nil : fold.start, height: fold.stacked ? fold.start : nil)
                    bank(items[middle...])
                }
            } else {
                bank(items[...])
            }
        }
    }

    private func bank(_ cues: ArraySlice<Item>) -> some View {
        GeometryReader { proxy in
            let metrics = PresetGridMetrics(count: cues.count, size: proxy.size, guitar: guitar)
            let margin = guitar ? metrics.inset : 0
            ScrollViewReader { scroll in
                ScrollView {
                    LazyVGrid(columns: Array(repeating: GridItem(.flexible(minimum: 1), spacing: metrics.gap), count: metrics.columns),
                              spacing: metrics.gap) {
                        ForEach(Array(cues.enumerated()), id: \.element.id) { index, item in
                            content(cues.startIndex + index, item).frame(height: metrics.cellHeight)
                        }
                    }
                    .padding(.horizontal, metrics.inset)
                    .padding(.vertical, metrics.inset - margin)
                    .background(LiveScrollTouches())
                    .frame(minHeight: max(0, proxy.size.height - margin * 2))
                }
                .padding(.vertical, margin)
                .scrollBounceBehavior(.basedOnSize)
                .onChange(of: active, initial: true) { _, id in
                    if let id, cues.contains(where: { $0.id == id }) { scroll.scrollTo(id) }
                }
                // A change of shape can clip the selected row even when the
                // number of rows and columns stays the same.
                .onChange(of: proxy.size) {
                    if let active, cues.contains(where: { $0.id == active }) {
                        scroll.scrollTo(active, anchor: guitar ? .top : .center)
                    }
                }
            }
            // A new column count can move a cue to an entirely different
            // row. Reveal it in the new grid instead of restoring the old
            // scroll offset when the phone unfolds.
            .id(guitar ? metrics.columns : 0)
        }
    }
}

struct PresetPad: View {
    let number: Int
    let title: PresetTitles.Heading
    let key: String?
    let bpm: Int?
    var playedKey: String?
    var freeKey: String?
    let isActive: Bool
    var editing = false
    var reordering = false
    var pending = false

    private var palette: ThemeColors { editing ? .setup : .stage }
    private var ink: Color { isActive ? palette.padText : palette.primaryText }
    private var secondary: Color {
        if isActive { return palette.padText }
        return palette.secondaryText
    }

    var body: some View {
        GeometryReader { proxy in
            let small = proxy.size.width < 180 || proxy.size.height < 124
            let short = proxy.size.height < 96
            // A long song can borrow space around the section name. Keep the
            // pad and its key and tempo fixed when the active indicator moves.
            let contextLines = proxy.size.height >= (small ? 104 : 140) ? 3 : 2
            let size = min(proxy.size.width * 0.16, proxy.size.height * 0.24)
            VStack(alignment: .leading, spacing: 0) {
                HStack(alignment: .firstTextBaseline, spacing: 4) {
                    Text(String(format: "%02d", number))
                        .font(TEFonts.mono(12, weight: .semibold))
                        .fixedSize()
                    if let context = title.secondary {
                        Text(context)
                            .panelFont(.system(size: small ? 12 : 14, weight: .medium))
                            .lineLimit(short ? 1 : contextLines)
                            .allowsTightening(true)
                            .minimumScaleFactor(0.92)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    } else {
                        Spacer(minLength: 0)
                    }
                    if reordering {
                        Image(systemName: "line.3.horizontal")
                    } else if editing {
                        Color.clear.frame(width: 28, height: 1)
                    } else if pending {
                        Image(systemName: "arrow.clockwise").panelFont(.footnote.bold()).foregroundStyle(palette.accentInk)
                    } else if isActive {
                        Image(systemName: "speaker.wave.2.fill").panelFont(.footnote)
                            .dynamicTypeSize(...DynamicTypeSize.xxLarge)
                    }
                }
                .foregroundStyle(secondary)
                .layoutPriority(1)
                Text(title.primary)
                    .font(TEFonts.display(editing ? 21 : max(18, min(44, size)), weight: .bold))
                    .tracking(-0.4)
                    .lineLimit(short ? 1 : 2)
                    .minimumScaleFactor(0.7)
                    .multilineTextAlignment(.leading)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
                ViewThatFits(in: .horizontal) {
                    padMetadata(compact: false)
                    padMetadata(compact: true)
                }
                .layoutPriority(1)
            }
            .foregroundStyle(ink)
            .padding(.horizontal, small ? 10 : 14)
            .padding(.vertical, short ? 5 : (small ? 10 : 14))
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(isActive ? palette.selectedPad : palette.idlePad, in: .rect(cornerRadius: ThemeStyle.radius(12)))
            .overlay {
                RoundedRectangle(cornerRadius: ThemeStyle.radius(12))
                    .strokeBorder(pending ? palette.accentInk : (isActive ? palette.padOutline : palette.border),
                                  lineWidth: pending ? 2 : palette.borderWidth)
            }
        }
    }

    private func padMetadata(compact: Bool) -> some View {
        HStack(spacing: 6) {
            if let freeKey {
                Text("Free \(freeKey)")
            } else if let key {
                Text(key).lineLimit(compact && key.count > 9 ? 2 : 1)
                if let playedKey { Text("Play \(playedKey)") }
            }
            if let bpm {
                Spacer(minLength: 0)
                Text(compact ? "\(bpm)" : "\(bpm) BPM")
            }
        }
        .foregroundStyle(secondary)
        .font(TEFonts.mono(compact ? 11 : 13, weight: .semibold))
        .lineLimit(1)
        .minimumScaleFactor(0.8)
    }
}

// MARK: - Song Drop Delegate

struct SongDropDelegate: DropDelegate {
    let song: PerformanceSong
    let songs: [PerformanceSong]
    @Binding var draggingSongId: UUID?
    let isReorderMode: Bool

    var onMoveSong: ((Int, Int) -> Void)?

    func performDrop(info: DropInfo) -> Bool {
        draggingSongId = nil
        return true
    }

    func dropEntered(info: DropInfo) {
        guard isReorderMode,
              let draggingId = draggingSongId,
              draggingId != song.id,
              let fromIndex = songs.firstIndex(where: { $0.id == draggingId }),
              let toIndex = songs.firstIndex(where: { $0.id == song.id }) else {
            return
        }

        // Haptic feedback
        let generator = UIImpactFeedbackGenerator(style: .light)
        generator.impactOccurred()

        onMoveSong?(fromIndex, toIndex)
    }

    func dropUpdated(info: DropInfo) -> DropProposal? {
        guard isReorderMode else { return DropProposal(operation: .cancel) }
        return DropProposal(operation: .move)
    }
}

// MARK: - Status and layout

private struct PerformanceStatusBar: View {
    var audioEngine: AudioEngine
    var midiEngine: MIDIEngine
    var remoteHost: KeyframeRemoteHost
    let book: StageDivision?

    private var failedPluginCount: Int {
        audioEngine.channelStrips.reduce(0) { $0 + $1.failedSlots.count }
    }

    var body: some View {
        ViewThatFits(in: .horizontal) {
            if let book {
                HStack(spacing: book.gap) {
                    HStack(spacing: 12) {
                        audioStatus
                        SetlistNotice()
                    }
                    .frame(width: book.start - 16)
                    HStack(spacing: 12) {
                        otherStatus
                        Spacer(minLength: 0)
                        load
                    }
                }
            }
            HStack(spacing: 18) {
                audioStatus
                otherStatus
                SetlistNotice()
                load
            }
            // Choose the same row count with and without a feedback warning.
            .frame(minWidth: audioEngine.channelStrips.contains { $0.kind == .audioInput } ? 680 : 0)
            VStack(spacing: 5) {
                HStack(spacing: 6) {
                    audioStatus
                    Spacer(minLength: 0)
                    load
                }
                HStack(spacing: 12) {
                    otherStatus
                    SetlistNotice()
                }
            }
        }
        .font(TEFonts.mono(11, weight: .semibold))
        .foregroundStyle(ThemeColors.stage.secondaryText)
        .lineLimit(1)
        .padding(.horizontal, 16)
        .padding(.vertical, 9)
        .background(ThemeColors.stage.sectionBackground)
    }

    private var audioStatus: some View {
        HStack(spacing: 6) {
            if audioEngine.isRunning, let warning = audioEngine.liveInputWarning {
                // Instruments keep playing. Use the existing footer so a route change
                // cannot resize a fader in the middle of a drag.
                Text("\(Image(systemName: "mic.slash.fill"))  \(warning.stageLabel)")
                    .panelFont(.system(size: 12, weight: .bold))
                    .foregroundStyle(ThemeColors.stage.accentText)
                    .padding(.horizontal, 6)
                    .background {
                        RoundedRectangle(cornerRadius: ThemeStyle.radius(4)).fill(ThemeColors.stage.accent).padding(.vertical, -2)
                    }
                    .accessibilityLabel(warning.detail)
                    .accessibilityIdentifier(warning.identifier)
            } else {
                Circle().fill(audioEngine.isRunning ? ThemeColors.stage.success : ThemeColors.stage.error).frame(width: 7, height: 7)
                Text(audioEngine.isRunning ? "Audio on" : "Audio off")
            }
            if failedPluginCount > 0 {
                Text("\(failedPluginCount) failed").foregroundStyle(ThemeColors.stage.error)
                    .accessibilityLabel(failedPluginCount == 1 ? "1 plugin failed" : "\(failedPluginCount) plugins failed")
            }
        }
        .frame(height: 14)
    }

    private var otherStatus: some View {
        Group {
            MIDIInputStatus(engine: midiEngine)
            Text("\(midiEngine.currentBPM) BPM").frame(minWidth: 47, alignment: .leading)
            HStack(spacing: 5) {
                Circle().fill(remoteHost.isAdvertising ? ThemeColors.stage.success : ThemeColors.stage.secondaryText).frame(width: 6, height: 6)
                Text("Remote \(remoteHost.connectedDeviceCount)")
            }
        }
    }

    private var load: some View {
        let percent = Int(audioEngine.cpuUsage)
        let value = percent == 100 ? "≥100%" : "\(percent)%"
        return Text(audioEngine.isRunning ? "CPU \(value)" : "CPU —")
            .foregroundStyle(audioEngine.isRunning && percent > 80 ? ThemeColors.stage.error : ThemeColors.stage.secondaryText)
            .frame(minWidth: 62, alignment: .trailing)
            .accessibilityLabel("App CPU")
            .accessibilityValue(audioEngine.isRunning ? "\(value) of one core" : "Not measuring")
            .accessibilityIdentifier("performance.cpu")
    }
}

/// Only this small status view observes incoming MIDI. One delayed update resets
/// the lamp after the last packet, even when the audio engine is idle.
private struct MIDIInputStatus: View {
    var engine: MIDIEngine
    @State private var active = false

    var body: some View {
        let last = engine.lastActivity
        let count = engine.connectedSources.count
        let failed = engine.startupFailure != nil
        let countLabel = count == 1 ? "1 MIDI input" : "\(count) MIDI inputs"
        HStack(spacing: 5) {
            Circle().fill(failed ? ThemeColors.stage.warning : (active ? ThemeColors.stage.accentInk : ThemeColors.setup.secondaryText))
                .frame(width: 6, height: 6)
                .accessibilityHidden(true)
            Text(failed ? "MIDI !" : "MIDI \(count)")
                .foregroundStyle(failed ? ThemeColors.stage.warning : ThemeColors.stage.secondaryText)
                .accessibilityLabel(failed ? "MIDI unavailable" : countLabel)
                .accessibilityValue(failed ? "See MIDI input in Settings" : (active ? "Receiving" : "Idle"))
                .accessibilityIdentifier("performance.midi")
        }
        .task(id: last) {
            let remaining = (last?.timeIntervalSinceNow ?? -1) + 1
            guard remaining > 0 else { active = false; return }
            active = true
            do { try await Task.sleep(for: .seconds(min(1, remaining))) }
            catch { return }
            active = false
        }
    }
}

enum PerformanceSplit {
    static func stacks(size: CGSize, guitar: Bool) -> Bool {
        if guitar, size.width < 740, size.height >= 400, size.height >= size.width * 0.8 { return true }
        return size.width < 1_100 && size.height > size.width
    }

    /// Give a new guitar rig enough space for the whole bank where possible.
    /// A saved user adjustment always wins when the divider is available.
    static func defaultRatio(available: CGFloat, stacked: Bool, guitarChannels: Int) -> Double {
        guard !stacked, available > 0, (2...7).contains(guitarChannels) else { return 0.6 }
        let bank = 8 + CGFloat(guitarChannels) * 72
        guard bank <= available * 0.7 else { return 0.6 }
        return min(0.6, 1 - (bank + 1) / available)
    }

    /// A compact strip can have four 44-point controls including Retry and
    /// a 16-point readout. Reduce its four gaps and inner/outer padding first.
    static func stripSpacing(height: CGFloat) -> CGFloat {
        if height >= 350 { return 10 }
        return min(4, max(1, ((height - (4 * 44 + 16)) / 9).rounded(.down)))
    }

    static func limits(available: CGFloat, stacked: Bool) -> ClosedRange<Double> {
        guard available > 0 else { return 0.5...0.5 }
        // Reserve room for at least one usable channel and one pad at every split.
        let low = min(0.5, max(0.3, 144 / available))
        let high = max(low, min(0.8, 1 - (stacked ? 234 : 116) / available))
        return low...high
    }
}

struct DraggableDivider: View {
    @Binding var splitRatio: Double
    let stacked: Bool
    let available: CGFloat
    let limits: ClosedRange<Double>
    @GestureState private var isDragging = false
    @State private var dragStartRatio: Double?

    private var ratio: Double { min(max(splitRatio, limits.lowerBound), limits.upperBound) }

    var body: some View {
        ZStack {
            Rectangle().fill(ThemeColors.stage.border)
                .frame(width: stacked ? nil : 1, height: stacked ? 1 : nil)
            Capsule()
                .fill(isDragging ? ThemeColors.stage.accentInk : ThemeColors.stage.secondaryText)
                .frame(width: stacked ? 52 : 5, height: stacked ? 5 : 52)
        }
        .frame(width: stacked ? nil : 44, height: stacked ? 44 : nil)
        .contentShape(Rectangle())
        .gesture(DragGesture(minimumDistance: 0, coordinateSpace: .global)
            .updating($isDragging) { _, state, _ in state = true }
            .onChanged { gesture in
                if dragStartRatio == nil {
                    dragStartRatio = ratio
                    UIImpactFeedbackGenerator(style: .light).impactOccurred()
                }
                let translation = stacked ? gesture.translation.height : gesture.translation.width
                setRatio((dragStartRatio ?? ratio) + translation / max(1, available))
            }
            .onEnded { _ in
                dragStartRatio = nil
                UIImpactFeedbackGenerator(style: .light).impactOccurred()
            })
        .onChange(of: isDragging) { if !isDragging { dragStartRatio = nil } }
        .accessibilityElement()
        .accessibilityLabel("Preset area")
        .accessibilityValue("\(Int((ratio * 100).rounded()))%")
        .accessibilityAdjustableAction { direction in
            setRatio(ratio + (direction == .increment ? 0.05 : -0.05))
        }
        .accessibilityIdentifier("performance.split")
    }

    private func setRatio(_ proposed: Double) {
        splitRatio = min(max(proposed, limits.lowerBound), limits.upperBound)
    }
}

// MARK: - Loading

struct LoadingScreen: View {
    let progress: String
    let onContinueWithout: () -> Void

    var body: some View {
        VStack(spacing: 24) {
            KeyframeWordmark()
            ProgressView().tint(ThemeColors.stage.accentInk)
            Text(progress.isEmpty ? "Preparing audio…" : progress)
                .panelFont(.body)
                .foregroundStyle(ThemeColors.stage.secondaryText)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 420)
            if !progress.isEmpty {
                Button("Continue without remaining plugins", action: onContinueWithout)
                    .buttonStyle(PanelButtonStyle(.live))
                    .accessibilityHint("Skips plugins that have not loaded yet")
                    .accessibilityIdentifier("loading.skip")
            }
        }
        .padding()
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(ThemeColors.stage.windowBackground.ignoresSafeArea())
    }
}

// MARK: - Array Extension

extension Array {
    subscript(safe index: Int) -> Element? {
        indices.contains(index) ? self[index] : nil
    }
}

// MARK: - Preview

#Preview {
    PerformanceView()
}
