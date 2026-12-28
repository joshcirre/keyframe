import SwiftUI
import AVFoundation
import AudioToolbox

private struct PluginPresentation: Identifiable {
    let id: UUID
    let title: String
    let controller: UIViewController
}

/// These controls edit the live strip. Closing the panel leaves that mix in place.
struct ChannelDetailView: View {
    private enum Page: String { case sound = "Sound", midi = "MIDI", mapping = "Mapping" }
    private enum LearnTarget { case cc, note }

    @Environment(\.dismiss) private var dismiss
    @Environment(\.dynamicTypeSize) private var typeSize
    @Bindable var channel: ChannelStrip
    @Binding var config: ChannelConfiguration
    var onDelete: (() -> Void)?

    @State private var pluginManager = AUv3HostManager.shared
    @State private var midiEngine = MIDIEngine.shared
    @State private var audioEngine = AudioEngine.shared
    @State private var page: Page = .sound
    @State private var showingInstrumentPicker = false
    @State private var showingEffectPicker = false
    @State private var showingParameterPicker = false
    @State private var showingDeleteConfirmation = false
    @State private var effectToRemove: PluginConfiguration?
    @State private var pluginPresentation: PluginPresentation?
    @State private var effectControlTarget: EffectControlTarget?
    @State private var pluginMessage: String?
    @State private var learning: LearnTarget?
    // Before a message is learned, the model represents both None and All sources as nil.
    @State private var choseAllControllers = false
    @State private var waitingForEditor: (plugin: UUID, request: UUID)?
    @FocusState private var editingName: Bool

    private var pages: [Page] {
        if config.kind != .instrument { return [.sound] }
        return channel.isInstrumentLoaded ? [.sound, .midi, .mapping] : [.sound, .midi]
    }

    var body: some View {
        VStack(spacing: 0) {
            EditorHeader(title: config.kind == .instrument ? "Instrument channel" : "Audio channel",
                         confirmTitle: "Close") { dismiss() }
            if pages.count > 1 {
                EditorTabs(selection: $page, pages: pages) { $0.rawValue }
            }
            GeometryReader { proxy in
                ScrollViewReader { reader in
                    ScrollView {
                        VStack(alignment: .leading, spacing: 16) {
                            switch page {
                            case .sound: sound(wide: proxy.size.width >= 770)
                            case .midi: midiSection
                            case .mapping: ccMappingSection
                            }
                        }
                        .padding(proxy.size.width < 470 ? 12 : 20)
                        .frame(maxWidth: page == .sound ? 1040 : 740)
                        .frame(maxWidth: .infinity)
                    }
                    .id(page)
                    .scrollDismissesKeyboard(.interactively)
                    .scrollBounceBehavior(.basedOnSize)
                    .onChange(of: channel.failedSlots.map(\.id)) { old, _ in
                        // On a short display the closed AU sheet can leave
                        // the explanation and Retry below the visible area.
                        guard page == .sound, !editingName else { return }
                        if let lost = channel.failedSlots.first(where: {
                            !old.contains($0.id) && $0.status == .failed(.disconnected)
                        }) {
                            reader.scrollTo(lost.id, anchor: .center)
                        }
                    }
                }
            }
        }
        .foregroundStyle(ThemeColors.editor.ink)
        .background(ThemeColors.editor.canvas)
        .tint(ThemeColors.editor.accent)
        .onChange(of: page) {
            waitingForEditor = nil
            stopLearning()
            editingName = false
        }
        .onChange(of: showingInstrumentPicker || showingEffectPicker || effectControlTarget != nil
                  || showingDeleteConfirmation || effectToRemove != nil) { _, presenting in
            if presenting { waitingForEditor = nil }
        }
        .onChange(of: pages) { _, pages in
            if !pages.contains(page) { page = .sound }
        }
        .onChange(of: channel.loadedSlotIDs) { _, loaded in
            if let request = waitingForEditor, !loaded.contains(request.plugin) { waitingForEditor = nil }
            if let sheet = pluginPresentation, !loaded.contains(sheet.id) { pluginPresentation = nil }
            if let target = effectControlTarget, !loaded.contains(target.id) { effectControlTarget = nil }
            if !channel.isInstrumentLoaded { showingParameterPicker = false }
        }
        .sheet(isPresented: $showingInstrumentPicker) {
            PluginBrowserView(mode: .instrument, onSelect: loadInstrument)
        }
        .sheet(isPresented: $showingEffectPicker) {
            PluginBrowserView(mode: .effect, onSelect: loadEffect)
        }
        .sheet(item: $pluginPresentation, onDismiss: {
            SessionStore.shared.syncPluginStateFromAudioEngine()
            SessionStore.shared.saveCurrentSession()
        }) { plugin in
            PluginUIHostView(viewController: plugin.controller, title: plugin.title)
                .onDisappear { SessionStore.shared.useCurrentSound(ofSlot: plugin.id, in: channel) }
                .presentationSizing(.page)
        }
        .sheet(isPresented: $showingParameterPicker) {
            ParameterPickerView(parameters: channel.getInstrumentParameters()) { cc, address, name in
                channel.addCCMapping(cc: cc, parameterAddress: address, parameterName: name)
                config.ccParameterMappings = channel.ccParameterMappings
                SessionStore.shared.saveCurrentSession()
                showingParameterPicker = false
            }
        }
        .sheet(item: $effectControlTarget) { target in
            EffectControlBindingEditor(
                channelId: config.id, pluginId: target.id, pluginName: target.plugin.name,
                parameters: channel.effectIndex(id: target.id).map(channel.getEffectParameters) ?? []
            )
        }
        .alert("Plugin", isPresented: .init(get: { pluginMessage != nil }, set: { if !$0 { pluginMessage = nil } })) {
            Button("OK", role: .cancel) {}
        } message: { Text(pluginMessage ?? "") }
        .alert("Remove effect?", isPresented: .init(
            get: { effectToRemove != nil }, set: { if !$0 { effectToRemove = nil } }
        ), presenting: effectToRemove) { effect in
            Button("Cancel", role: .cancel) {}
            Button("Remove", role: .destructive) { removeEffect(effect) }
        } message: { effect in
            Text("Remove \(displayName(effect)) and its MIDI controls from \(config.name)?")
        }
        .alert("Delete channel?", isPresented: $showingDeleteConfirmation) {
            Button("Cancel", role: .cancel) {}
            Button("Delete channel", role: .destructive) {
                onDelete?()
                dismiss()
            }
        } message: {
            Text("This removes \(config.name), its plugins and its settings. You can’t undo this.")
        }
        .onAppear { audioEngine.refreshAudioRouteInfo() }
        .onDisappear {
            waitingForEditor = nil
            stopLearning()
        }
    }

