import SwiftUI
import CoreMIDI
import CoreAudio

// MARK: - Settings Navigation

/// Settings category for sidebar navigation
enum SettingsCategory: String, CaseIterable, Identifiable {
    case midi = "MIDI"
    case audio = "Audio"
    case network = "Network"
    case mappings = "Mappings"
    case triggers = "Triggers"
    case appearance = "Appearance"

    var id: String { rawValue }

    var icon: String {
        switch self {
        case .midi: return "pianokeys"
        case .audio: return "speaker.wave.3"
        case .network: return "network"
        case .mappings: return "slider.horizontal.below.rectangle"
        case .triggers: return "bolt.circle"
        case .appearance: return "paintbrush"
        }
    }

}

struct SettingsView: View {
    @ObservedObject var themeProvider: ThemeProvider = .shared
    @State private var selectedCategory: SettingsCategory = .midi
    private var colors: ThemeColors { themeProvider.colors }

    var body: some View {
        HSplitView {
            VStack(spacing: 4) {
                ForEach(SettingsCategory.allCases) { item in
                    let selected = selectedCategory == item
                    Button { selectedCategory = item } label: {
                        HStack(spacing: 10) {
                            Image(systemName: item.icon)
                                .frame(width: 18)
                                .foregroundStyle(selected ? colors.windowBackground : colors.accentInk)
                            Text(item.rawValue)
                                .fontWeight(selected ? .semibold : .medium)
                            Spacer(minLength: 0)
                        }
                        .padding(.horizontal, 10)
                        .frame(height: 36)
                        .foregroundStyle(selected ? colors.windowBackground : colors.primaryText)
                        .background(selected ? colors.primaryText : Color.clear, in: RoundedRectangle(cornerRadius: ThemeStyle.radius(8)))
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityAddTraits(selected ? .isSelected : [])
                    .accessibilityIdentifier("mac.settings.\(item.rawValue)")
                }
                Spacer()
            }
            .padding(12)
            .frame(minWidth: 164, idealWidth: 182, maxWidth: 225)
            .background(colors.sectionBackground)
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    Text(selectedCategory.rawValue)
                        .panelFont(.system(size: 21, weight: .bold))
                        .accessibilityAddTraits(.isHeader)
                    switch selectedCategory {
                    case .midi: MIDISettingsContent()
                    case .audio: AudioSettingsContent()
                    case .network: NetworkSettingsContent()
                    case .mappings: MIDIMappingsContent()
                    case .triggers: PresetTriggerMappingsContent()
                    case .appearance: AppearanceSettingsContent(themeProvider: themeProvider)
                    }
                }
                .frame(maxWidth: 640, alignment: .leading)
                .padding(20)
                .frame(maxWidth: .infinity)
            }
            .id(selectedCategory)
            .frame(minWidth: 460, idealWidth: 540)
            .background(colors.windowBackground)
        }
        .foregroundStyle(colors.primaryText)
        .macAppearance(colors)
        .frame(minWidth: 650, idealWidth: 735, minHeight: 500, idealHeight: 610)
    }
}

private struct SettingsSection<Content: View>: View {
    @Environment(\.colorScheme) private var scheme
    let title: String
    @ViewBuilder var content: () -> Content

    init(_ title: String, @ViewBuilder content: @escaping () -> Content) {
        self.title = title
        self.content = content
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(title).panelFont(.headline).accessibilityAddTraits(.isHeader)
            content()
        }
        .macPanel(ThemeColors(isDarkMode: scheme == .dark))
    }
}

private struct SettingsHint: View {
    @Environment(\.colorScheme) private var scheme
    let text: String
    init(_ text: String) { self.text = text }

    var body: some View {
        Text(text)
            .foregroundStyle(ThemeColors(isDarkMode: scheme == .dark).secondaryText)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
    }
}

struct MIDISettingsContent: View {
    @EnvironmentObject var midiEngine: MacMIDIEngine
    @State private var setupFailure = false

