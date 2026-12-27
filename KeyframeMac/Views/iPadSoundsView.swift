import SwiftUI
import KeyframeKit
import KeyframePlayback

struct IPadSoundsView: View {
    @ObservedObject var theme: ThemeProvider = .shared
    @State var library = IPadSoundLibrary()
    @State private var tabletID: UUID?
    @State private var selection: String?
    @State private var search = ""
    @State private var filter: DeviceInventory.Kind?
    private var colors: ThemeColors { theme.colors }
    private var device: DeviceInventory? { library.devices.first { $0.id == tabletID } ?? library.devices.first }

    private var units: [DeviceInventory.Plugin] {
        (device?.plugins ?? []).filter {
            (filter == nil || filter == $0.kind) &&
                (search.isEmpty || $0.name.localizedCaseInsensitiveContains(search) || $0.manufacturer.localizedCaseInsensitiveContains(search))
        }.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 14) {
                Image(systemName: "ipad").foregroundStyle(colors.accentInk)
                if let device {
                    Picker("iPad", selection: Binding(get: { device.id }, set: { tabletID = $0 })) {
                        ForEach(library.devices) { unit in Text(unit.name).tag(unit.id) }
                    }.labelsHidden().fixedSize()
                    Text("\(device.sounds?.count ?? 0) of \(device.plugins.count) scanned")
                        .monospacedDigit()
                        .foregroundStyle(colors.secondaryText)
                    Spacer()
                    Text(device.publishedAt.formatted(date: .abbreviated, time: .shortened))
                        .foregroundStyle(colors.secondaryText)
                    Button { Task { await library.reopen() } } label: { Image(systemName: "arrow.clockwise") }
                        .buttonStyle(MacButtonStyle(colors)).disabled(library.reading)
                        .help("Refresh iPad inventory")
                        .accessibilityLabel("Refresh iPad inventory")
                    Menu {
                        Button("Choose another folder…") { library.chooseFolder() }
                        Button("Disconnect folder") { library.forget() }
                    } label: { Image(systemName: "ellipsis.circle") }
                    .menuStyle(.borderlessButton).fixedSize()
                    .accessibilityLabel("Folder options")
                } else {
                    Text("iPad sounds").panelFont(.headline)
                    Spacer()
                }
                if library.reading { ProgressView().controlSize(.small) }
            }
            .padding(14)
            .background(colors.sectionBackground)
            Divider()
            if let message = library.message {
                Label(message, systemImage: "exclamationmark.triangle")
                    .foregroundStyle(colors.warning)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(12)
            }
            if let device {
                HStack(spacing: 0) {
                    sidebar(device)
                        .frame(width: 276)
                        .background(colors.sectionBackground)
                    Divider()
                    if let selected = units.first(where: { $0.id == selection }) ?? units.first {
                        SoundDetail(device: device, plugin: selected, library: library, colors: colors)
                            .id(selected.id + device.id.uuidString + String(device.publishedAt.timeIntervalSince1970))
                    } else {
                        ContentUnavailableView.search(text: search)
                    }
                }
            } else {
                VStack(spacing: 16) {
                    Image(systemName: "waveform.badge.magnifyingglass")
                        .panelFont(.system(size: 42)).foregroundStyle(colors.accentInk)
                    Text("Hear the sounds on your iPad").panelFont(.title2.bold())
                    Text("On your iPad, open Mac setlists → Sounds and run a scan. Make previews for the plug-ins you want to hear. On this Mac, choose the Keyframe folder in iCloud Drive.")
                        .multilineTextAlignment(.center)
                        .lineSpacing(3)
                        .foregroundStyle(colors.secondaryText)
                        .frame(maxWidth: 376)
                    Button("Choose Keyframe folder…") { library.chooseFolder() }
                        .buttonStyle(MacButtonStyle(colors, .primary))
                    Text("Read-only access. Your live mixer stays as it is.").panelFont(.caption)
                        .foregroundStyle(colors.secondaryText)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .foregroundStyle(colors.primaryText)
        .background(colors.windowBackground)
        .macAppearance(colors)
        .task { if library.devices.isEmpty { await library.reopen() } }
        .onChange(of: tabletID) { selection = nil; library.stop() }
        .onDisappear { library.stop() }
    }

    private func sidebar(_ tablet: DeviceInventory) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            TextField("Find a plug-in or maker", text: $search)
                .textFieldStyle(.roundedBorder)
                .accessibilityLabel("Find a plug-in or maker")
            Picker("Kind", selection: $filter) {
                Text("All").tag(DeviceInventory.Kind?.none)
                Text("Instruments").tag(Optional(DeviceInventory.Kind.instrument))
                Text("FX").tag(Optional(DeviceInventory.Kind.effect))
                Text("MIDI").tag(Optional(DeviceInventory.Kind.midi))
            }.pickerStyle(.segmented).labelsHidden()
            let visible = units
            let selected = visible.first { $0.id == selection }?.id ?? visible.first?.id
            List(visible, selection: Binding(get: { selected }, set: { selection = $0 })) { unit in
                HStack(spacing: 10) {
                    let scan = tablet.sounds?.first { $0.plugin == unit.id }
                    Image(systemName: unit.kind == .instrument ? "pianokeys" : unit.kind == .effect ? "slider.horizontal.3" : "cable.connector")
                        .frame(width: 19)
                    VStack(alignment: .leading, spacing: 4) {
                        Text(unit.name).panelFont(.headline).lineLimit(1)
                        Text(scan.map { "\($0.presetCount) presets · \($0.rendered) clips" } ?? unit.manufacturer)
                            .panelFont(.caption)
                            .opacity(0.82)
                            .lineLimit(1)
                    }
                    Spacer(minLength: 0)
                    if scan?.issue != nil {
                        Image(systemName: "exclamationmark.triangle").accessibilityLabel("Scan warning")
                    }
                }.padding(.vertical, 4)
                    .help(unit.name)
                    .tag(unit.id)
            }
            .listStyle(.plain)
            .scrollContentBackground(.hidden)
        }
        .padding(12)
    }
}