    // MARK: - Sound

    @ViewBuilder
    private func sound(wide: Bool) -> some View {
        if wide {
            HStack(alignment: .top, spacing: 16) {
                VStack(alignment: .leading, spacing: 16) {
                    source
                    mixerSection
                }
                effectsSection
            }
        } else {
            source
            mixerSection
            effectsSection
        }
        if onDelete != nil {
            Button(role: .destructive) { showingDeleteConfirmation = true } label: {
                Label("Delete channel", systemImage: "trash")
            }
            .buttonStyle(PanelButtonStyle(.destructive))
            .accessibilityIdentifier("channel.delete")
        }
    }

    private var source: some View {
        VStack(alignment: .leading, spacing: 12) {
            PanelTitle("Channel name")
            TextField("Name", text: $config.name)
                .editorField(focused: editingName)
                .focused($editingName)
                .submitLabel(.done)
                .accessibilityLabel("Channel name")
                .accessibilityIdentifier("channel.name")
            Divider()
            if config.kind == .instrument { instrumentSection } else { audioInputSection }
        }
        .editorPanel()
    }

    @ViewBuilder
    private var instrumentSection: some View {
        PanelTitle("Instrument")
        if let name = channel.loadingInstrumentName {
            HStack(spacing: 8) {
                ProgressView().controlSize(.small)
                Text("Loading \(name)…").panelFont(.subheadline)
            }
            .accessibilityElement(children: .combine)
            .accessibilityIdentifier("instrument.loading")
        }
        if let instrument = config.instrument {
            pluginName(instrument)
            HStack(spacing: 8) {
                editorButton(instrument, instrument: true)
                Button("Change") { showingInstrumentPicker = true }
                    .buttonStyle(PanelButtonStyle())
                    .accessibilityIdentifier("channel.instrument")
            }
            pluginFailure(instrument)
        } else {
            Button { showingInstrumentPicker = true } label: {
                Label("Choose instrument", systemImage: "pianokeys")
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(PanelButtonStyle(.primary))
            .accessibilityIdentifier("channel.instrument")
        }
        Divider()
        Button { page = .midi } label: {
            HStack(spacing: 10) {
                VStack(alignment: .leading, spacing: 3) {
                    Text(inputTitle)
                        .panelFont(.subheadline.bold())
                        .foregroundStyle((config.bloomSlot == nil && (padInput?.notice.isWarning ?? (config.midiSourceName == "__none__" || inputOffline)))
                                         ? ThemeColors.editor.accent : ThemeColors.editor.ink)
                    Text(inputSummary)
                        .panelFont(.subheadline)
                        .foregroundStyle(ThemeColors.editor.secondary)
                }
                Spacer(minLength: 4)
                Image(systemName: "chevron.right").panelFont(.footnote)
            }
            .multilineTextAlignment(.leading)
            .frame(minHeight: 44)
            .contentShape(Rectangle())
        }
        .buttonStyle(PressFeedback())
        .accessibilityIdentifier("channel.routing")
    }

    private var inputOffline: Bool { config.inputIsOffline(audio: audioEngine, midi: midiEngine) }

    private var padInput: ChannelConfiguration.PadRoute? { config.exclusivePadRoute(midi: midiEngine) }

    private func padHelp(_ route: ChannelConfiguration.PadRoute) -> String {
        let source = midiEngine.chordPadSourceName ?? "ChordPad"
        switch route {
        case .ready:
            return "\(source) uses the ChordPad map and channels in Settings."
        case .sourceNeeded:
            return "Choose a source in Settings → Scale & ChordPad."
        case .targetNeeded:
            return "\(source) is the ChordPad source. Turn on a target in MIDI or choose a different keyboard."
        case .mappingNeeded:
            if config.isSingleNoteTarget && !config.isChordPadTarget {
                return "Enable the secondary zone and map its notes in Settings → Scale & ChordPad."
            }
            return "Map buttons in Settings → Scale & ChordPad → Edit chord map."
        case .offline:
            return "Reconnect \(source) or change the ChordPad source in Settings."
        }
    }

    private var inputTitle: String {
        if let slot = config.bloomSlot { return "Bloom · Part \(slot)" }
        if let padInput { return padInput.notice.rawValue }
        if config.midiSourceName == "__none__" { return "MIDI input off" }
        return inputOffline ? "MIDI input offline" : "MIDI input"
    }

    private var inputSummary: String {
        if config.bloomSlot != nil { return "Follows the guitar when Bloom is on." }
        if let padInput { return padHelp(padInput) }
        if config.midiSourceName == "__none__" { return "Choose an input to play this instrument." }
        let name = config.midiSourceName ?? "All sources"
        let route = config.midiChannel == 0 ? "All channels" : "Channel \(config.midiChannel)"
        return "\(name) · \(route)"
    }

    @ViewBuilder
    private var audioInputSection: some View {
        TEPicker(label: "Audio input", selection: Binding(
            get: { config.audioInputPortUID ?? "__default__" },
            set: { newValue in
                guard audioEngine.channel(id: config.id) === channel else { return }
                let selectedID = newValue == "__default__" ? nil : newValue
                guard let selection = config.selectingAudioInput(selectedID, from: audioEngine.availableAudioInputs)
                else { return }
                // Save the UID and label together. Only the input picker requests the route.
                config = selection
                audioEngine.setPreferredAudioInput(portUID: selectedID)
            }
        ), orderedOptions: audioInputOptions)
        if audioEngine.inputChannelCount > 1 || config.inputJack != nil {
            inputJackPicker
        }
        Group {
            LabeledContent("Route", value: audioEngine.currentInputName)
            LabeledContent("Inputs", value: audioEngine.inputChannelCount > 0 ? "\(audioEngine.inputChannelCount)" : "None")
            LabeledContent("Output", value: audioEngine.currentOutputName)
        }
        .panelFont(.subheadline)
        .multilineTextAlignment(.trailing)
        if audioEngine.channelStrips.filter({ $0.kind == .audioInput }).count > 1 {
            EditorHelp("Audio channels share the interface. Each can use a different jack.")
        }
        if inputOffline {
            EditorHelp("The saved input is offline. Check the current route before playing.", color: ThemeColors.editor.accent)
        }
        if let warning = audioEngine.liveInputWarning, warning != .jack || channel.jackUnavailable {
            EditorHelp(warning.detail, color: ThemeColors.editor.danger)
                .accessibilityIdentifier("channel.inputWarning")
        }
    }

    private var inputJackPicker: some View {
        let port = audioEngine.currentInput
        var options: [(key: AudioInputJack?, value: String)] = [(nil, "Full input")]
        if let port, port.channelCount > 0 {
            for number in 1...port.channelCount {
                options.append((AudioInputJack(portID: port.id, number: number), "Input \(number) · Mono"))
            }
        }
        if let jack = config.inputJack, !jack.isAvailable(on: port) {
            options.append((jack, "Input \(jack.number) · Offline"))
        }
        return VStack(alignment: .leading, spacing: 6) {
            TEPicker(label: "Input jack", selection: Binding(
                get: { config.inputJack },
                set: { jack in
                    guard audioEngine.selectInputJack(jack, on: channel) else { return }
                    config.inputJack = jack
                }
            ), orderedOptions: options)
            .disabled(!audioEngine.canChangeInputSetup)
            if audioEngine.canChangeInputSetup {
                EditorHelp("Choose one jack to send it to both sides before effects. Full input keeps the interface mix.")
            } else {
                EditorHelp("Stop audio in Edit to choose one jack for mono guitar.")
            }
        }
    }

    private var audioInputOptions: [(key: String, value: String)] {
        var options = [("__default__", "Current · \(audioEngine.currentInputName)")]
        for input in audioEngine.availableAudioInputs.sorted(by: { $0.name < $1.name }) {
            let count = input.channelCount > 0 ? " (\(input.channelCount) in)" : ""
            options.append((input.id, input.name + count))
        }
        if let savedID = config.audioInputPortUID,
           !audioEngine.availableAudioInputs.contains(where: { $0.id == savedID }) {
            let name = config.audioInputDisplayName ?? "Saved input"
            options.append((savedID, "\(name) (offline)"))
        }
        return options
    }

    private var mixerSection: some View {
        VStack(spacing: 6) {
            HStack {
                PanelTitle("Volume")
                Spacer()
                Text("\(Int((channel.volume * 100).rounded()))%").panelFont(.headline.monospacedDigit())
            }
            TESlider(value: $channel.volume)
                .accessibilityIdentifier("channel.volume")
                .onChange(of: channel.volume) { _, newValue in
                    if config.volume != newValue { config.volume = newValue }
                }
            TEToggle(label: "Mute channel", isOn: Binding(
                get: { channel.isMuted },
                set: { channel.isMuted = $0; config.isMuted = $0 }
            ))
            .accessibilityIdentifier("channel.mute")
        }
        .editorPanel()
    }

    // MARK: - Effects

    private var effectsSection: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                PanelTitle("Effects")
                Spacer()
                Text("\(channel.effectSlots.count) / \(channel.maxEffects)").panelFont(.subheadline.monospacedDigit())
                    .foregroundStyle(ThemeColors.editor.secondary)
            }
            if channel.effectSlots.isEmpty {
                EditorHelp("Add effects in the order you want to hear them.")
            }
            ForEach(Array(config.effects.enumerated()), id: \.element.id) { index, effect in
                Divider()
                effectSlot(effect, index: index)
                pluginFailure(effect)
            }
            pendingEffects
            if channel.effectSlots.count < channel.maxEffects {
                Button { showingEffectPicker = true } label: {
                    Label("Add effect", systemImage: "plus").frame(maxWidth: .infinity)
                }
                .buttonStyle(PanelButtonStyle())
                .accessibilityIdentifier("channel.addEffect")
            }
        }
        .editorPanel()
    }

    private var pendingEffects: some View {
        ForEach(channel.effectSlots.filter { $0.status == .loading }) { slot in
            HStack {
                ProgressView().controlSize(.small)
                Text("Loading \(slot.name)…").panelFont(.subheadline)
            }
            .accessibilityElement(children: .combine)
            .accessibilityIdentifier("effect.loading")
        }
    }

    @ViewBuilder
    private func effectSlot(_ effect: PluginConfiguration, index: Int) -> some View {
        let slot = channel.effectSlots.first { $0.id == effect.id }
        let bypassed = slot?.isBypassed ?? effect.isBypassed
        HStack(spacing: 8) {
            Text(String(format: "%02d", index + 1))
                .font(TEFonts.mono(14, weight: .bold))
                .foregroundStyle(ThemeColors.editor.secondary)
            pluginName(effect)
            Spacer(minLength: 0)
            Button { effectToRemove = effect } label: { Image(systemName: "trash") }
                .buttonStyle(PanelButtonStyle(.destructive))
                .accessibilityLabel("Remove \(displayName(effect))")
                .accessibilityIdentifier("effect.\(index + 1).remove")
        }
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 8) {
                effectButtons(effect, index: index)
                Spacer(minLength: 0)
                bypassButton(effect, index: index, bypassed: bypassed)
            }
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 8) { effectButtons(effect, index: index) }
                bypassButton(effect, index: index, bypassed: bypassed)
            }
        }
    }

    @ViewBuilder
    private func effectButtons(_ effect: PluginConfiguration, index: Int) -> some View {
        editorButton(effect, instrument: false)
        Button("Controls") { effectControlTarget = EffectControlTarget(plugin: effect) }
            .buttonStyle(PanelButtonStyle())
            .accessibilityLabel("MIDI controls for \(displayName(effect))")
            .accessibilityIdentifier("effect.\(index + 1).controls")
    }

    private func bypassButton(_ effect: PluginConfiguration, index: Int, bypassed: Bool) -> some View {
        Button {
            guard let slotIndex = channel.effectIndex(id: effect.id) else { return }
            channel.setEffectBypassed(!bypassed, at: slotIndex)
            if let savedIndex = config.effects.firstIndex(where: { $0.id == effect.id }) {
                config.effects[savedIndex].isBypassed = !bypassed
            }
        } label: {
            Label(bypassed ? "Bypassed" : "On", systemImage: bypassed ? "power" : "power.circle.fill")
                .foregroundStyle(bypassed ? ThemeColors.editor.secondary : ThemeColors.editor.positive)
        }
        .buttonStyle(PanelButtonStyle())
        .disabled(channel.effectIndex(id: effect.id) == nil)
        .accessibilityLabel(bypassed ? "Enable \(displayName(effect))" : "Bypass \(displayName(effect))")
        .accessibilityValue(bypassed ? "Bypassed" : "On")
        .accessibilityIdentifier("effect.\(index + 1).bypass")
    }

    private func removeEffect(_ effect: PluginConfiguration) {
        SessionStore.shared.removeControlBindings(channelId: config.id, pluginId: effect.id)
        if let slot = channel.effectIndex(id: effect.id) { channel.removeEffect(at: slot) }
        config.effects.removeAll { $0.id == effect.id }
        SessionStore.shared.saveCurrentSession()
        audioEngine.ensureChannelConnections()
    }

    private func displayName(_ plugin: PluginConfiguration) -> String {
        pluginManager.effectVariants.title(plugin.name, maker: plugin.manufacturerName, type: plugin.componentType)
    }

    private func pluginName(_ plugin: PluginConfiguration) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(displayName(plugin)).panelFont(.body.weight(.semibold))
            Text(plugin.manufacturerName).panelFont(.subheadline).foregroundStyle(ThemeColors.editor.secondary)
        }
    }

    private func editorButton(_ plugin: PluginConfiguration, instrument: Bool) -> some View {
        let opening = waitingForEditor?.plugin == plugin.id
        return Button {
            if opening {
                waitingForEditor = nil
                return
            }
            // A stalled AU must not block opening another editor. A retry of the
            // same slot gets its own identity in case the old callback arrives late.
            let request = UUID()
            waitingForEditor = (plugin.id, request)
            let present: (UIViewController?) -> Void = { controller in
                guard waitingForEditor?.request == request else { return }
                waitingForEditor = nil
                guard channel.loadedSlotIDs.contains(plugin.id) else { return }
                if let controller {
                    pluginPresentation = PluginPresentation(id: plugin.id, title: displayName(plugin), controller: controller)
                } else {
                    pluginMessage = "\(displayName(plugin)) doesn’t provide a custom editor."
                }
            }
            #if DEBUG && targetEnvironment(simulator)
            if Walkthrough.scenario == "stalled-editor" {
                Walkthrough.onSignal("editor-unavailable", once: true) { present(nil) }
                return
            }
            #endif
            if instrument {
                channel.getInstrumentViewController(completion: present)
            } else if let slot = channel.effectIndex(id: plugin.id) {
                channel.getEffectViewController(at: slot, completion: present)
            } else {
                waitingForEditor = nil
                pluginMessage = "\(displayName(plugin)) isn’t loaded."
            }
        } label: {
            if opening {
                HStack(spacing: 6) {
                    ProgressView().controlSize(.small)
                    Text("Cancel")
                }
            } else {
                Text("Editor")
            }
        }
        .buttonStyle(PanelButtonStyle())
        .disabled(channel.failedSlots.contains { $0.id == plugin.id })
        .accessibilityLabel(opening ? "Cancel opening \(displayName(plugin)) editor" : "Open \(displayName(plugin)) editor")
        .accessibilityIdentifier(instrument ? "channel.instrumentEditor" : "effect.editor.\(plugin.id)")
    }

    @ViewBuilder
    private func pluginFailure(_ plugin: PluginConfiguration) -> some View {
        if let slot = channel.failedSlots.first(where: { $0.id == plugin.id }), case .failed(let issue) = slot.status {
            let title = switch issue {
            case .skipped: "\(displayName(plugin)) was skipped during startup."
            case .disconnected: "\(displayName(plugin)) disconnected. Retry to reload its last saved sound."
            default: "Couldn’t load \(displayName(plugin)). \(issue.detail)"
            }
            EditorHelp(title, color: ThemeColors.editor.danger)
                .id(plugin.id)
            if plugin.presetData != nil {
                EditorHelp("Your saved patch is still in this session.")
            }
            let actions = typeSize.isAccessibilitySize
                ? AnyLayout(VStackLayout(alignment: .leading, spacing: 8))
                : AnyLayout(HStackLayout(spacing: 12))
            actions {
                Button("Retry") { Task { await channel.retryPlugin(id: plugin.id) } }
                    .buttonStyle(PanelButtonStyle())
                    .accessibilityLabel("Retry \(displayName(plugin))")
                    .accessibilityIdentifier("plugin.retry")
                if let status = issue.status {
                    Text("OSStatus \(String(status))")
                        .panelFont(.caption.monospacedDigit())
                        .foregroundStyle(ThemeColors.editor.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        } else if channel.unreadableSlots.contains(where: { $0.id == plugin.id }) {
            EditorHelp("The saved sound couldn’t be read. \(displayName(plugin)) is playing its default sound.", color: ThemeColors.editor.danger)
            Button("Use current sound") { SessionStore.shared.useCurrentSound(ofSlot: plugin.id, in: channel) }
                .buttonStyle(PanelButtonStyle())
                .accessibilityIdentifier("plugin.useCurrent")
        }
    }

    // MARK: - MIDI

    /// Keep disconnected sources selectable. The engine uses nil for all and a sentinel for off.
    private func sourceOptions(saved: String?) -> [(key: String, value: String)] {
        var options = [("__none__", "None"), ("", "All sources")]
        let names = Set(midiEngine.connectedSources.map(\.name))
        for name in names.sorted() { options.append((name, name)) }
        if let saved, !saved.isEmpty, saved != "__none__", !names.contains(saved) {
            options.append((saved, "\(saved) (offline)"))
        }
        return options
    }

    private var midiChannelOptions: [(key: Int, value: String)] {
        [(0, "All channels")] + (1...16).map { ($0, "Channel \($0)") }
    }

    @ViewBuilder
    private var midiSection: some View {
        if let slot = config.bloomSlot {
            PanelTitle("Bloom · Part \(slot)")
            EditorHelp("Guitar tracking plays this instrument directly. Keyboard input is optional.")
        }
        if let failure = midiEngine.startupFailure { MIDIStartupWarning(failure: failure) }
        VStack(alignment: .leading, spacing: 6) {
            PanelTitle("Play this instrument")
            TEPicker(label: "MIDI input", selection: Binding(
                get: { config.midiSourceName ?? "" },
                set: {
                    let value = $0.isEmpty ? nil : $0
                    config.midiSourceName = value
                    channel.midiSourceName = value
                }
            ), orderedOptions: sourceOptions(saved: config.midiSourceName))
            if config.bloomSlot == nil && padInput == nil && config.midiSourceName == "__none__" {
                EditorHelp("Choose All sources or a connected keyboard to receive notes.", color: ThemeColors.editor.accent)
            } else if padInput == nil && inputOffline {
                EditorHelp("Reconnect the saved keyboard or choose another input.", color: ThemeColors.editor.accent)
            }
            TEPicker(label: "MIDI channel", selection: Binding(
                get: { config.midiChannel },
                set: { config.midiChannel = $0; channel.midiChannel = $0 }
            ), orderedOptions: midiChannelOptions)
            Divider()
            TEToggle(label: "Scale filter", isOn: Binding(
                get: { config.scaleFilterEnabled },
                set: { config.scaleFilterEnabled = $0; channel.scaleFilterEnabled = $0 }
            ))
            TEToggle(label: "ChordPad target", isOn: Binding(
                get: { config.isChordPadTarget },
                set: {
                    config.isChordPadTarget = $0
                    channel.isChordPadTarget = $0
                    if $0 { selectChordPadSourceIfNeeded() }
                }
            ))
            TEToggle(label: "Single note target", isOn: Binding(
                get: { config.isSingleNoteTarget },
                set: {
                    config.isSingleNoteTarget = $0
                    channel.isSingleNoteTarget = $0
                    if $0 { selectChordPadSourceIfNeeded() }
                }
            ))
            if let route = config.padRoute(midi: midiEngine) {
                EditorHelp(padHelp(route), color: route.notice.isWarning ? ThemeColors.editor.accent : ThemeColors.editor.secondary)
                    .accessibilityIdentifier("channel.padHelp")
            }
            TEPicker(label: "Octave shift", selection: Binding(
                get: { config.octaveTranspose },
                set: { config.octaveTranspose = $0; channel.octaveTranspose = $0 }
            ), orderedOptions: (-3...3).map { ($0, $0 > 0 ? "+\($0)" : "\($0)") })
        }
        .editorPanel()

        VStack(alignment: .leading, spacing: 8) {
            PanelTitle("Fader control")
            EditorHelp("Learn a controller or a note to move this channel’s volume fader.")
            TEPicker(label: "Controller", selection: Binding(
                get: {
                    if !choseAllControllers && config.controlSourceName == nil && config.controlCC == nil && config.controlNote == nil {
                        return "__none__"
                    }
                    return config.controlSourceName ?? ""
                },
                set: { value in
                    stopLearning()
                    choseAllControllers = value.isEmpty
                    if value == "__none__" {
                        config.controlSourceName = nil
                        config.controlCC = nil
                        config.controlNote = nil
                        config.controlChannel = nil
                    } else {
                        config.controlSourceName = value.isEmpty ? nil : value
                    }
                }
            ), orderedOptions: sourceOptions(saved: config.controlSourceName))
            learnRow(.cc, title: "Control change", number: config.controlCC)
            learnRow(.note, title: "Note", number: config.controlNote)
            if config.controlCC != nil || config.controlNote != nil {
                TEPicker(label: "Control channel", selection: Binding(
                    get: { config.controlChannel ?? 0 },
                    set: { stopLearning(); config.controlChannel = $0 == 0 ? nil : $0 }
                ), orderedOptions: midiChannelOptions)
            }
        }
        .editorPanel()
    }

    private func selectChordPadSourceIfNeeded() {
        guard config.midiSourceName == "__none__" else { return }
        if let source = midiEngine.chordPadSourceName {
            config.midiSourceName = source
            channel.midiSourceName = source
        }
        config.midiChannel = midiEngine.chordPadChannel
        channel.midiChannel = midiEngine.chordPadChannel
    }

    @ViewBuilder
    private func learnRow(_ target: LearnTarget, title: String, number: Int?) -> some View {
        let listening = learning == target
        HStack(spacing: 8) {
            Text(title)
            Spacer(minLength: 0)
            if let number {
                Text("\(number)").panelFont(.body.monospacedDigit().bold())
                Button {
                    stopLearning()
                    if target == .cc {
                        config.controlCC = nil
                        if config.controlNote == nil { config.controlChannel = nil }
                    } else {
                        config.controlNote = nil
                        if config.controlCC == nil { config.controlChannel = nil }
                    }
                } label: { Image(systemName: "xmark") }
                .buttonStyle(PanelButtonStyle(.quiet))
                .accessibilityLabel("Clear \(title)")
            }
            Button(listening ? "Stop" : "Learn") {
                stopLearning()
                if !listening { beginLearning(target) }
            }
            .buttonStyle(PanelButtonStyle(listening ? .lit : .secondary))
            .accessibilityLabel(listening ? "Stop learning \(title)" : "Learn \(title)")
            .accessibilityIdentifier(target == .cc ? "channel.learnCC" : "channel.learnNote")
            .disabled(midiEngine.startupFailure != nil)
        }
        if listening { EditorHelp(target == .cc ? "Move a MIDI control…" : "Play a note…", color: ThemeColors.editor.accent) }
    }

    private func beginLearning(_ target: LearnTarget) {
        learning = target
        let callback: (Int, Int, String?) -> Void = { number, inputChannel, source in
            guard learning == target,
                  config.controlSourceName == nil || config.controlSourceName == source,
                  config.controlChannel == nil || config.controlChannel == inputChannel else { return }
            if target == .cc { config.controlCC = number } else { config.controlNote = number }
            config.controlChannel = inputChannel
            if config.controlSourceName == nil { config.controlSourceName = source }
            stopLearning()
        }
        if target == .cc {
            midiEngine.onCCLearn = callback
            midiEngine.isCCLearningMode = true
        } else {
            midiEngine.onNoteLearn = callback
            midiEngine.isLearningMode = true
        }
    }

    private func stopLearning() {
        if learning == .cc {
            midiEngine.isCCLearningMode = false
            midiEngine.onCCLearn = nil
        } else if learning == .note {
            midiEngine.isLearningMode = false
            midiEngine.onNoteLearn = nil
        }
        learning = nil
    }

    private var ccMappingSection: some View {
        VStack(alignment: .leading, spacing: 14) {
            PanelTitle("Instrument parameters")
            EditorHelp("Choose a MIDI CC and the parameter it should control. A new mapping for the same CC replaces the old one.")
            ForEach(config.ccParameterMappings) { mapping in
                Divider()
                HStack(spacing: 12) {
                    Text("CC \(mapping.cc)").panelFont(.subheadline.monospacedDigit().bold())
                    Text(mapping.parameterName).panelFont(.body)
                    Spacer(minLength: 0)
                    Button {
                        channel.removeCCMapping(cc: mapping.cc)
                        config.ccParameterMappings = channel.ccParameterMappings
                        SessionStore.shared.saveCurrentSession()
                    } label: { Image(systemName: "trash") }
                    .buttonStyle(PanelButtonStyle(.destructive))
                    .accessibilityLabel("Remove CC \(mapping.cc) mapping")
                    .accessibilityIdentifier("mapping.remove.\(mapping.cc)")
                }
            }
            Button { showingParameterPicker = true } label: {
                Label("Add CC mapping", systemImage: "plus").frame(maxWidth: .infinity)
            }
            .buttonStyle(PanelButtonStyle(.primary))
            .accessibilityIdentifier("mapping.add")
        }
        .editorPanel()
    }


    // MARK: - Plugin Loading

    private func configuration(for component: AVAudioUnitComponent) -> PluginConfiguration {
        PluginConfiguration(
            name: component.name,
            manufacturerName: component.manufacturerName,
            componentType: component.audioComponentDescription.componentType,
            componentSubType: component.audioComponentDescription.componentSubType,
            componentManufacturer: component.audioComponentDescription.componentManufacturer
        )
    }

    private func loadInstrument(_ component: AVAudioUnitComponent) {
        let plugin = configuration(for: component)
        channel.loadInstrument(component.audioComponentDescription, id: plugin.id, name: plugin.name) { success, error in
            if success {
                config.kind = .instrument
                channel.instrumentInfo = pluginManager.getInfo(for: component)
                config.instrument = plugin
            } else {
                // Superseded selections and removed channels also finish their
                // requests. Neither should put an alert over the current sound.
                if case .channelUnavailable? = error as? PluginLoadError { return }
                let current = channel.isInstrumentLoaded ? config.instrument?.name : nil
                let kept = current.map { "\($0) is still selected." }
                pluginMessage = ["Couldn’t load \(displayName(plugin)).", kept, error.map { PluginLoadMessage($0).alertText }]
                    .compactMap { $0 }.joined(separator: "\n\n")
            }
        }
    }

    private func loadEffect(_ component: AVAudioUnitComponent) {
        let plugin = configuration(for: component)
        channel.addEffect(component.audioComponentDescription, id: plugin.id, name: plugin.name) { success, error in
            if success {
                channel.effectInfos.append(pluginManager.getInfo(for: component))
                SessionStore.shared.addEffect(plugin, to: channel)
            } else {
                if case .channelUnavailable? = error as? PluginLoadError { return }
                pluginMessage = ["Couldn’t add \(displayName(plugin)).", error?.localizedDescription]
                    .compactMap { $0 }.joined(separator: "\n\n")
            }
        }
    }
}

private struct EffectControlTarget: Identifiable {
    let plugin: PluginConfiguration
    var id: UUID { plugin.id }
}

private struct EffectControlBindingEditor: View {
    @Environment(\.dismiss) private var dismiss
    @State private var midiEngine = MIDIEngine.shared
    @State private var input = ControlMIDIInput(messageType: .controlChange, number: 74, channel: nil, sourceName: nil)
    @State private var behavior: ControlBindingBehavior = .continuous
    @State private var selectedParameterKeyPath: String?
    @State private var controlsEffectEnabled = false
    @State private var controlsPluginVisibility = false
    @State private var consumesEvent = true
    @State private var outputMinimum: Float = 0
    @State private var outputMaximum: Float = 1
    @State private var isLearning = false
    @State private var bindingToRemove: ControlBinding?

    let channelId: UUID
    let pluginId: UUID
    let pluginName: String
    let parameters: [AUParameterInfo]

    private var existingBindings: [ControlBinding] {
        SessionStore.shared.controlBindings.filter { binding in
            binding.actions.contains { $0.pluginId == pluginId }
        }
    }

    private var selectedParameter: AUParameterInfo? {
        parameters.first { $0.keyPath == selectedParameterKeyPath }
    }

    private var canSave: Bool {
        selectedParameter != nil || controlsEffectEnabled || controlsPluginVisibility
    }

    init(channelId: UUID, pluginId: UUID, pluginName: String, parameters: [AUParameterInfo]) {
        self.channelId = channelId
        self.pluginId = pluginId
        self.pluginName = pluginName
        self.parameters = parameters
        let preferred = parameters.first { parameter in
            ["mix", "wet", "dry/wet", "blend"].contains { parameter.displayName.localizedCaseInsensitiveContains($0) }
        }
        _selectedParameterKeyPath = State(initialValue: preferred?.keyPath)
    }


    var body: some View {
        VStack(spacing: 0) {
            EditorHeader(title: "\(pluginName) controls", cancel: { dismiss() },
                         confirmTitle: "Save", canConfirm: canSave, confirm: saveBinding)
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    if let failure = midiEngine.startupFailure { MIDIStartupWarning(failure: failure) }
                    VStack(alignment: .leading, spacing: 8) {
                        PanelTitle("MIDI input")
                        TEPicker(label: "Message", selection: $input.messageType,
                                 orderedOptions: ControlMIDIMessageType.allCases.map { ($0, $0.displayName) })
                        Stepper("\(input.messageType == .controlChange ? "CC" : "Note") \(input.number)",
                                value: $input.number, in: 0...127)
                            .monospacedDigit()
                            .frame(minHeight: 44)
                        TEPicker(label: "Behavior", selection: $behavior,
                                 orderedOptions: ControlBindingBehavior.allCases.map { ($0, $0.displayName) })
                        if input.channel != nil || input.sourceName != nil {
                            EditorHelp(input.displayName + (input.sourceName.map { " · \($0)" } ?? ""))
                        }
                        Button(isLearning ? "Stop listening" : "Learn MIDI") {
                            if isLearning {
                                midiEngine.cancelControlBindingLearn()
                                isLearning = false
                            } else {
                                startLearning()
                            }
                        }
                        .buttonStyle(PanelButtonStyle(isLearning ? .lit : .secondary))
                        .accessibilityIdentifier("effect.learn")
                        .disabled(midiEngine.startupFailure != nil)
                        if isLearning { EditorHelp("Move a control or play a note…", color: ThemeColors.editor.accent) }
                    }
                    .editorPanel()

                    VStack(alignment: .leading, spacing: 8) {
                        PanelTitle("Actions")
                        TEPicker(label: "Effect parameter", selection: $selectedParameterKeyPath,
                                 orderedOptions: [(nil, "None")] + parameters.map { ($0.keyPath, $0.fullDisplayName) })
                        if selectedParameter != nil {
                            limit("Minimum", value: $outputMinimum)
                            limit("Maximum", value: $outputMaximum)
                        }
                        Divider()
                        TEToggle(label: "Enable or bypass effect", isOn: $controlsEffectEnabled)
                            .accessibilityIdentifier("effect.controlBypass")
                        TEToggle(label: "Show or hide editor", isOn: $controlsPluginVisibility)
                        TEToggle(label: "Consume MIDI event", isOn: $consumesEvent)
                        EditorHelp("When enabled, the message stops here instead of continuing to the instrument.")
                    }
                    .editorPanel()

                    if !existingBindings.isEmpty {
                        VStack(alignment: .leading, spacing: 12) {
                            PanelTitle("Saved controls")
                            ForEach(existingBindings) { binding in
                                HStack {
                                    VStack(alignment: .leading, spacing: 4) {
                                        Text(binding.name).panelFont(.body.weight(.semibold))
                                        EditorHelp("\(binding.input.displayName) · \(binding.actions.count) action\(binding.actions.count == 1 ? "" : "s")")
                                    }
                                    Button { bindingToRemove = binding } label: { Image(systemName: "trash") }
                                        .buttonStyle(PanelButtonStyle(.destructive))
                                        .accessibilityLabel("Delete \(binding.name)")
                                        .accessibilityIdentifier("effect.deleteBinding")
                                }
                            }
                        }
                        .editorPanel()
                    }
                }
                .padding(16)
            }
            .scrollBounceBehavior(.basedOnSize)
        }
        .background(ThemeColors.editor.canvas)
        .foregroundStyle(ThemeColors.editor.ink)
        .onChange(of: input.messageType) { _, messageType in
            behavior = messageType == .controlChange ? .continuous : .toggle
        }
        .onDisappear { midiEngine.cancelControlBindingLearn() }
        .alert("Delete MIDI control?", isPresented: .init(
            get: { bindingToRemove != nil }, set: { if !$0 { bindingToRemove = nil } }
        ), presenting: bindingToRemove) { binding in
            Button("Cancel", role: .cancel) {}
            Button("Delete", role: .destructive) { SessionStore.shared.removeControlBinding(id: binding.id) }
        } message: { binding in Text(binding.name) }
    }

    private func limit(_ name: String, value: Binding<Float>) -> some View {
        HStack {
            Text(name).panelFont(.subheadline)
            TESlider(value: value, label: "\(name) output")
            Text(value.wrappedValue, format: .percent.precision(.fractionLength(0)))
                .panelFont(.subheadline.monospacedDigit())
                .frame(minWidth: 48, alignment: .trailing)
        }
    }

    private func startLearning() {
        isLearning = true
        midiEngine.startControlBindingLearn { learnedInput in
            input = learnedInput
            behavior = learnedInput.messageType == .controlChange ? .continuous : .toggle
            isLearning = false
        }
    }

    private func saveBinding() {
        var actions: [ControlAction] = []

        if let parameter = selectedParameter {
            actions.append(ControlAction(
                kind: .pluginParameter,
                channelId: channelId,
                pluginId: pluginId,
                parameterKeyPath: parameter.keyPath,
                parameterAddress: parameter.address,
                displayName: parameter.displayName,
                outputMinimum: min(outputMinimum, outputMaximum),
                outputMaximum: max(outputMinimum, outputMaximum)
            ))
        }

        if controlsEffectEnabled {
            actions.append(ControlAction(kind: .pluginEnabled, channelId: channelId, pluginId: pluginId, displayName: "\(pluginName) Enabled"))
        }

        if controlsPluginVisibility {
            actions.append(ControlAction(kind: .pluginVisibility, channelId: channelId, pluginId: pluginId, displayName: "Show \(pluginName)"))
        }

        let targetName = selectedParameter?.displayName ?? (controlsEffectEnabled ? "Enabled" : "Window")
        let binding = ControlBinding(
            name: "\(pluginName) · \(targetName)",
            input: input,
            behavior: behavior,
            actions: actions,
            consumesEvent: consumesEvent
        )
        SessionStore.shared.upsertControlBinding(binding)
        dismiss()
    }
}

