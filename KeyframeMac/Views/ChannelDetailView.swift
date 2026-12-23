import CoreMIDI
import SwiftUI

enum MacInputWarning {
    static func message(for source: String?) -> String {
        // An unmatched source may reach this channel while its saved input is
        // absent. An explicit route on a different strip can take precedence.
        "\(source ?? "The saved input") is offline. Other MIDI inputs on this channel may play the instrument."
    }
}

struct ChannelDetailView: View {
    @ObservedObject var channel: MacChannelStrip
    @Binding var config: MacChannelConfiguration
    @EnvironmentObject private var midiEngine: MacMIDIEngine
    @EnvironmentObject private var audioEngine: MacAudioEngine
    @EnvironmentObject private var store: MacSessionStore
    @EnvironmentObject private var pluginManager: MacPluginManager
    let colors: ThemeColors

    @State private var browser: PluginCategory?
    @State private var controlTarget: MacPluginConfiguration?
    @State private var removal: MacPluginConfiguration?

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                VStack(alignment: .leading, spacing: 8) {
                    Label("Channel \(channel.index + 1)", systemImage: config.kind == .instrument ? "pianokeys" : "waveform")
                        .panelFont(.headline)
                    TextField("Channel name", text: $config.name)
                        .panelFont(.system(size: 15, weight: .semibold))
                        .macField(colors)
                        .accessibilityLabel("Channel name")
                }
                .macPanel(colors)
                if config.kind == .audioInput { liveInput } else { instrument }
                effects
                if config.kind == .instrument { midi }
                mix
            }
            .padding(12)
        }
        .frame(minWidth: 320, idealWidth: 352)
        .background(colors.windowBackground)
        .foregroundStyle(colors.primaryText)
        .sheet(item: $browser) { category in
            PluginBrowserSheet(channel: channel, config: $config, category: category, colors: colors)
        }
        .sheet(item: $controlTarget) { plugin in
            if let index = channel.effectSlots.firstIndex(where: { $0.id == plugin.id }) {
                MacEffectControlBindingEditor(
                    midiEngine: midiEngine, channelId: config.id, pluginId: plugin.id, pluginName: plugin.name,
                    parameters: channel.getEffectParameters(at: index)
                )
            }
        }
        .alert("Remove plugin?", isPresented: .init(
            get: { removal != nil }, set: { if !$0 { removal = nil } }
        ), presenting: removal) { plugin in
            Button("Remove", role: .destructive) { remove(plugin) }
            Button("Cancel", role: .cancel) {}
        } message: { plugin in
            Text("This removes “\(displayName(MacAUInfo(plugin)))” and its saved settings from \(config.name).")
        }
    }

    private func remove(_ plugin: MacPluginConfiguration) {
        guard audioEngine.channelStrips.contains(where: { $0 === channel }) else { return }
        if config.instrument?.id == plugin.id {
            MacShowController.shared.removeInstrument(from: channel)
        } else if let index = channel.effectSlots.firstIndex(where: { $0.id == plugin.id }) {
            store.removeControlBindings(channelId: config.id, pluginId: plugin.id)
            midiEngine.controlBindings = store.controlBindings
            config.effects.removeAll { $0.id == plugin.id }
            channel.removeEffect(at: index)
            store.saveCurrentSession()
        }
    }

    private var liveInput: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Audio input").panelFont(.headline)
            Label(audioEngine.currentInputName, systemImage: "waveform")
                .fontWeight(.medium)
            Text("System input · \(audioEngine.inputChannelCount) channels")
                .foregroundStyle(colors.secondaryText)
            Text("Choose the input device in macOS Sound settings. Effects below process it before it reaches the mixer.")
                .foregroundStyle(colors.secondaryText)
                .fixedSize(horizontal: false, vertical: true)
        }
        .macPanel(colors)
    }

    private var instrument: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Instrument").panelFont(.headline)
            if let info = channel.instrumentInfo ?? config.instrument.map({ MacAUInfo($0) }) {
                HStack(spacing: 5) {
                    pluginTitle(info)
                    Spacer(minLength: 0)
                    if channel.isInstrumentLoaded {
                        PluginEditorButton(channel: channel, channelName: config.name, isInstrument: true, effectIndex: nil)
                            .buttonStyle(MacButtonStyle(colors))
                    }
                    if let plugin = config.instrument { removeButton(plugin) }
                }
                pluginProblem(loaded: channel.isInstrumentLoaded, unreadable: channel.hasUnreadableInstrumentState)
            } else {
                Button { browser = .instrument } label: {
                    Label("Add instrument", systemImage: "plus").frame(maxWidth: .infinity)
                }
                .buttonStyle(MacButtonStyle(colors))
            }
        }
        .macPanel(colors)
    }

    private func displayName(_ info: MacAUInfo) -> String {
        pluginManager.effectVariants.title(info.name, maker: info.manufacturerName, type: info.componentType)
    }

    private func pluginTitle(_ info: MacAUInfo) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(displayName(info)).fontWeight(.semibold).lineLimit(2)
            Text(info.manufacturerName).panelFont(.subheadline).foregroundStyle(colors.secondaryText).lineLimit(1)
        }
        .help("\(info.manufacturerName) · \(displayName(info))")
    }

    private func removeButton(_ plugin: MacPluginConfiguration) -> some View {
        Button { removal = plugin } label: { Image(systemName: "trash").foregroundStyle(colors.error) }
            .buttonStyle(MacButtonStyle(colors, .plain))
            .accessibilityLabel("Remove \(displayName(MacAUInfo(plugin)))")
            .help("Remove \(displayName(MacAUInfo(plugin)))…")
    }

    @ViewBuilder
    private func pluginProblem(loaded: Bool, unreadable: Bool) -> some View {
        if !loaded {
            Text(channel.isLoading ? "Loading…" : "This plugin didn’t load. Check that it’s installed and enabled. Its settings are still in the session.")
                .foregroundStyle(colors.warning)
                .fixedSize(horizontal: false, vertical: true)
        } else if unreadable {
            Text("The saved sound couldn’t be read. Keyframe kept the original. Remove and add the plugin again to save a new sound.")
                .foregroundStyle(colors.warning)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private var effects: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("Effects").panelFont(.headline)
                Spacer()
                Text("\(channel.effectSlots.count) of \(channel.maxEffects)").monospacedDigit().foregroundStyle(colors.secondaryText)
            }
            ForEach(Array(channel.effectSlots.enumerated()), id: \.element.id) { index, slot in
                Divider()
                HStack(spacing: 5) {
                    pluginTitle(slot.info)
                    Spacer(minLength: 0)
                    if let plugin = config.effects.first(where: { $0.id == slot.id }) { removeButton(plugin) }
                }
                pluginProblem(loaded: slot.unit != nil, unreadable: slot.keepsSavedState)
                HStack(spacing: 6) {
                    let bypassed = channel.isEffectBypassed(at: index)
                    Button(bypassed ? "Bypassed" : "Bypass") {
                        guard let current = channel.effectSlots.firstIndex(where: { $0.id == slot.id }) else { return }
                        channel.setEffectBypassed(!channel.isEffectBypassed(at: current), at: current)
                    }
                    .buttonStyle(MacButtonStyle(colors, bypassed ? .selected : .standard))
                    .disabled(slot.unit == nil)
                    .accessibilityLabel("Bypass \(displayName(slot.info))")
                    .accessibilityValue(bypassed ? "On" : "Off")
                    PluginEditorButton(channel: channel, channelName: config.name, isInstrument: false, effectIndex: index)
                        .buttonStyle(MacButtonStyle(colors))
                    Button { controlTarget = config.effects.first { $0.id == slot.id } } label: {
                        Label("MIDI", systemImage: "pianokeys")
                    }
                    .buttonStyle(MacButtonStyle(colors))
                    .help("Map a MIDI controller to \(displayName(slot.info))")
                }
            }
            if channel.effectSlots.count < channel.maxEffects {
                Button { browser = .effect } label: { Label("Add effect", systemImage: "plus").frame(maxWidth: .infinity) }
                    .buttonStyle(MacButtonStyle(colors))
            }
        }
        .macPanel(colors)
    }

    private var midi: some View {
        let missing = midiEngine.isSourceMissing(config.midiSourceName)
        let names = Set(midiEngine.connectedSources.map(\.name)).sorted { $0.localizedStandardCompare($1) == .orderedAscending }
        return VStack(alignment: .leading, spacing: 10) {
            Text("MIDI input").panelFont(.headline)
            Picker("Source", selection: $config.midiSourceName) {
                Text("Any source").tag(String?.none)
                if let name = config.midiSourceName, missing { Text("\(name) · Offline").tag(Optional(name)) }
                ForEach(names, id: \.self) { name in Text(name).tag(Optional(name)) }
            }
            if missing {
                Text(MacInputWarning.message(for: config.midiSourceName))
                    .foregroundStyle(colors.warning)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Picker("Channel", selection: $config.midiChannel) {
                Text("All channels").tag(0)
                ForEach(1...16, id: \.self) { number in Text("Channel \(number)").tag(number) }
            }
            Divider()
            Toggle("Scale filter", isOn: $config.scaleFilterEnabled)
            Toggle("ChordPad target", isOn: $config.isChordPadTarget)
        }
        .macPanel(colors)
        .onChange(of: config.midiChannel) { _, value in channel.midiChannel = value }
        .onChange(of: config.midiSourceName) { _, value in channel.midiSourceName = value }
        .onChange(of: config.scaleFilterEnabled) { _, value in channel.scaleFilterEnabled = value }
        .onChange(of: config.isChordPadTarget) { _, value in channel.isChordPadTarget = value }
    }

    private var mix: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Mixer").panelFont(.headline)
            LabeledContent("Volume", value: channel.volume.formatted(.percent.precision(.fractionLength(0))))
            Slider(value: $channel.volume, in: 0...1).accessibilityLabel("Volume")
            LabeledContent("Pan", value: panLabel)
            Slider(value: $channel.pan, in: -1...1).accessibilityLabel("Pan")
            HStack(spacing: 18) {
                Toggle("Mute", isOn: $channel.isMuted)
                Toggle("Solo", isOn: $channel.isSoloed)
            }
        }
        .monospacedDigit()
        .macPanel(colors)
    }

    private var panLabel: String {
        let percent = Int((abs(channel.pan) * 100).rounded())
        if percent == 0 { return "Center" }
        return "\(channel.pan < 0 ? "Left" : "Right") \(percent)%"
    }
}