struct SoundDetail: View {
    // SwiftUI merges the two ForEach groups inside this lazy stack. A plug-in
    // can also expose duplicate parameter paths, so use a distinct index type.
    private struct ControlID: Hashable { let index: Int }
    let device: DeviceInventory?
    let plugin: DeviceInventory.Plugin
    let library: IPadSoundLibrary
    let colors: ThemeColors
    var original: SoundPatch?
    var action: String?
    var audition: ((SoundPatch?) throws -> Void)?
    var apply: ((SoundPatch?) throws -> Void)?
    @State private var report: PluginSounds?
    @State private var draft = IPadPatchDraft()
    @State private var query = ""
    @State private var issue: String?
    @State private var copied = false
    @State private var loading = true

    private var sampler: Bool { plugin.id == SoundPatch.samplerID }
    private func matches(_ name: String) -> Bool { query.isEmpty || name.localizedCaseInsensitiveContains(query) }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            VStack(alignment: .leading, spacing: 5) {
                Text(plugin.name).panelFont(.title2.bold()).lineLimit(2)
                Text([plugin.manufacturer, plugin.id, plugin.version.map { "AU \($0)" }].compactMap { $0 }.joined(separator: "  ·  "))
                    .foregroundStyle(colors.secondaryText).textSelection(.enabled)
                if let report {
                    let ports = report.midiOutputs.isEmpty ? "" : "  ·  MIDI out  " + report.midiOutputs.joined(separator: ", ")
                    Text("\(report.inputs) in / \(report.outputs) out  ·  \((report.latency * 1000).formatted(.number.precision(.fractionLength(0...1)))) ms" + ports)
                        .panelFont(.caption).foregroundStyle(colors.secondaryText)
                }
            }
            if let warning = issue ?? report?.issue {
                Text(warning).foregroundStyle(colors.warning)
            } else if loading {
                ProgressView().controlSize(.small)
            } else if report == nil && device != nil {
                Text("On your iPad, open Mac setlists → Sounds and scan this plug-in.")
                    .foregroundStyle(colors.secondaryText)
            }
            if sampler || report != nil {
                TextField("Filter presets and controls", text: $query)
                    .macField(colors)
            }
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 7) {
                    if sampler {
                        heading("Keyframe voices")
                        ForEach(SoundPatch.Voice.allCases.filter { matches($0.name) }, id: \.self) { voice in
                            sound(voice.name, clip: report?.voicePreviews?[voice.rawValue], selected: draft.voice == voice) {
                                draft = IPadPatchDraft(voice: voice)
                            }
                        }
                    }
                    if let report {
                        if let clip = report.defaultPreview, matches("Default") {
                            sound("Default sound", clip: clip)
                        }
                        if !report.presets.isEmpty {
                            heading("Presets · \(report.presetCount)")
                            ForEach(report.presets.indices.filter { matches(report.presets[$0].name) }, id: \.self) { index in
                                let preset = report.presets[index]
                                let selected = draft.preset?.number == preset.number && draft.preset?.name == preset.name
                                sound(preset.name, clip: preset.preview, selected: selected,
                                      detail: preset.issue ?? "\(preset.source == "user" ? "User" : "Factory") · \(preset.number)") {
                                    draft = IPadPatchDraft(preset: preset)
                                }
                            }
                        } else if !sampler {
                            Text("No published AU presets. The plug-in may have its own browser.").foregroundStyle(colors.secondaryText)
                        }
                        heading("Controls · \(report.parameterCount)")
                        ForEach(report.parameters.indices.filter { matches(report.parameters[$0].name) || matches(report.parameters[$0].path) }.map(ControlID.init), id: \.self) { row in
                            parameter(report.parameters[row.index])
                        }
                    }
                }.frame(maxWidth: .infinity, alignment: .leading)
            }
            if plugin.kind == .instrument {
                Divider()
                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(draft.voice?.name ?? draft.preset?.name ?? (draft.isEmpty ? (apply == nil ? "Choose a sound" : "Default sound") : "Custom patch"))
                            .panelFont(.headline).lineLimit(1)
                        Text("\(draft.edits.count) edits" + (device == nil ? " · Mac AU" : " · Clips use the saved scan")).panelFont(.caption)
                            .foregroundStyle(colors.secondaryText)
                    }
                    Spacer()
                    if let audition {
                        Button {
                            if library.checking {
                                library.stop()
                            } else {
                                do {
                                    issue = nil
                                    try audition(draft.isEmpty ? nil : draft.patch(for: plugin, report: report))
                                } catch { issue = error.localizedDescription }
                            }
                        } label: {
                            let title = device == nil || draft.voice != nil ? "Listen" : "Check on iPad"
                            Label(library.checking ? "Stop" : title, systemImage: library.checking ? "stop.fill" : "headphones")
                        }
                        .buttonStyle(MacButtonStyle(colors, library.checking ? .selected : .standard))
                        .disabled(loading || (device == nil && report == nil))
                        .accessibilityIdentifier("studio.audition")
                        .help("Hear this patch and its edits in the current cue before adding it")
                    }
                    Button("Clear") { draft = IPadPatchDraft(); issue = nil }
                        .buttonStyle(MacButtonStyle(colors)).disabled(draft.isEmpty)
                    if let apply, let action {
                        Button(action) {
                            do {
                                let patch = draft.isEmpty ? nil : try draft.patch(for: plugin, report: report)
                                try apply(patch)
                            } catch { issue = error.localizedDescription }
                        }
                        .buttonStyle(MacButtonStyle(colors, .primary))
                        .disabled(loading || (device == nil && report == nil))
                    } else {
                        Button(copied ? "Copied" : "Copy element") { copy() }
                            .buttonStyle(MacButtonStyle(colors, .primary))
                            .disabled(draft.isEmpty)
                            .help("Copy this instrument and patch as JSON for a Keyframe song")
                    }
                }
            }
        }
        .padding(20)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .task {
            defer { loading = false }
            if let original {
                draft.voice = original.voice
                for edit in original.parameters ?? [] {
                    draft.order.append(edit.path)
                    draft.edits[edit.path] = edit.value
                }
            }
            if device == nil {
                do {
                    let node = try await StageProgram(plugin.id).load()
                    try Task.checkCancellation()
                    report = InstrumentCatalog.report(node.auAudioUnit, plugin: plugin)
                } catch { issue = error.localizedDescription }
            } else if let device, let item = device.sounds?.first(where: { $0.plugin == plugin.id }) {
                do { report = try await library.details(item, device: device.id) }
                catch { issue = error.localizedDescription }
            }
            if let original, let name = original.preset {
                let matches = report?.presets.filter { $0.name == name && (original.number == nil || $0.number == original.number) } ?? []
                if matches.count == 1 { draft.preset = matches[0] }
                else {
                    draft.preset = .init(name: name, number: original.number ?? -1)
                    issue = "This preset could not be verified. Choose another or scan the plug-in again."
                }
            }
        }
        .onDisappear { library.stop() }
        .onChange(of: draft.edits) { copied = false; if library.checking { library.stop() } }
        .onChange(of: draft.preset) { if library.checking { library.stop() } }
        .onChange(of: draft.voice) { if library.checking { library.stop() } }
    }

    private func heading(_ text: String) -> some View {
        Text(text).panelFont(.headline).foregroundStyle(colors.accentInk)
            .padding(.top, 9).accessibilityAddTraits(.isHeader)
    }

    private func sound(_ name: String, clip: PluginSounds.Preview?, selected: Bool = false, detail: String? = nil,
                       choose: (() -> Void)? = nil) -> some View {
        HStack(spacing: 10) {
            if let clip, let device {
                let playing = library.playing == clip.id
                Button { library.listen(clip.id, unit: plugin.id, device: device) } label: {
                    Image(systemName: playing ? "stop.fill" : "play.fill")
                }.buttonStyle(MacButtonStyle(colors, playing ? .selected : .standard))
                    .accessibilityLabel((playing ? "Stop " : "Play ") + name)
                    .help(clip.input ?? "Play preview")
            }
            VStack(alignment: .leading, spacing: 3) {
                Text(name).panelFont(.headline)
                if let detail { Text(detail).panelFont(.caption).foregroundStyle(colors.secondaryText) }
            }
            Spacer(minLength: 0)
            if let clip {
                Text("\(clip.peakDB.formatted(.number.precision(.fractionLength(1)))) dB")
                    .panelFont(.caption).monospacedDigit().foregroundStyle(colors.secondaryText)
                    .help("Peak level before preview attenuation")
            }
            if let choose, plugin.kind == .instrument {
                Button(selected ? "Selected" : "Choose") {
                    choose()
                    copied = false
                    issue = nil
                }
                .buttonStyle(MacButtonStyle(colors, selected ? .selected : .standard))
                .accessibilityLabel((selected ? "Selected " : "Choose ") + name)
            }
        }
        .padding(10)
        .background(selected ? colors.rowHighlight : colors.sectionBackground, in: .rect(cornerRadius: ThemeStyle.radius(9)))
    }

    private func parameter(_ parameter: PluginSounds.Parameter) -> some View {
        let path = parameter.path
        let current = draft.edits[path] ?? parameter.value ?? parameter.min
        return VStack(alignment: .leading, spacing: 5) {
            HStack {
                Text(parameter.name).panelFont(.headline)
                Spacer()
                if let value = draft.edits[path] ?? parameter.value {
                    Text("\(value.formatted(.number.precision(.fractionLength(0...3)))) \(parameter.unit)")
                        .monospacedDigit()
                }
                if draft.edits[path] != nil {
                    Button { draft.edits[path] = nil } label: { Image(systemName: "arrow.uturn.backward") }
                        .buttonStyle(MacButtonStyle(colors, .plain)).accessibilityLabel("Reset " + parameter.name)
                }
            }
            if plugin.kind == .instrument, draft.voice == nil, parameter.writable, parameter.min < parameter.max {
                let value = Binding(get: { min(parameter.max, max(parameter.min, current)) }, set: { next in
                    draft.edits[path] = parameter.choices == nil && parameter.unit != "switch" ? next : next.rounded()
                })
                Slider(value: value, in: parameter.min...parameter.max).accessibilityLabel(parameter.name)
                    .accessibilityIdentifier("sound.control.\(path)")
            }
            Text("\(path)  ·  \(parameter.min.formatted()) – \(parameter.max.formatted())" + (parameter.writable ? "" : "  ·  Read only"))
                .panelFont(.caption).foregroundStyle(colors.secondaryText).textSelection(.enabled)
            if let choices = parameter.choices, !choices.isEmpty {
                Text(choices.joined(separator: " · ")).panelFont(.caption).foregroundStyle(colors.secondaryText)
            }
        }
        .padding(10)
        .background(colors.sectionBackground, in: .rect(cornerRadius: ThemeStyle.radius(9)))
    }

    private func copy() {
        do {
            let text = try draft.element(for: plugin, report: report)
            NSPasteboard.general.clearContents()
            copied = NSPasteboard.general.setString(text, forType: .string)
            if copied {
                Task {
                    try? await Task.sleep(for: .seconds(2))
                    copied = false
                }
            }
        } catch { issue = error.localizedDescription }
    }
}