    var body: some View {
        SettingsSection("Input devices") {
            if let status = midiEngine.startupFailure {
                Label("MIDI unavailable", systemImage: "exclamationmark.triangle")
                    .fontWeight(.medium)
                SettingsHint("Save your work, check Audio MIDI Setup and reopen Keyframe. MIDI couldn’t start (error \(status)).")
            } else if midiEngine.connectedSources.isEmpty {
                SettingsHint("No inputs detected. Connect a MIDI device or enable Network MIDI in Audio MIDI Setup.")
            } else {
                ForEach(midiEngine.connectedSources) { source in
                    Label(source.name, systemImage: source.isConnected ? "checkmark.circle.fill" : "circle")
                        .accessibilityValue(source.isConnected ? "Connected" : "Offline")
                        .lineLimit(2)
                }
                SettingsHint("\(midiEngine.connectedSources.count) connected")
            }
            HStack {
                Button(action: openMIDISetup) { Label("Audio MIDI Setup", systemImage: "arrow.up.right.square") }
                Button { midiEngine.connectToAllSources() } label: { Label("Refresh inputs", systemImage: "arrow.clockwise") }
                    .disabled(!midiEngine.isAvailable)
            }
        }
        .alert("Couldn’t open Audio MIDI Setup", isPresented: $setupFailure) {
            Button("OK", role: .cancel) {}
        } message: { Text("Open Audio MIDI Setup from Applications → Utilities.") }

        SettingsSection("Output") {
            if let helix = midiEngine.detectedHelix {
                HStack {
                    Label(helix.name, systemImage: "guitars")
                    Spacer()
                    if midiEngine.isConnectedToHelix {
                        Label("Connected", systemImage: "checkmark.circle")
                    } else {
                        Button("Connect") { midiEngine.connectToHelix() }
                    }
                }
            }
            Picker("Destination", selection: $midiEngine.destination) {
                Text("None").tag(MacMIDIEngine.Destination.none)
                if case .offline(let name) = midiEngine.destination {
                    Text("\(name) · Offline").tag(MacMIDIEngine.Destination.offline(name)).disabled(true)
                }
                ForEach(midiEngine.availableDestinations) { destination in
                    Text(destination.name).tag(MacMIDIEngine.Destination.port(destination.endpoint))
                }
            }
            channelPicker($midiEngine.externalMIDIChannel)
            Toggle("Connect to Helix automatically", isOn: $midiEngine.autoConnectHelix)
                .help("Connect on refresh if there’s no saved destination.")
            Button { midiEngine.refreshDestinations() } label: { Label("Refresh outputs", systemImage: "arrow.clockwise") }
                .disabled(!midiEngine.isAvailable)
            if !midiEngine.isAvailable {
                SettingsHint("Output settings are saved. No messages can be sent until MIDI starts.")
            } else if case .offline = midiEngine.destination {
                SettingsHint("Reconnect the saved device or choose None to forget it.")
            } else if midiEngine.autoConnectHelix && midiEngine.destination == .none {
                SettingsHint("Refreshing outputs selects a connected Helix.")
            }
        }

        SettingsSection("Tempo sync") {
            Toggle("Send tap tempo to the MIDI output", isOn: $midiEngine.isExternalTempoSyncEnabled)
            if midiEngine.isExternalTempoSyncEnabled {
                Stepper("Tap tempo CC \(midiEngine.tapTempoCC)", value: $midiEngine.tapTempoCC, in: 0...127)
                    .monospacedDigit()
                SettingsHint("The receiving device uses this message to follow the preset tempo.")
            }
        }

        SettingsSection("Program Change") {
            Toggle("Select presets with Program Change", isOn: $midiEngine.isExternalPresetTriggerEnabled)
            if midiEngine.isExternalPresetTriggerEnabled {
                sourcePicker($midiEngine.externalPresetTriggerSource, empty: "Any source")
                channelPicker($midiEngine.externalPresetTriggerChannel, limit: 15)
                SettingsHint("Selecting a preset also sends its external MIDI messages. Channel 16 is reserved for Remote control.")
            }
        }

        SettingsSection("ChordPad") {
            sourcePicker($midiEngine.chordPadSourceName, empty: "Disabled")
            channelPicker($midiEngine.chordPadChannel)
        }
    }

    private func sourcePicker(_ selection: Binding<String?>, empty: String) -> some View {
        let names = Set(midiEngine.connectedSources.map(\.name)).sorted { $0.localizedStandardCompare($1) == .orderedAscending }
        return Picker("Source", selection: selection) {
            Text(empty).tag(String?.none)
            if let name = selection.wrappedValue, !names.contains(name) {
                Text("\(name) · Offline").tag(Optional(name))
            }
            ForEach(names, id: \.self) { name in Text(name).tag(Optional(name)) }
        }
    }

    private func channelPicker(_ selection: Binding<Int>, limit: Int = 16) -> some View {
        Picker("Channel", selection: selection) {
            ForEach(1...limit, id: \.self) { channel in Text("Channel \(channel)").tag(channel) }
        }
    }

    private func openMIDISetup() {
        guard let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.apple.audio.AudioMIDISetup") else {
            setupFailure = true
            return
        }
        NSWorkspace.shared.openApplication(at: url, configuration: NSWorkspace.OpenConfiguration()) { _, error in
            if error != nil { DispatchQueue.main.async { setupFailure = true } }
        }
    }
}