struct MacEffectControlBindingEditor: View {
    private var colors: ThemeColors { ThemeColors(isDarkMode: scheme == .dark) }
    @Environment(\.dismiss) private var dismiss
    @ObservedObject var midiEngine: MacMIDIEngine

    @Environment(\.colorScheme) private var scheme
    @State private var pendingDeletion: ControlBinding?
    @State private var input = ControlMIDIInput(messageType: .controlChange, number: 74, channel: nil, sourceName: nil)
    @State private var behavior: ControlBindingBehavior = .continuous
    @State private var selectedParameterKeyPath: String?
    @State private var controlsEffectEnabled = false
    @State private var controlsPluginVisibility = false
    @State private var consumesEvent = true
    @State private var outputMinimum: Float = 0
    @State private var outputMaximum: Float = 1

    let channelId: UUID
    let pluginId: UUID
    let pluginName: String
    let parameters: [MacAUParameterInfo]

    private var existingBindings: [ControlBinding] {
        midiEngine.controlBindings.filter { binding in
            binding.actions.contains { $0.pluginId == pluginId }
        }
    }

    private var selectedParameter: MacAUParameterInfo? {
        parameters.first { $0.keyPath == selectedParameterKeyPath }
    }

    private var canSave: Bool {
        selectedParameter != nil || controlsEffectEnabled || controlsPluginVisibility
    }

