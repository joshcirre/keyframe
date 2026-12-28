import SwiftUI
import KeyframeKit

struct StudioInspector: View {
    @Bindable var studio: StudioWorkspace
    let colors: ThemeColors

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 6) {
                Picker("Inspector", selection: $studio.pane) {
                    ForEach(StudioWorkspace.Pane.allCases, id: \.self) { pane in Text(pane.rawValue).tag(pane) }
                }.pickerStyle(.segmented).labelsHidden()
                StudioIcon("xmark", "Close inspector", colors) { studio.closeInspector() }
                    .accessibilityIdentifier("studio.closeInspector")
            }.padding(.horizontal, 10).frame(height: 54)
            Divider()
            switch studio.pane {
            case .sounds:
                StudioSoundBank(studio: studio, colors: colors, source: $studio.bank,
                                search: $studio.soundSearch, kind: $studio.soundKind)
            case .layer:
                if let layer = studio.currentLayer {
                    StudioLayerEditor(studio: studio, colors: colors, element: layer)
                        .id(layer.name)
                } else {
                    VStack(spacing: 12) {
                        Image(systemName: "slider.horizontal.3").font(.title).foregroundStyle(colors.accentInk)
                        Text("Select a layer to edit its sound and how it plays.").foregroundStyle(colors.secondaryText)
                            .multilineTextAlignment(.center).frame(maxWidth: 184)
                        Button("Browse sounds") { studio.pane = .sounds }.buttonStyle(MacButtonStyle(colors))
                    }.frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            case .guitar: StudioGuitar(studio: studio, colors: colors)
            }
        }.onChange(of: studio.pane) {
            studio.sounds.stop()
            if studio.pane != .sounds { studio.cancelReplacement() }
        }
    }
}

private struct StudioSoundBank: View {
    let studio: StudioWorkspace
    let colors: ThemeColors
    @Binding var source: StudioWorkspace.Bank
    @Binding var search: String
    @Binding var kind: DeviceInventory.Kind?