struct AudioSettingsContent: View {
    @EnvironmentObject var audioEngine: MacAudioEngine

    var body: some View {
        SettingsSection("Audio engine") {
            HStack {
                Label(audioEngine.isRunning ? "Running" : "Stopped", systemImage: audioEngine.isRunning ? "waveform" : "stop.circle")
                Spacer()
                Button(audioEngine.isRunning ? "Stop engine" : "Start engine") {
                    if audioEngine.isRunning { audioEngine.stop() } else { audioEngine.start() }
                }
                Button("Panic", role: .destructive) { audioEngine.panicAllNotesOff() }
                    .help("All notes off")
            }
            if let problem = audioEngine.startFailure {
                Label("Audio couldn’t start", systemImage: "exclamationmark.triangle")
                    .fontWeight(.medium)
                SettingsHint(problem)
                SettingsHint("Check the output device, then choose Start engine to retry.")
            }
            Divider()
            Group {
                LabeledContent("CPU load", value: audioEngine.isRunning ? "\(Int(audioEngine.cpuUsage))%" : "—")
                    .help("Keyframe’s share of the Mac’s total CPU capacity")
                LabeledContent("Peak level", value: audioEngine.isRunning ? String(format: "%.1f dB", audioEngine.peakLevel) : "—")
                LabeledContent("Channels", value: "\(audioEngine.channelStrips.count)")
            }.monospacedDigit()
        }
        AudioOutputSettings(outputs: audioEngine.outputs, select: audioEngine.selectOutput) {
            audioEngine.refreshOutputDevices()
        }
        SettingsSection("Transport") {
            LabeledContent("Host tempo", value: "\(Int(audioEngine.currentTempo)) BPM")
            LabeledContent("Playback", value: audioEngine.isRunning && audioEngine.isTransportPlaying ? "Playing" : "Stopped")
        }
    }
}

struct AudioOutputSettings: View {
    let outputs: MacAudioOutputs
    let select: (MacAudioOutputs.Choice) -> Void
    let refresh: () -> Void

    var body: some View {
        SettingsSection("Audio output") {
            HStack {
                Picker("Device", selection: Binding(get: { outputs.selection }, set: select)) {
                    Text("System default").tag(MacAudioOutputs.Choice.system)
                    if outputs.selection == .unavailable {
                        Text("Output unavailable").tag(MacAudioOutputs.Choice.unavailable).disabled(true)
                    }
                    ForEach(outputs.devices) { device in
                        Text(device.name).tag(MacAudioOutputs.Choice.device(device.id))
                    }
                }
                Button(action: refresh) { Image(systemName: "arrow.clockwise") }
                    .accessibilityLabel("Refresh output devices")
                    .help("Refresh output devices")
            }
            if let problem = outputs.problem {
                Label(problem, systemImage: "exclamationmark.triangle")
                    .panelFont(.callout)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityElement(children: .combine)
            } else if outputs.selection == .unavailable {
                SettingsHint("Reconnect the interface, refresh, then select it again. Choose System default to clear the saved output.")
            } else if let device = outputs.selectedDevice {
                SettingsHint("Selected output · \(device.name)")
            }
        }
    }
}

struct NetworkSettingsContent: View {
    @EnvironmentObject var discovery: KeyframeDiscovery

    var body: some View {
        SettingsSection("Remote control") {
            switch discovery.availability {
            case .off:
                Label("Remote control is off", systemImage: "antenna.radiowaves.left.and.right.slash")
            case .starting:
                Label("Starting…", systemImage: "antenna.radiowaves.left.and.right")
            case .ready:
                Label("Available on the local network", systemImage: "antenna.radiowaves.left.and.right")
            case .waiting:
                Label("Waiting for the network", systemImage: "wifi.exclamationmark")
                SettingsHint("Check the network connection and Keyframe’s Local Network access in System Settings.")
            case .failed:
                Label("Remote control unavailable", systemImage: "exclamationmark.triangle")
                SettingsHint("Check Local Network access in System Settings, save your work and reopen Keyframe.")
            }
            if discovery.hasConnectediOS {
                Label("Connected", systemImage: "ipad.and.iphone")
                ForEach(Array(discovery.connectedDevices.enumerated()), id: \.offset) { _, name in
                    Text(name).textSelection(.enabled)
                }
            } else {
                SettingsHint("No devices connected.")
            }
        }
        SettingsSection("Control this Mac from an iPad or iPhone") {
            Label("Connect both devices to the same Wi-Fi network.", systemImage: "1.circle")
            Label("Open Keyframe and choose Remote control.", systemImage: "2.circle")
            Label("Select this Mac in the list of hosts.", systemImage: "3.circle")
            Divider()
            SettingsHint("Remote control adjusts this mixer while the Mac plays. To receive prepared sets on the iPad, use Mac setlists on its start screen.")
        }
    }
}