    init(
        midiEngine: MacMIDIEngine,
        channelId: UUID,
        pluginId: UUID,
        pluginName: String,
        parameters: [MacAUParameterInfo]
    ) {
        self.midiEngine = midiEngine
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
            MacSheetHeader(title: "\(pluginName) · MIDI", colors: colors,
                           canSave: canSave, cancel: { dismiss() }, save: saveBinding)
            Form {
                Section("MIDI input") {
                    Picker("Message", selection: $input.messageType) {
                        ForEach(ControlMIDIMessageType.allCases, id: \.self) { type in
                            Text(type.displayName).tag(type)
                        }
                    }

                    Stepper("\(input.messageType == .controlChange ? "CC" : "Note") \(input.number)", value: $input.number, in: 0...127)

                    Picker("Behavior", selection: $behavior) {
                        ForEach(ControlBindingBehavior.allCases, id: \.self) { option in
                            Text(option.displayName).tag(option)
                        }
                    }

                    Button(midiEngine.isControlBindingLearning ? "Stop listening" : "Learn MIDI") {
                        if midiEngine.isControlBindingLearning { midiEngine.cancelControlBindingLearn() }
                        else { startLearning() }
                    }
                    .disabled(!midiEngine.isAvailable)
                    .help(midiEngine.isAvailable ? "Learn an input from a controller" : "MIDI unavailable")

                    Text(input.displayName + (input.sourceName.map { " · \($0)" } ?? ""))
                        .panelFont(.caption)
                        .foregroundStyle(colors.secondaryText)
                }

                Section("Actions") {
                    Picker("Effect parameter", selection: $selectedParameterKeyPath) {
                        Text("None").tag(String?.none)
                        ForEach(parameters) { parameter in
                            Text(parameter.displayName).tag(Optional(parameter.keyPath))
                        }
                    }

                    if selectedParameter != nil {
                        HStack {
                            Text("Minimum")
                            Slider(value: $outputMinimum, in: 0...1).accessibilityLabel("Minimum")
                            Text(outputMinimum, format: .percent.precision(.fractionLength(0)))
                                .monospacedDigit()
                        }
                        HStack {
                            Text("Maximum")
                            Slider(value: $outputMaximum, in: 0...1).accessibilityLabel("Maximum")
                            Text(outputMaximum, format: .percent.precision(.fractionLength(0)))
                                .monospacedDigit()
                        }
                    }

                    Toggle("Control effect bypass", isOn: $controlsEffectEnabled)
                    Toggle("Show or hide the plugin window", isOn: $controlsPluginVisibility)
                    Toggle("Consume MIDI event", isOn: $consumesEvent)
                    if !canSave {
                        Text("Choose a parameter or another action to save this mapping.")
                            .foregroundStyle(colors.secondaryText)
                    }
                }

                if !existingBindings.isEmpty {
                    Section("Saved mappings") {
                        ForEach(existingBindings) { binding in
                            HStack {
                                VStack(alignment: .leading) {
                                    Text(binding.name)
                                    Text("\(binding.input.displayName) · \(binding.actions.count) actions")
                                        .panelFont(.caption)
                                        .foregroundStyle(colors.secondaryText)
                                }
                                Spacer()
                                Button("Delete", systemImage: "trash", role: .destructive) {
                                    pendingDeletion = binding
                                }
                                .labelStyle(.iconOnly)
                            }
                        }
                    }
                }
            }
            .formStyle(.grouped)
        }
        .frame(minWidth: 500, idealWidth: 540, minHeight: 540, idealHeight: 620)
        .onChange(of: input.messageType) { _, messageType in
            behavior = messageType == .controlChange ? .continuous : .toggle
        }
        .onDisappear { midiEngine.cancelControlBindingLearn() }
        .alert("Delete MIDI mapping?", isPresented: .init(
            get: { pendingDeletion != nil }, set: { if !$0 { pendingDeletion = nil } }
        ), presenting: pendingDeletion) { binding in
            Button("Delete", role: .destructive) { midiEngine.removeControlBinding(id: binding.id) }
            Button("Cancel", role: .cancel) {}
        } message: { binding in Text("This removes “\(binding.name)” and its actions from this session.") }
    }

    private func startLearning() {
        midiEngine.startControlBindingLearn { learnedInput in
            input = learnedInput
            behavior = learnedInput.messageType == .controlChange ? .continuous : .toggle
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
        midiEngine.upsertControlBinding(ControlBinding(
            name: "\(pluginName) · \(targetName)",
            input: input,
            behavior: behavior,
            actions: actions,
            consumesEvent: consumesEvent
        ))
        dismiss()
    }
}

