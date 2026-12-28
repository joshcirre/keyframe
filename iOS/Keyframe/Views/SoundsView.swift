import KeyframeKit
import SwiftUI

/// Setup only. Loading a second copy of an AU can be expensive. Scans and
/// previews are never started by opening the view or receiving a setlist.
struct SoundsView: View {
    private typealias Plugin = DeviceInventory.Plugin
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var phase
    @State private var sync = MacSync.shared
    @State private var engine = AudioEngine.shared
    @State private var plugins: [Plugin]?
    @State private var selected: Plugin?
    @State private var query = ""
    @State private var detailQuery = ""
    @State private var makingPreviews = false
    @State private var stopAudio = false
    @FocusState private var searching: Bool
    private var catalog: SoundLibrary { sync.sounds }
    private var busy: Bool { catalog.progress != nil || catalog.checking != nil }
    private var targets: [Plugin] {
        if let selected { return [selected] }
        return plugins ?? []
    }
    private var audibleUnits: [Plugin] { targets.filter { $0.kind != .midi } }

    var body: some View {
        VStack(spacing: 0) {
            EditorHeader(title: "Sounds") { dismiss() }
            VStack(alignment: .leading, spacing: 10) {
                if let selected {
                    Button {
                        catalog.stopListening()
                        self.selected = nil
                        detailQuery = ""
                        searching = false
                    } label: {
                        Label("All plug-ins", systemImage: "chevron.left")
                    }
                    .buttonStyle(PanelButtonStyle(.quiet))
                    .accessibilityIdentifier("sounds.back")
                    PanelTitle(selected.name)
                } else if let plugins {
                    let scanned = plugins.lazy.compactMap { catalog.report($0) }
                    Text("\(scanned.count) of \(plugins.count) scanned · \(scanned.reduce(0) { $0 + $1.rendered }) previews")
                        .monospacedDigit()
                        .panelFont(.subheadline.weight(.medium))
                }
                actions
                if let status = catalog.status, !busy { EditorHelp(status) }
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 10)
            Divider()
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 12) {
                    if let selected {
                        details(selected)
                    } else if let plugins {
                        overview(plugins)
                    } else {
                        ProgressView("Finding audio units…")
                    }
                }
                .padding(20)
            }
            .id(selected?.id)
            .scrollDismissesKeyboard(.interactively)
        }
        .foregroundStyle(ThemeColors.editor.ink)
        .background(ThemeColors.setup.windowBackground)
        .preferredColorScheme(ThemeColors.setup.scheme)
        .task {
            await catalog.open()
            plugins = await sync.installedPlugins().sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
        }
        .onChange(of: phase) { if phase != .active { catalog.allowChecks(false) }; if phase == .background { catalog.cancel() } }
        .onChange(of: engine.isRunning) { if engine.isRunning { catalog.cancel() } }
        .onChange(of: engine.isRestoringPlugins) { if engine.isRestoringPlugins { catalog.allowChecks(false) } }
        .onDisappear { catalog.cancel() }
        .alert("Save audio previews?", isPresented: $makingPreviews) {
            Button("Cancel", role: .cancel) {}
            Button("Make previews") { catalog.start(audibleUnits, previews: true, sync: sync) }
        } message: {
            Text("Keyframe will play test notes through \(audibleUnits.count) plug-in\(audibleUnits.count == 1 ? "" : "s") offline. Effects use the same felt keys phrase. Each clip uses about 75 KB in iCloud Drive or on this device when iCloud is off. Paired Macs can request saved previews. Large libraries may take a while. Keep this page open. Your microphone is never recorded.")
        }
        .alert("Stop live audio?", isPresented: $stopAudio) {
            Button("Cancel", role: .cancel) {}
            Button("Stop audio", role: .destructive) { engine.stop() }
        } message: {
            Text("This also stops your guitar output. Start audio again on the performance screen when you’re ready.")
        }
    }

    @ViewBuilder private var actions: some View {
        if let progress = catalog.progress {
            HStack(spacing: 12) {
                ProgressView()
                Text(progress).lineLimit(2).panelFont(.subheadline).monospacedDigit()
                Spacer(minLength: 0)
                Button("Stop") { catalog.cancel() }
                    .buttonStyle(PanelButtonStyle(.destructive))
                    .accessibilityIdentifier("sounds.stop")
            }
        } else if engine.isRunning || engine.isRestoringPlugins {
            EditorHelp("Stop audio before scanning or listening to previews.")
            Button("Stop audio…") { stopAudio = true }
                .buttonStyle(PanelButtonStyle(.destructive))
                .disabled(engine.isRestoringPlugins)
        } else {
            if !sync.pairedMacs.isEmpty {
                Toggle(isOn: Binding(get: { catalog.checksAllowed }, set: catalog.allowChecks)) {
                    Text("Allow Mac sound checks")
                        .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                        .contentShape(Rectangle())
                        .onTapGesture { catalog.allowChecks(!catalog.checksAllowed) }
                }
                    .panelFont(.headline)
                    .tint(ThemeColors.editor.ink)
                    .disabled(!catalog.checksAllowed && catalog.checking != nil)
                    .accessibilityIdentifier("sounds.checks")
                if let sound = catalog.checking {
                    HStack {
                        ProgressView()
                        Text(catalog.checksAllowed ? "Rendering \(sound)" : "Stopping…").lineLimit(1).panelFont(.subheadline)
                    }
                } else if catalog.checksAllowed {
                    EditorHelp("Paired Macs can play test chords through copies of your instruments and inserts while this page is open. Only the rendered audio is returned. Your microphone stays off.")
                } else {
                    EditorHelp("Let a paired Mac try sounds on this device until you leave this page. Your microphone stays off.")
                }
            }
            if !catalog.checksAllowed && catalog.checking == nil {
                ViewThatFits(in: .horizontal) {
                    HStack { scanActions }
                    VStack(alignment: .leading) { scanActions }
                }
                .disabled(targets.isEmpty)
            }
        }
    }

    @ViewBuilder private var scanActions: some View {
        Button(selected == nil ? "Scan all" : "Scan plug-in") {
            searching = false
            catalog.start(targets, previews: false, sync: sync)
        }
        .buttonStyle(PanelButtonStyle(.primary))
        .accessibilityIdentifier("sounds.scan")
        if !audibleUnits.isEmpty {
            Button(selected == nil ? "Preview all…" : "Make previews…") {
                searching = false
                makingPreviews = true
            }
            .buttonStyle(PanelButtonStyle(.secondary))
            .accessibilityIdentifier("sounds.preview")
        }
    }

    private func search(_ label: String, _ binding: Binding<String>) -> some View {
        HStack {
            Image(systemName: "magnifyingglass").foregroundStyle(ThemeColors.editor.secondary)
            TextField(label, text: binding)
                .textInputAutocapitalization(.never).autocorrectionDisabled()
                .focused($searching)
                .accessibilityIdentifier("sounds.search")
            if !binding.wrappedValue.isEmpty {
                Button { binding.wrappedValue = "" } label: { Image(systemName: "xmark.circle.fill") }
                    .accessibilityLabel("Clear search")
                    .frame(minWidth: 44, minHeight: 44)
            }
        }
        .editorField(focused: searching)
    }

    @ViewBuilder private func overview(_ plugins: [Plugin]) -> some View {
        if catalog.checksAllowed || catalog.checking != nil {
            EditorHelp("Turn off sound checks to scan plug-ins or save new previews.")
        } else {
            EditorHelp("Scan to share preset names, MIDI ports and controls with Keyframe on your Mac. Pick a plug-in to create optional audio previews. Private preset browsers may hide some sounds.")
        }
        search("Find a plug-in or maker", $query)
        let matches = plugins.filter { query.isEmpty || $0.name.localizedCaseInsensitiveContains(query) || $0.manufacturer.localizedCaseInsensitiveContains(query) }
        if matches.isEmpty { EditorHelp("No matching plug-ins.") }
        ForEach(matches) { plugin in
            let report = catalog.report(plugin)
            Button {
                searching = false
                selected = plugin
            } label: {
                HStack(spacing: 12) {
                    Image(systemName: plugin.kind == .instrument ? "pianokeys" : plugin.kind == .effect ? "slider.horizontal.3" : "cable.connector")
                        .frame(width: 26)
                    VStack(alignment: .leading, spacing: 3) {
                        Text(plugin.name).panelFont(.headline)
                        if let report {
                            EditorHelp("\(report.presetCount) presets · \(report.parameterCount) controls · \(report.rendered) previews")
                        } else { EditorHelp(plugin.manufacturer) }
                    }
                    Spacer(minLength: 0)
                    if report?.issue != nil {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .foregroundStyle(ThemeColors.editor.danger).accessibilityLabel("Scan warning")
                    }
                    Image(systemName: "chevron.right").panelFont(.footnote.bold())
                }
            }
            .buttonStyle(PanelButtonStyle(.secondary))
            .accessibilityIdentifier("sounds.unit." + plugin.id)
        }
    }

    @ViewBuilder private func details(_ plugin: Plugin) -> some View {
        if let item = catalog.report(plugin) {
            if let issue = item.issue { EditorHelp(issue, color: ThemeColors.editor.danger) }
            VStack(alignment: .leading, spacing: 6) {
                Text("\(plugin.manufacturer) · AU \(item.version)").panelFont(.headline)
                EditorHelp("\(item.inputs) in · \(item.outputs) out · \(Int((item.latency * 1000).rounded())) ms · \(item.receivesMIDI ? "MIDI in" : "No MIDI input")")
                if plugin.kind == .effect { EditorHelp("Preview input · Keyframe felt keys") }
                if !item.midiOutputs.isEmpty { EditorHelp("MIDI out · " + item.midiOutputs.joined(separator: ", ")) }
                EditorHelp("Scanned \(item.scannedAt.formatted(date: .abbreviated, time: .shortened))")
            }.editorPanel()
            search("Find a preset or control", $detailQuery)
            if plugin.id == SoundPatch.samplerID {
                PanelTitle("Keyframe voices")
                ForEach(SoundPatch.Voice.allCases.filter { matches($0.name) }, id: \.self) { voice in
                    sound(voice.name, sample: item.voicePreviews?[voice.rawValue])
                }
            }
            if item.presets.isEmpty {
                EditorHelp("This plug-in exposes no AU presets. Its own browser may have more sounds.")
                if let clip = item.defaultPreview { sound("Default sound", sample: clip) }
            } else {
                PanelTitle("Presets · \(item.presetCount)")
                ForEach(item.presets.indices.filter { matches(item.presets[$0].name) }, id: \.self) { index in
                    let preset = item.presets[index]
                    sound(preset.name, sample: preset.preview, issue: preset.issue)
                }
            }
            PanelTitle("Controls · \(item.parameterCount)")
            ForEach(item.parameters.indices.filter { matches(item.parameters[$0].name) || matches(item.parameters[$0].path) }, id: \.self) { index in
                let parameter = item.parameters[index]
                VStack(alignment: .leading, spacing: 3) {
                    Text(parameter.name).panelFont(.body.weight(.medium))
                    EditorHelp("\(parameter.min.formatted()) – \(parameter.max.formatted()) \(parameter.unit) · \(parameter.writable ? "Editable" : "Read only")")
                    if let choices = parameter.choices, !choices.isEmpty {
                        EditorHelp(choices.joined(separator: " · "))
                    }
                }
                .editorPanel(padding: 12)
            }
        } else {
            EditorHelp("Scan this plug-in to see the presets and controls it shares with Keyframe.")
        }
    }

    private func matches(_ text: String) -> Bool {
        detailQuery.isEmpty || text.localizedCaseInsensitiveContains(detailQuery)
    }

    private func sound(_ name: String, sample: PluginSounds.Preview?, issue: String? = nil) -> some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                Text(name).panelFont(.body)
                if let issue { EditorHelp(issue, color: ThemeColors.editor.danger) }
            }
            Spacer(minLength: 0)
            if let sample {
                let playing = catalog.playing == sample.id
                Button { catalog.listen(sample) } label: { Image(systemName: playing ? "stop.fill" : "play.fill") }
                    .buttonStyle(PanelButtonStyle(playing ? .primary : .secondary))
                    .disabled(busy || engine.isRunning || engine.isRestoringPlugins)
                    .accessibilityLabel((playing ? "Stop " : "Play ") + name)
                    .accessibilityIdentifier("sounds.listen." + name)
            }
        }
        .frame(minHeight: 44)
        .editorPanel(padding: 10)
    }
}