    private func match(_ title: String) -> Bool { search.isEmpty || title.localizedStandardContains(search) }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            if let name = studio.replacement {
                HStack {
                    Text("Replace \(name)").panelFont(.headline).lineLimit(1).help(name)
                    Spacer()
                    Button("Cancel") { studio.inspect(name) }.buttonStyle(MacButtonStyle(colors, .plain))
                }
                Text("Keeps the layer name, cue levels and routing.").foregroundStyle(colors.secondaryText)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Picker("Sound source", selection: $source) {
                ForEach(StudioWorkspace.Bank.allCases, id: \.self) { Text($0.rawValue).tag($0) }
            }.labelsHidden().accessibilityLabel("Sound source").accessibilityIdentifier("studio.bank")
            TextField("Find a sound or maker", text: $search).macField(colors)
                .accessibilityLabel("Find a sound or maker")
            if source == .units {
                Picker("Plug-in kind", selection: $kind) {
                    Text("All").tag(DeviceInventory.Kind?.none)
                    Text("Instruments").tag(Optional(DeviceInventory.Kind.instrument))
                    Text("FX").tag(Optional(DeviceInventory.Kind.effect))
                    Text("MIDI").tag(Optional(DeviceInventory.Kind.midi))
                }.labelsHidden().pickerStyle(.segmented)
            }
            if source == .voices {
                let choices = SoundPatch.Voice.allCases.filter { match($0.name) }
                ScrollView {
                    LazyVStack(spacing: 0) {
                        ForEach(choices, id: \.self) { voice in voiceRow(voice) }
                    }
                }.overlay { if choices.isEmpty { empty("No matching voices") } }
                Text(studio.replacement == nil ? "Drag a voice onto a cue or press +. Preview uses the Mac sampler."
                     : "Choose the swap button to replace the sound in every cue.")
                    .panelFont(.callout).foregroundStyle(colors.secondaryText).fixedSize(horizontal: false, vertical: true)
            } else if source == .mac {
                let installed = studio.stage.installed.filter { match($0.name) || match($0.manufacturer) }
                ScrollView {
                    LazyVStack(spacing: 0) {
                        ForEach(installed) { plugin in
                            let sound = StudioSound(.mac(plugin.id))
                            HStack(spacing: 9) {
                                Button { studio.sheet = .macUnit(plugin.id, studio.replacement) } label: {
                                    HStack(spacing: 8) {
                                        Image(systemName: "pianokeys").foregroundStyle(colors.accentInk)
                                        soundLabel(plugin.name, detail: plugin.manufacturer)
                                        Image(systemName: "chevron.right").font(.caption)
                                    }.contentShape(Rectangle())
                                }.buttonStyle(.plain).draggable(sound)
                                add(sound, title: plugin.name)
                            }.frame(height: 54)
                            Divider()
                        }
                    }
                }
                .overlay {
                    if studio.stage.scanning { ProgressView("Finding instruments…") }
                    else if installed.isEmpty { empty(studio.stage.scanIssue ?? "No matching Mac instruments") }
                }
                .task { await studio.stage.discover() }
                HStack(alignment: .top) {
                    Text("Choose an instrument to hear its presets. The iPad needs the same Audio Unit to play it.")
                        .panelFont(.callout).foregroundStyle(colors.secondaryText).fixedSize(horizontal: false, vertical: true)
                    StudioIcon("arrow.clockwise", "Rescan Mac instruments", colors) {
                        Task { await studio.stage.discover(refresh: true) }
                    }.disabled(studio.stage.scanning)
                }
            } else if let device = studio.device {
                if source == .units {
                    let plugins = device.plugins.filter {
                        ($0.kind == kind || kind == nil) && (match($0.name) || match($0.manufacturer))
                    }.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
                    ScrollView {
                        LazyVStack(spacing: 0) {
                            ForEach(plugins) { unit in pluginRow(unit, device: device) }
                        }
                    }.overlay { if plugins.isEmpty { empty("No matching plug-ins") } }
                    Text("\(plugins.count) of \(device.plugins.count) plug-ins · \(device.sounds?.count ?? 0) scanned")
                        .panelFont(.caption).monospacedDigit().foregroundStyle(colors.secondaryText)
                } else {
                    let channels = device.channels.filter { $0.kind == .instrument && match($0.name) }
                    ScrollView {
                        LazyVStack(spacing: 0) {
                            ForEach(channels) { channel in
                                let choice = StudioSound(.channel(device.id, channel.id))
                                let names = device.plugins.filter { channel.plugins.contains($0.id) }.map(\.name)
                                HStack(spacing: 9) {
                                    soundLabel(channel.name, detail: names.joined(separator: " · "))
                                        .draggable(choice)
                                    add(choice, title: channel.name)
                                }.frame(height: 54)
                                Divider()
                            }
                        }
                    }.overlay { if channels.isEmpty { empty("No instrument channels in this iPad report.") } }
                }
            } else {
                VStack(spacing: 12) {
                    Text("Connect your iPad to see its instruments, effects and presets.")
                        .multilineTextAlignment(.center).foregroundStyle(colors.secondaryText)
                    Button("Connect iPad…") { studio.sheet = .delivery }.buttonStyle(MacButtonStyle(colors))
                }.frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .padding(14)
        .onChange(of: source) { search = ""; studio.sounds.stop() }
    }

    private func empty(_ text: String) -> some View {
        Text(text).foregroundStyle(colors.secondaryText).multilineTextAlignment(.center)
    }

    private func soundLabel(_ name: String, detail: String) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(name).panelFont(.headline).lineLimit(1)
            Text(detail).panelFont(.caption).lineLimit(1).foregroundStyle(colors.secondaryText)
        }
        .frame(maxWidth: .infinity, minHeight: 42, alignment: .leading)
        .contentShape(Rectangle()).help(name + " · " + detail)
    }

    private func add(_ choice: StudioSound, title: String) -> some View {
        let action = studio.replacement.map { "Replace \($0) with \(title)" } ?? "Add \(title) to the selected cue"
        return StudioIcon(studio.replacement == nil ? "plus" : "arrow.left.arrow.right", action, colors, .standard) {
            studio.drop([choice], at: studio.cue, replacing: studio.replacement)
        }.disabled(studio.entry == nil)
    }

    private func voiceRow(_ voice: SoundPatch.Voice) -> some View {
        let sound = StudioSound(.voice(voice))
        let patch = SoundPatch(voice: voice)
        let playing = studio.sounds.playingVoice == patch
        let role = sound.makeLayer(on: nil, guitar: studio.isGuitar)?.bloomPart?.rawValue.capitalized
        return VStack(spacing: 0) {
            HStack(spacing: 10) {
                StudioIcon(playing ? "stop.fill" : "play.fill", (playing ? "Stop " : "Preview ") + voice.name,
                           colors, playing ? .selected : .standard) { studio.sounds.listen(patch) }
                soundLabel(voice.name, detail: role.map { "Bloom · " + $0 } ?? "Sampler · Keyboard")
                    .draggable(sound)
                add(sound, title: voice.name)
            }.frame(height: 56)
            Divider()
        }
    }

    private func pluginRow(_ plugin: DeviceInventory.Plugin, device: DeviceInventory) -> some View {
        let sound = StudioSound(.instrument(device.id, plugin.id))
        let report = device.sounds?.first { $0.plugin == plugin.id }
        let detail = report.map { "\($0.presetCount) presets · \($0.rendered) clips" } ?? plugin.manufacturer
        return VStack(spacing: 0) {
            HStack(spacing: 7) {
                let browse = Button { studio.sheet = .sound(plugin.id, studio.replacement) } label: {
                    HStack(spacing: 9) {
                        Image(systemName: plugin.kind == .instrument ? "pianokeys" : plugin.kind == .effect ? "slider.horizontal.3" : "cable.connector")
                            .frame(width: 20).foregroundStyle(colors.accentInk)
                        soundLabel(plugin.name, detail: detail)
                        Image(systemName: "chevron.right").foregroundStyle(colors.secondaryText)
                    }.contentShape(Rectangle())
                }.buttonStyle(.plain).accessibilityLabel("Browse \(plugin.name), \(detail)")
                if plugin.kind == .instrument {
                    browse.draggable(sound)
                    add(sound, title: plugin.name).draggable(sound)
                } else { browse }
            }.frame(height: 54)
            Divider()
        }
    }
}