// MARK: - Plugin UI

struct PluginUIHostView: View {
    @Environment(\.dismiss) private var dismiss
    let viewController: UIViewController
    var title = "Plugin editor"

    var body: some View {
        VStack(spacing: 0) {
            EditorHeader(title: title) { dismiss() }
            PluginUIViewControllerWrapper(viewController: viewController)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .background(ThemeColors.editor.canvas)
    }
}

private struct PluginUIViewControllerWrapper: UIViewControllerRepresentable {
    let viewController: UIViewController
    func makeUIViewController(context: Context) -> UIViewController { viewController }
    func updateUIViewController(_ uiViewController: UIViewController, context: Context) {}
}

// MARK: - Parameter picker

struct ParameterPickerView: View {
    let parameters: [AUParameterInfo]
    let onSelect: (Int, AUParameterAddress, String) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var searchText = ""
    @State private var cc = 74

    private let commonCCs = [
        (1, "Mod wheel"), (2, "Breath"), (7, "Volume"), (11, "Expression"),
        (71, "Resonance"), (74, "Filter / brightness")
    ]

    private var filtered: [AUParameterInfo] {
        let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        return parameters.filter { query.isEmpty || $0.fullDisplayName.localizedCaseInsensitiveContains(query) }
    }

    var body: some View {
        VStack(spacing: 0) {
            EditorHeader(title: "Map CC \(cc)", confirmTitle: "Cancel") { dismiss() }
            ScrollViewReader { reader in
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) {
                        ForEach(commonCCs, id: \.0) { number, name in
                            Button("CC \(number) · \(name)") { cc = number }
                                .buttonStyle(PanelButtonStyle(cc == number ? .primary : .secondary))
                                .accessibilityIdentifier("mapping.cc.\(number)")
                                .accessibilityAddTraits(cc == number ? .isSelected : [])
                                .id(number)
                        }
                    }
                    .padding(.horizontal, 16)
                }
                .onChange(of: cc, initial: true) { _, value in reader.scrollTo(value, anchor: .center) }
                .scrollBounceBehavior(.basedOnSize)
                .padding(.top, 12)
            }
            EditorSearchBar(placeholder: "Search parameters", query: $searchText)
                .padding(.horizontal, 16)
                .padding(.vertical, 10)
            Divider()
            let results = filtered
            ScrollView {
                if results.isEmpty {
                    EditorHelp(parameters.isEmpty ? "This instrument exposes no parameters." : "No parameters match this search.")
                        .padding(20)
                } else {
                    LazyVStack(spacing: 0) {
                        ForEach(results) { parameter in
                            Button {
                                onSelect(cc, parameter.address, parameter.fullDisplayName)
                            } label: {
                                HStack(spacing: 12) {
                                    VStack(alignment: .leading, spacing: 3) {
                                        Text(parameter.displayName).panelFont(.body.weight(.semibold))
                                        if let group = parameter.groupName, !group.isEmpty {
                                            Text(group).panelFont(.subheadline).foregroundStyle(ThemeColors.editor.secondary)
                                        }
                                    }
                                    Spacer(minLength: 0)
                                    Text("\(parameter.minValue.formatted())–\(parameter.maxValue.formatted())")
                                        .panelFont(.footnote.monospacedDigit()).foregroundStyle(ThemeColors.editor.secondary)
                                }
                                .multilineTextAlignment(.leading)
                                .padding(.horizontal, 16)
                                .padding(.vertical, 12)
                                .frame(minHeight: 52)
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(PressFeedback())
                            .accessibilityIdentifier("parameter.\(parameter.keyPath)")
                            Divider().padding(.leading, 16)
                        }
                    }
                }
            }
            .scrollDismissesKeyboard(.interactively)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(ThemeColors.editor.surface)
        }
        .background(ThemeColors.editor.canvas)
        .foregroundStyle(ThemeColors.editor.ink)
    }
}

// MARK: - Array Extension

extension Array where Element == AVAudioUnit {
    subscript(safe index: Int) -> Element? {
        indices.contains(index) ? self[index] : nil
    }
}