enum PluginCategory: Hashable, Identifiable {
    var id: Self { self }
    case instrument
    case effect

    var title: String { self == .instrument ? "Instruments" : "Effects" }
}

/// From a mixer strip, offer both tabs and open the editor after a successful
/// load. From the inspector, stay in the requested category and return there.
struct PluginBrowserSheet: View {
    @Environment(\.dismiss) private var dismiss
    @ObservedObject var channel: MacChannelStrip
    @Binding var config: MacChannelConfiguration
    @EnvironmentObject private var pluginManager: MacPluginManager

    var category: PluginCategory? = nil
    let colors: ThemeColors
    @State private var tab: PluginCategory = .instrument
    @State private var query = ""
    @State private var loading: String?
    @State private var problem: String?
    @FocusState private var focused: Bool

    private var selection: PluginCategory { category ?? tab }
    private var atLimit: Bool { selection == .effect && channel.effectSlots.count >= channel.maxEffects }
    private var plugins: [MacPluginInfo] {
        let source = selection == .instrument ? pluginManager.availableInstruments : pluginManager.availableEffects
        let term = query.trimmingCharacters(in: .whitespacesAndNewlines)
        return term.isEmpty ? source : source.filter {
            $0.name.localizedStandardContains(term) || $0.manufacturerName.localizedStandardContains(term)
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                VStack(alignment: .leading, spacing: 3) {
                    Text(category?.title ?? "Plugins").panelFont(.title3.bold())
                    Text(config.name).lineLimit(1).foregroundStyle(colors.secondaryText)
                }
                Spacer()
                Button(loading == nil ? "Cancel" : "Close") { dismiss() }
                    .buttonStyle(MacButtonStyle(colors))
                    .keyboardShortcut(.cancelAction)
            }
            .padding(16)
            .background(colors.sectionBackground)
            Divider()
            VStack(spacing: 12) {
                if category == nil {
                    Picker("Plugin type", selection: $tab) {
                        Text("Instruments").tag(PluginCategory.instrument)
                        Text("Effects").tag(PluginCategory.effect)
                    }
                    .labelsHidden()
                    .pickerStyle(.segmented)
                }
                HStack {
                    HStack {
                        Image(systemName: "magnifyingglass").foregroundStyle(colors.secondaryText)
                        TextField("Name or manufacturer", text: $query)
                            .focused($focused)
                            .accessibilityIdentifier("mac.plugin.search")
                        if !query.isEmpty {
                            Button { query = ""; focused = true } label: { Image(systemName: "xmark.circle.fill") }
                                .buttonStyle(.plain)
                                .accessibilityLabel("Clear search")
                        }
                    }
                    .macField(colors)
                    Button { pluginManager.scanForPlugins() } label: { Image(systemName: "arrow.clockwise") }
                        .buttonStyle(MacButtonStyle(colors))
                        .disabled(pluginManager.isScanning)
                        .help("Rescan plugins")
                        .accessibilityLabel("Rescan plugins")
                }
                if atLimit {
                    Text("All \(channel.maxEffects) effect slots are in use. Remove an effect to add another.")
                        .foregroundStyle(colors.warning)
                }
            }
            .padding(14)
            .background(colors.sectionBackground)
            .disabled(loading != nil)
            Divider()
            results
        }
        .foregroundStyle(colors.primaryText)
        .frame(minWidth: 430, idealWidth: 500, minHeight: 480, idealHeight: 610)
        .background(colors.windowBackground)
        .onAppear { focused = true }
        .alert("Couldn’t load plugin", isPresented: .init(get: { problem != nil }, set: { if !$0 { problem = nil } })) {
            Button("OK", role: .cancel) {}
        } message: { Text(problem ?? "") }
    }

    @ViewBuilder private var results: some View {
        let results = plugins
        if let loading {
            ProgressView("Loading \(loading)…").frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if pluginManager.isScanning {
            ProgressView("Scanning plugins…").frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if results.isEmpty {
            let searching = !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ContentUnavailableView {
                Label(searching ? "No matches" : "No \(selection.title.lowercased()) found", systemImage: "magnifyingglass")
            } description: {
                Text(searching ? "Try a different name or manufacturer." : "Install an Audio Unit on this Mac and rescan.")
            } actions: {
                if searching { Button("Clear search") { query = ""; focused = true } }
                else { Button("Rescan plugins") { pluginManager.scanForPlugins() } }
            }
        } else {
            ScrollView {
                LazyVStack(spacing: 0) {
                    ForEach(results) { plugin in
                        Button { load(plugin) } label: {
                            HStack(spacing: 12) {
                                Image(systemName: selection == .instrument ? "pianokeys" : "waveform")
                                    .panelFont(.title3)
                                    .foregroundStyle(colors.accentInk)
                                    .frame(width: 26)
                                VStack(alignment: .leading, spacing: 3) {
                                    Text(displayName(plugin)).panelFont(.headline)
                                    Text(plugin.manufacturerName).foregroundStyle(colors.secondaryText)
                                }
                                Spacer()
                                if !plugin.isSandboxSafe {
                                    Image(systemName: "exclamationmark.triangle.fill")
                                        .foregroundStyle(colors.warning)
                                        .accessibilityLabel("Not marked as sandbox safe")
                                        .help("This Audio Unit isn’t marked as sandbox safe.")
                                }
                                Image(systemName: "plus").foregroundStyle(colors.secondaryText)
                            }
                            .padding(.horizontal, 16)
                            .padding(.vertical, 11)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .disabled(atLimit)
                        Divider().padding(.leading, 54)
                    }
                }
            }
            .background(colors.sectionBackground)
        }
    }

    private func displayName(_ plugin: MacPluginInfo) -> String {
        pluginManager.effectVariants.title(
            plugin.name, maker: plugin.manufacturerName, type: plugin.audioComponentDescription.componentType
        )
    }

    private func load(_ plugin: MacPluginInfo) {
        guard loading == nil, !atLimit else { return }
        let unit = MacPluginConfiguration(plugin)
        let isInstrument = selection == .instrument
        loading = displayName(plugin)
        let completed: (Bool, Error?) -> Void = { [channel] success, error in
            loading = nil
            guard success else {
                let advice = error.map { PluginLoadMessage($0).alertText } ?? "Try another Audio Unit."
                problem = "\(displayName(plugin)) couldn’t be loaded. \(advice)"
                return
            }
            if isInstrument {
                config.instrument = unit
            } else {
                config.insertEffect(unit, inOrderOf: channel.effectSlots)
            }
            dismiss()
            guard category == nil else { return }
            if isInstrument {
                PluginWindowManager.shared.openInstrumentEditor(for: channel, channelName: config.name)
            } else if let index = channel.effectSlots.firstIndex(where: { $0.id == unit.id }) {
                PluginWindowManager.shared.openEffectEditor(for: channel, effectIndex: index, channelName: config.name)
            }
        }
        if isInstrument { channel.loadInstrument(unit, completion: completed) }
        else { channel.addEffect(unit, completion: completed) }
    }
}