private struct MappingLine: View {
    let icon: String
    let title: String
    let detail: String
    let onDelete: () -> Void
    @State private var deleting = false

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: icon).frame(width: 23)
            VStack(alignment: .leading, spacing: 4) {
                Text(title).fontWeight(.semibold)
                SettingsHint(detail)
            }
            Spacer(minLength: 0)
            Button(role: .destructive) { deleting = true } label: { Image(systemName: "trash") }
                .buttonStyle(.borderless)
                .help("Remove \(title)…")
                .accessibilityLabel("Remove \(title)")
        }
        .alert("Remove mapping?", isPresented: $deleting) {
            Button("Remove", role: .destructive, action: onDelete)
            Button("Cancel", role: .cancel) {}
        } message: { Text("This removes “\(title)” from this session.") }
    }
}

struct MIDIMappingsContent: View {
    @EnvironmentObject var midiEngine: MacMIDIEngine
    @EnvironmentObject var sessionStore: MacSessionStore
    @State private var clearing = false
    private var count: Int { midiEngine.controlBindings.count + midiEngine.midiMappings.count }

    var body: some View {
        if let target = midiEngine.learningTarget {
            SettingsSection("Listening for a controller") {
                Text(target.displayName)
                Button("Cancel", action: midiEngine.cancelMIDILearn)
            }
        }
        SettingsSection("Mixer and effects") {
            if count == 0 && !midiEngine.isAvailable {
                SettingsHint("MIDI is unavailable. Open MIDI settings to check the connection.")
            } else if count == 0 {
                SettingsHint("No mappings yet. Right-click a mixer fader or mute button and choose MIDI Learn. To control an effect, click MIDI below its name in the channel settings.")
            } else {
                ForEach(midiEngine.controlBindings) { binding in
                    let actions = binding.actions.count == 1 ? "1 action" : "\(binding.actions.count) actions"
                    MappingLine(icon: "slider.horizontal.3", title: binding.name,
                                detail: "\(binding.input.displayName) · \(binding.behavior.displayName) · \(actions)") {
                        midiEngine.removeControlBinding(id: binding.id)
                    }
                    Divider()
                }
                ForEach(midiEngine.midiMappings) { mapping in
                    let ch = mapping.channel.map { "Channel \($0)" } ?? "Any channel"
                    MappingLine(icon: icon(mapping.target), title: mapping.displayName,
                                detail: "CC \(mapping.cc) · \(ch) · \(mapping.sourceName ?? "Any source")") {
                        midiEngine.removeMapping(mapping)
                    }
                    Divider()
                }
                HStack {
                    SettingsHint(count == 1 ? "1 mapping in this session" : "\(count) mappings in this session")
                    Button("Clear all…", role: .destructive) { clearing = true }
                }
            }
        }
        .alert("Clear all MIDI mappings?", isPresented: $clearing) {
            Button("Clear all", role: .destructive) {
                midiEngine.midiMappings.removeAll()
                midiEngine.controlBindings.removeAll()
                sessionStore.clearMIDIMappings()
                sessionStore.clearControlBindings()
            }
            Button("Cancel", role: .cancel) {}
        } message: { Text("This removes all mixer and effect mappings from this session.") }
    }

    private func icon(_ target: MIDIMappingTarget) -> String {
        switch target {
        case .channelVolume: "speaker.wave.2"
        case .channelPan: "arrow.left.arrow.right"
        case .channelMute: "speaker.slash"
        case .masterVolume: "speaker.wave.3"
        case .pluginParameter: "dial.min"
        }
    }
}

struct PresetTriggerMappingsContent: View {
    @EnvironmentObject var midiEngine: MacMIDIEngine
    @EnvironmentObject var sessionStore: MacSessionStore
    @State private var clearing = false
    @State private var learning: PresetTriggerLearnTarget?
    private var presets: [MacPreset] { sessionStore.currentSession.presets }