struct StudioSoundSheet: View {
    let studio: StudioWorkspace
    let colors: ThemeColors
    let pluginID: String
    let replacing: String?
    var local = false
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text(local ? "Mac instrument" : "iPad sound").panelFont(.headline)
                Spacer()
                Button("Close") { dismiss() }.keyboardShortcut(.cancelAction).buttonStyle(MacButtonStyle(colors))
            }.padding(12).background(colors.sectionBackground)
            Divider()
            if let problem = studio.sounds.message {
                Text(problem).foregroundStyle(colors.error).padding(10)
            }
            let device = local ? nil : studio.device
            if let plugin = (local ? studio.stage.installed : device?.plugins ?? []).first(where: { $0.id == pluginID }) {
                let old = studio.entry?.song.elements?.first { $0.name == replacing && $0.plugin == plugin.id }?.patch
                SoundDetail(device: device, plugin: plugin, library: studio.sounds, colors: colors,
                            original: old, action: replacing == nil ? "Add to cue" : "Apply patch",
                            audition: { patch in
                    try studio.preview(element(plugin, patch), replacing: replacing, local: local)
                }) { patch in
                    try studio.install(element(plugin, patch), in: studio.cue, replacing: replacing)
                    dismiss()
                }
            } else {
                ContentUnavailableView(local ? "Rescan your Mac instruments" : "Refresh your iPad report",
                                       systemImage: local ? "desktopcomputer" : "ipad")
            }
        }
        .frame(width: 700, height: 560)
        .foregroundStyle(colors.primaryText).background(colors.windowBackground)
    }

    private func element(_ plugin: DeviceInventory.Plugin, _ patch: SoundPatch?) -> KeyframeKit.Element {
        var part = KeyframeKit.Element.instrument(plugin.id, name: patch?.voice?.name ?? patch?.preset ?? plugin.name, patch: patch)
        if studio.isGuitar {
            let mapped = patch?.voice.flatMap { StudioSound(.voice($0)).makeLayer(on: nil, guitar: true) }
            part.setPart(mapped?.bloomPart ?? .pad)
            part.bloomStyle = mapped?.bloomStyle
        }
        return part
    }
}

private struct StudioLayerEditor: View {
    let studio: StudioWorkspace
    let colors: ThemeColors
    let element: KeyframeKit.Element
    @State private var newName = ""
    @State private var renaming = false

    private func change(_ key: String? = nil, _ block: (inout KeyframeKit.Element) -> Void) {
        guard let index = studio.entry?.song.elements?.firstIndex(where: { $0.name == element.name }) else { return }
        studio.update(key.map { element.name + $0 }) {
            guard var layer = $0.song.elements?[index] else { return }
            block(&layer)
            $0.song.elements?[index] = layer
            _ = try $0.song.bloomSlots()
        }
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 15) {
                HStack {
                    Text(element.name).panelFont(.title3.bold()).lineLimit(2)
                    Spacer()
                    StudioIcon("pencil", "Rename layer", colors) { newName = element.name; renaming = true }
                        .popover(isPresented: $renaming) { rename }
                }
                if let patch = element.patch, let voice = patch.voice {
                    program(voice, patch)
                } else if let channel = element.channel {
                    Label(channel, systemImage: "ipad").foregroundStyle(colors.secondaryText)
                    Text("Uses the channel’s saved instrument and effects.").panelFont(.callout)
                } else if let plugin = element.plugin {
                    let unit = studio.device?.plugins.first { $0.id == plugin }
                    let mac = studio.stage.installed.first { $0.id == plugin }
                    Text(unit?.name ?? mac?.name ?? plugin).textSelection(.enabled)
                    Text(element.patch?.preset ?? "Default sound").foregroundStyle(colors.secondaryText)
                    HStack {
                        if unit != nil {
                            Button("iPad patch…") { studio.sheet = .sound(plugin, element.name) }
                                .buttonStyle(MacButtonStyle(colors))
                        }
                        if mac != nil {
                            Button("Mac patch…") { studio.sheet = .macUnit(plugin, element.name) }
                                .buttonStyle(MacButtonStyle(colors))
                        } else if unit == nil {
                            Text("Check the Mac or iPad sound library.").foregroundStyle(colors.secondaryText)
                        }
                    }.task { if plugin != SoundPatch.samplerID { await studio.stage.discover() } }
                }
                Button("Change sound…") { studio.browse(replacing: element.name) }
                    .buttonStyle(MacButtonStyle(colors))
                    .help("Replace the instrument in every cue and keep its mix and routing")
                Divider()
                routing
                Divider()
                Button("Remove layer from song") { studio.removeLayer(element.name) }
                    .buttonStyle(MacButtonStyle(colors, .danger))
            }.padding(16)
        }.onDisappear { studio.sounds.stop() }
    }

    private var rename: some View {
        VStack(spacing: 10) {
            TextField("Layer name", text: $newName).macField(colors)
            Button("Rename") {
                let title = newName.trimmingCharacters(in: .whitespacesAndNewlines)
                guard var song = studio.entry?.song else { return }
                do {
                    try song.renameLayer(element.name, to: title)
                    studio.update { $0.song = song }
                    studio.inspect(title)
                    renaming = false
                } catch { studio.problem = error.localizedDescription; renaming = false }
            }.buttonStyle(MacButtonStyle(colors, .primary)).keyboardShortcut(.defaultAction)
        }.padding(12).frame(width: 256).macAppearance(colors)
    }

    private func program(_ voice: SoundPatch.Voice, _ patch: SoundPatch) -> some View {
        let values = VoiceBank.defaults(for: voice)
        let playing = studio.stage.listening && studio.stage.solo == element.name
        return Group {
            Picker("Voice", selection: Binding(get: { voice }, set: { next in
                studio.sounds.stop()
                change { $0.patch = SoundPatch(voice: next) }
            })) {
                ForEach(SoundPatch.Voice.allCases, id: \.self) { Text($0.name).tag($0) }
            }
            StudioSlider("Attack", value: patch.attack ?? values.attack, range: 0.001...4, unit: "s", colors: colors) { value in
                change("attack") { $0.patch?.attack = value }
            }
            StudioSlider("Release", value: patch.release ?? values.release, range: 0.02...6, unit: "s", colors: colors) { value in
                change("release") { $0.patch?.release = value }
            }
            StudioSlider("Tone", value: patch.tone ?? values.tone, range: 0...1, unit: "%", colors: colors) { value in
                change("tone") { $0.patch?.tone = value }
            }
            HStack {
                Button {
                    if playing { studio.stage.stop() } else { studio.stage.listen(only: element.name) }
                } label: {
                    Label(playing ? "Stop" : "Solo layer", systemImage: playing ? "stop.fill" : "headphones")
                }.buttonStyle(MacButtonStyle(colors, playing ? .selected : .standard))
                Spacer()
                Button("Reset") { change { $0.patch = SoundPatch(voice: voice) } }
                    .buttonStyle(MacButtonStyle(colors, .plain)).disabled(patch == SoundPatch(voice: voice))
            }.onChange(of: patch) { studio.sounds.stop() }
        }
    }

    private var routing: some View {
        VStack(alignment: .leading, spacing: 12) {
            StudioCaption("Play from", colors)
            Picker("Play from", selection: Binding(get: { element.bloomPart }, set: { next in change { $0.setPart(next) } })) {
                Text("Keyboard").tag(BloomPart?.none)
                ForEach(BloomPart.allCases, id: \.self) { part in Text("Bloom · \(part.rawValue.capitalized)").tag(Optional(part)) }
            }.labelsHidden()
            if element.bloomPart != nil {
                Picker("Style", selection: Binding(get: { element.bloomStyle ?? .simple }, set: { next in change { $0.bloomStyle = next } })) {
                    ForEach(element.availableStyles, id: \.self) { style in
                        Text(style == .fastArpeggio ? "Fast arpeggio" : style == .movingLine ? "Moving line" : style.rawValue.capitalized).tag(style)
                    }
                }
                Picker("Slot", selection: Binding(get: { element.bloomSlot ?? 0 }, set: { next in
                    change { $0.bloomSlot = next == 0 ? nil : next }
                })) {
                    Text("Automatic").tag(0)
                    ForEach(1...6, id: \.self) { number in Text("\(number)").tag(number) }
                }
                StudioSlider("Velocity", value: Double(element.bloomVelocity ?? 70), range: 1...127,
                             unit: "", colors: colors, step: 1) { value in change("velocity") { $0.bloomVelocity = Int(value) } }
            }
        }
    }
}