    var body: some View {
        SettingsSection("Learn a preset trigger") {
            if !midiEngine.isAvailable {
                SettingsHint("MIDI is unavailable. Open MIDI settings to check the connection.")
            } else if let target = midiEngine.presetTriggerLearnTarget {
                Text("Listening for “\(target.presetName)”").fontWeight(.medium)
                Button("Stop listening") { midiEngine.cancelPresetTriggerLearn() }
            } else if presets.isEmpty {
                SettingsHint("No presets in this session. For a song section, open Songs, expand the song and choose MIDI Learn on the section.")
            } else {
                SettingsHint("Select a preset, then play a note or send Program Change or Control Change (64 or higher).")
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 128))], spacing: 8) {
                    ForEach(Array(presets.enumerated()), id: \.element.id) { index, preset in
                        Button {
                            midiEngine.startPresetTriggerLearn(forPresetIndex: index, presetName: preset.name)
                            learning = midiEngine.presetTriggerLearnTarget
                        } label: {
                            Text(preset.name).lineLimit(1).frame(maxWidth: .infinity)
                        }
                        .help("Learn a trigger for \(preset.name)")
                    }
                }
            }
        }
        .onChange(of: midiEngine.presetTriggerLearnTarget) { _, value in
            if value != learning { learning = nil }
        }
        .onDisappear {
            if let learning, midiEngine.presetTriggerLearnTarget == learning { midiEngine.cancelPresetTriggerLearn() }
        }
        SettingsSection("Saved triggers") {
            if midiEngine.presetTriggerMappings.isEmpty {
                SettingsHint("No preset triggers in this session.")
            } else {
                ForEach(midiEngine.presetTriggerMappings) { mapping in
                    MappingLine(icon: mapping.triggerType == .programChange ? "number.circle" : mapping.triggerType.icon,
                                title: mapping.displayName, detail: "\(mapping.triggerDescription) · \(mapping.sourceName ?? "Any source") · Preset \(mapping.presetIndex + 1)") {
                        midiEngine.removePresetTriggerMapping(mapping)
                    }
                    Divider()
                }
                HStack {
                    let count = midiEngine.presetTriggerMappings.count
                    SettingsHint(count == 1 ? "1 preset trigger" : "\(count) preset triggers")
                    Button("Clear all…", role: .destructive) { clearing = true }
                }
            }
        }
        .alert("Clear all preset triggers?", isPresented: $clearing) {
            Button("Clear all", role: .destructive) {
                midiEngine.presetTriggerMappings.removeAll()
                sessionStore.clearPresetTriggerMappings()
            }
            Button("Cancel", role: .cancel) {}
        } message: { Text("This removes every preset trigger in this session.") }
    }
}

struct AppearanceSettingsContent: View {
    @ObservedObject var themeProvider: ThemeProvider
    private var colors: ThemeColors { themeProvider.colors }

    var body: some View {
        SettingsSection("Mac appearance") {
            HStack(spacing: 12) {
                option(dark: false)
                option(dark: true)
            }
            SettingsHint("Keyframe applies this choice to all windows and remembers it when you reopen the app.")
        }
        ThemePicker(colors: colors, previewDark: themeProvider.isDarkMode)
    }

    private func option(dark: Bool) -> some View {
        let palette = ThemeColors(isDarkMode: dark)
        let selected = themeProvider.isDarkMode == dark
        return Button {
            themeProvider.isDarkMode = dark
        } label: {
            VStack(spacing: 10) {
                HStack(spacing: 6) {
                    ForEach([0.68, 0.4, 0.8], id: \.self) { level in
                        ZStack(alignment: .top) {
                            Capsule().fill(palette.rail).frame(width: 5, height: 54)
                            FaderCap(colors: palette)
                                .frame(width: 22, height: 10)
                                .offset(y: 44 * (1 - level))
                        }
                        .padding(8)
                        .background(palette.sectionBackground, in: RoundedRectangle(cornerRadius: ThemeStyle.radius(6)))
                    }
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 12)
                .background(palette.windowBackground, in: RoundedRectangle(cornerRadius: ThemeStyle.radius(8)))
                HStack {
                    Text(dark ? "Dark" : "Light").fontWeight(.medium)
                    Spacer()
                    Image(systemName: selected ? "checkmark.circle.fill" : "circle")
                        .foregroundStyle(selected ? colors.accentInk : colors.secondaryText)
                }
            }
            .padding(10)
            .contentShape(Rectangle())
            .overlay {
                RoundedRectangle(cornerRadius: ThemeStyle.radius(12)).strokeBorder(selected ? colors.accentInk : colors.border, lineWidth: selected ? 2 : colors.borderWidth)
            }
        }
        .buttonStyle(.plain)
        .accessibilityLabel(dark ? "Dark" : "Light")
        .accessibilityIdentifier(dark ? "appearance.Dark" : "appearance.Light")
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}