private struct StudioGuitar: View {
    let studio: StudioWorkspace
    let colors: ThemeColors
    @State private var confirm = false
    private var setup: GuitarSetup { studio.draft?.guitar ?? GuitarSetup() }
    private var hasParts: Bool { studio.draft?.entries.contains { $0.song.usesBloom } == true }

    private func change(_ key: String? = nil, _ change: (inout GuitarSetup) -> Void) {
        var next = setup
        change(&next)
        studio.edit(key) { $0.guitar = next }
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 15) {
                Label("Acoustic guitar", systemImage: "guitars").panelFont(.headline)
                Text("Bloom follows your guitar and plays the assigned layers. On Mac, choose Play live in Stage to use your audio input.")
                    .foregroundStyle(colors.secondaryText).fixedSize(horizontal: false, vertical: true)
                if studio.isGuitar {
                    if !hasParts {
                        Label("Assign a Bloom part in Layer or add a new sound.", systemImage: "info.circle")
                            .foregroundStyle(colors.warning).fixedSize(horizontal: false, vertical: true)
                    }
                    input
                    Divider()
                    StudioCaption("Bloom · whole set", colors)
                    Stepper("Capo  \(setup.capo ?? 0)", value: Binding(get: { setup.capo ?? 0 }, set: { value in
                        change { $0.capo = value }
                    }), in: 0...11).monospacedDigit()
                    StudioSlider("Gate", value: setup.gate ?? -55, range: -80 ... -25, unit: "dB", colors: colors, step: 1) { value in
                        change("gate") { $0.gate = value }
                    }
                    StudioSlider("Dynamics", value: setup.dynamics ?? 60, range: 0...100, unit: "%", colors: colors, step: 1) { value in
                        change("dynamics") { $0.dynamics = value }
                    }
                    StudioSlider("Ending fade", value: setup.fade ?? 4, range: 1...20, unit: "s", colors: colors, step: 0.1) { value in
                        change("ending") { $0.fade = value }
                    }
                    Divider()
                    Button("Switch to keyboard") {
                        if hasParts { confirm = true } else { studio.edit { $0.guitar = nil } }
                    }.buttonStyle(MacButtonStyle(colors))
                } else {
                    Button("Use Bloom for new layers") { studio.edit { $0.guitar = GuitarSetup() } }
                        .buttonStyle(MacButtonStyle(colors, .primary))
                    Text("For an existing layer, select it and choose a Bloom part under Play from.")
                        .foregroundStyle(colors.secondaryText).fixedSize(horizontal: false, vertical: true)
                }
            }.padding(16)
        }
        .confirmationDialog("Switch all layers in this set to keyboard?", isPresented: $confirm) {
            Button("Switch all layers", role: .destructive) {
                studio.edit { show in
                    show.guitar = nil
                    for index in show.entries.indices {
                        let elements = show.entries[index].song.elements
                        show.entries[index].song.elements = elements?.map { layer in
                            var copy = layer
                            copy.setPart(nil)
                            return copy
                        }
                    }
                }
            }
            Button("Cancel", role: .cancel) {}
        } message: { Text("This clears the guitar settings and Bloom assignments for this arrangement. Sounds and cue levels stay in place.") }
    }

    private var input: some View {
        let names = (studio.device?.channels ?? []).filter { $0.kind == .audioInput }.map(\.name)
        let values = Set(names + [setup.channel].compactMap { $0 }).sorted()
        return VStack(alignment: .leading, spacing: 12) {
            Picker("iPad input", selection: Binding(get: { setup.channel }, set: { next in change { $0.channel = next } })) {
                Text("Automatic").tag(String?.none)
                ForEach(values, id: \.self) { name in Text(name).tag(Optional(name)) }
            }
            Toggle("Set dry level on open", isOn: Binding(get: { setup.level != nil }, set: { on in
                change { $0.level = on ? 0.7 : nil }
            }))
            if let level = setup.level {
                StudioSlider("Dry guitar", value: level, range: 0...1, unit: "%", colors: colors) { value in
                    change("dry") { $0.level = value }
                }
            } else {
                Text("Keeps the input’s level and mute state on iPad.").foregroundStyle(colors.secondaryText)
            }
        }
    }
}

struct StudioSlider: View {
    let name: String
    let value: Double
    let range: ClosedRange<Double>
    let unit: String
    let colors: ThemeColors
    let step: Double?
    let set: (Double) -> Void

    init(_ name: String, value: Double, range: ClosedRange<Double>, unit: String,
         colors: ThemeColors, step: Double? = nil, set: @escaping (Double) -> Void) {
        self.name = name
        self.value = value
        self.range = range
        self.unit = unit
        self.colors = colors
        self.step = step
        self.set = set
    }
    var body: some View {
        let percent = unit == "%" && range.upperBound == 1
        let number = percent ? value * 100 : value
        let label = number.formatted(.number.precision(.fractionLength(0...(percent ? 0 : 3)))) + (unit == "%" || unit.isEmpty ? "" : " ") + unit
        let level = Binding(get: { min(range.upperBound, max(range.lowerBound, value)) }, set: set)
        VStack(spacing: 3) {
            HStack {
                Text(name)
                Spacer()
                Text(label).font(TEFonts.mono(12, weight: .medium)).foregroundStyle(colors.secondaryText)
            }
            Group {
                if let step { Slider(value: level, in: range, step: step) }
                else { Slider(value: level, in: range) }
            }.accessibilityLabel(name).accessibilityValue(label)
        }
    }
}
