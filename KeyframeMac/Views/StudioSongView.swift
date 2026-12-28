import SwiftUI
import UniformTypeIdentifiers
import KeyframeKit

/// Pass a local sound reference, never an arbitrary plug-in recipe from an
/// external drop. Resolve it against the current tablet at the time of drop.
struct StudioSound: Codable, Transferable {
    private static let session = UUID()
    private let origin: UUID
    let source: Source
    enum Source: Codable { case voice(SoundPatch.Voice), mac(String), instrument(UUID, String), channel(UUID, UUID) }

    init(_ source: Source) {
        origin = Self.session
        self.source = source
    }

    static var transferRepresentation: some TransferRepresentation {
        CodableRepresentation(contentType: UTType(exportedAs: "com.keyframe.studio-layer", conformingTo: .data))
            .visibility(.ownProcess)
    }

    func makeLayer(on tablet: DeviceInventory?, guitar: Bool, mac: [DeviceInventory.Plugin] = []) -> KeyframeKit.Element? {
        guard origin == Self.session else { return nil }
        var layer: KeyframeKit.Element
        var part: BloomPart = .pad
        switch source {
        case .voice(let voice):
            layer = .instrument(SoundPatch.samplerID, name: voice.name, patch: .init(voice: voice))
            switch voice {
            case .steel: part = .steel
            case .bass: part = .bass
            case .strings: part = .strings
            case .pulse: part = .synth
            default: break
            }
        case .mac(let id):
            guard let unit = mac.first(where: { $0.id == id && $0.kind == .instrument }) else { return nil }
            layer = .instrument(id, name: unit.name)
        case .instrument(let deviceID, let id):
            guard let tablet, tablet.id == deviceID,
                  let plugin = tablet.plugins.first(where: { $0.id == id && $0.kind == .instrument }) else { return nil }
            layer = .instrument(id, name: plugin.name)
        case .channel(let deviceID, let id):
            guard let tablet, tablet.id == deviceID,
                  let channel = tablet.channels.first(where: { $0.id == id && $0.kind == .instrument }) else { return nil }
            layer = .existingChannel(channel.name)
        }
        if guitar {
            layer.setPart(part)
            if part == .synth { layer.bloomStyle = .strums }
        }
        return layer
    }
}

extension StudioWorkspace {
    @discardableResult
    func drop(_ sounds: [StudioSound], at cue: Int, replacing name: String? = nil) -> Bool {
        guard !busy, entry != nil, sounds.count == 1,
              let element = sounds.first?.makeLayer(on: device, guitar: isGuitar, mac: stage.installed) else { return false }
        do {
            try install(element, in: cue, replacing: name)
            return true
        } catch {
            problem = error.localizedDescription
            return false
        }
    }

    func moveCue(_ delta: Int) {
        let from = cue, to = cue + delta
        guard let sections = entry?.song.sections, sections.indices.contains(from), sections.indices.contains(to) else { return }
        update { $0.song.sections?.swapAt(from, to) }
        selectCue(to)
    }

    func duplicateCue() {
        let index = cue
        guard let sections = entry?.song.sections, sections.indices.contains(index) else { return }
        var copy = sections[index]
        copy.name = "\(copy.name) copy".uniqueStudioName(among: sections.map(\.name))
        update { $0.song.sections?.insert(copy, at: index + 1) }
        selectCue(index + 1)
    }

    func removeCue() {
        let index = cue
        guard let sections = entry?.song.sections, sections.count > 1, sections.indices.contains(index) else { return }
        update { $0.song.sections?.remove(at: index) }
        selectCue(min(index, sections.count - 2))
    }
}

struct StudioSongView: View {
    let studio: StudioWorkspace
    let colors: ThemeColors
    let entry: StudioEntry
    let layout: SetupLayout
    @State private var dropping = false
    @State private var revealNotes = false
    @State private var levels: [Int: [String: Double]] = [:]
    @State private var editingCell: Cell?

    private struct Cell: Hashable {
        let row: UUID
        let cue: Int
        let layer: String
    }

    private var sections: [KeyframeKit.SongSection] { entry.song.sections ?? [] }
    private var layers: [KeyframeKit.Element] { entry.song.elements ?? [] }
    private var current: KeyframeKit.SongSection? { sections.indices.contains(studio.cue) ? sections[studio.cue] : nil }
    private var stage: StudioStage { studio.stage }

    var body: some View {
        GeometryReader { geometry in
            let small = geometry.size.height < 610
            let margin: CGFloat = geometry.size.width < 625 ? 15 : 24
            VStack(spacing: 0) {
                if layout == .runSheet, let draft = studio.draft {
                    StudioRunSheet(studio: studio, colors: colors, draft: draft)
                    Divider()
                    VStack(alignment: .leading, spacing: 0) {
                        HStack {
                            Button(entry.title) { studio.sheet = .song }
                                .buttonStyle(.plain).panelFont(.headline).lineLimit(1)
                            Image(systemName: "chevron.right").font(.caption).foregroundStyle(colors.secondaryText)
                            Text(current?.name ?? "Full song").panelFont(.headline).lineLimit(1)
                            Spacer(minLength: 6)
                            partActions
                            playback
                        }.frame(height: 43)
                        chordStrip
                        compactMix
                    }.padding(.horizontal, margin)
                } else {
                    ScrollView {
                        VStack(alignment: .leading, spacing: 0) {
                            title
                            HStack(spacing: 5) {
                                StudioCaption("Parts", colors)
                                partActions
                                Spacer(minLength: 0)
                                playback
                            }.padding(.bottom, small ? 6 : 10)
                            if layout == .grid {
                                grid(width: geometry.size.width - margin * 2)
                            } else {
                                StudioPads(studio: studio, colors: colors, entry: entry, compact: false)
                                    .frame(height: small ? 105 : 134)
                            }
                            chordStrip
                            if layout == .board || layers.isEmpty || !entry.song.usesSectionMix {
                                mix(compact: small)
                            } else {
                                mixHeader
                            }
                            reminders.padding(.vertical, 10)
                        }
                        .padding(.horizontal, margin)
                        .padding(.top, small ? 7 : 14)
                    }
                    .id(entry.id)
                }
                Divider()
                navigation
            }
        }
        .onChange(of: entry.id) { levels = [:]; revealNotes = false; editingCell = nil }
        .onChange(of: sections.map(\.name)) { levels = [:]; editingCell = nil }
        .onChange(of: layout) { editingCell = nil }
    }

    private var title: some View {
        HStack(spacing: 12) {
            Button { studio.sheet = .song } label: {
                HStack(spacing: 8) {
                    Text(entry.title).font(TEFonts.legend(37)).lineLimit(2).minimumScaleFactor(0.65)
                    Image(systemName: "pencil").foregroundStyle(colors.secondaryText)
                }.contentShape(Rectangle())
            }
            .buttonStyle(.plain).help("Edit song details").accessibilityIdentifier("studio.editSong")
            Spacer(minLength: 3)
            metric("Key", entry.soundingKey?.name)
            Divider().frame(height: 24)
            metric("BPM", entry.tempo?.formatted() ?? stage.current.map { "\($0.bpm)*" })
            Divider().frame(height: 24)
            metric("Time", entry.song.timeSignature)
            if let played = entry.song.playedKey?.name {
                Divider().frame(height: 24)
                metric("Play", played)
            }
        }.frame(minHeight: 51).padding(.bottom, 5)
    }

    private func metric(_ title: String, _ value: String?) -> some View {
        Button { studio.sheet = .song } label: {
            VStack(spacing: 2) {
                Text(value ?? "—").font(TEFonts.mono(18, weight: .semibold))
                    .foregroundStyle(value == nil ? colors.warning : colors.primaryText)
                Text(title.uppercased()).font(TEFonts.mono(10)).foregroundStyle(colors.secondaryText)
            }.lineLimit(1).fixedSize().frame(minWidth: 40, minHeight: 38).contentShape(Rectangle())
        }.buttonStyle(.plain)
            .accessibilityLabel("Edit \(title), \(value ?? "unset")")
            .help(value?.hasSuffix("*") == true ? "Using the rehearsal tempo. Click to set BPM." : "Edit \(title.lowercased())")
    }

    @ViewBuilder private var partActions: some View {
        if !sections.isEmpty {
            Menu {
                Button("Edit part…") { studio.sheet = .cue(studio.cue) }
                Button("Duplicate part") { studio.duplicateCue() }
                Divider()
                Button("Move earlier") { studio.moveCue(-1) }.disabled(studio.cue == 0)
                Button("Move later") { studio.moveCue(1) }.disabled(studio.cue + 1 >= sections.count)
                Divider()
                Button("Remove part", role: .destructive) { studio.removeCue() }.disabled(sections.count <= 1)
            } label: {
                Image(systemName: "ellipsis.circle").frame(width: 24, height: 26)
            }.menuStyle(.borderlessButton).fixedSize().accessibilityLabel("Part actions")
                .help("Edit, copy, move or remove this part")
        }
        StudioIcon("plus", "Add part", colors) { studio.sheet = .cue(sections.count) }
            .accessibilityIdentifier("studio.addCue")
    }

    private var playback: some View {
        HStack(spacing: 6) {
            StudioIcon("forward.end", stage.autoAdvance ? "Loop this part" : "Play through the set", colors,
                       stage.autoAdvance ? .selected : .plain) { stage.setAdvance(!stage.autoAdvance) }
                .disabled(stage.chartProblem != nil || (layers.isEmpty && !stage.autoAdvance))
            Button { stage.togglePlayback() } label: {
                HStack(spacing: 7) {
                    Image(systemName: stage.listening ? "stop.fill" : "play.fill")
                        .foregroundStyle(stage.listening ? colors.accentText : colors.accentInk)
                    Text(stage.listening ? "Stop" : "Listen")
                }.frame(width: 62)
            }
            .buttonStyle(MacButtonStyle(colors, stage.listening ? .selected : .standard))
            .disabled(!stage.listening && (layers.isEmpty || stage.chartProblem != nil))
            .accessibilityIdentifier("studio.listen")
            .help("Loop this part with its chords and mix")
        }
    }

    private var chordStrip: some View {
        HStack(spacing: 8) {
            Button { studio.sheet = .cue(studio.cue) } label: {
                HStack(spacing: 10) {
                    if let cue = stage.current, !cue.chords.isEmpty {
                        Text(cue.soundingChords.joined(separator: "   |   "))
                            .font(TEFonts.display(16, weight: .semibold)).lineLimit(1)
                    } else {
                        Text("Add chords").foregroundStyle(colors.secondaryText)
                    }
                    Image(systemName: "pencil").foregroundStyle(colors.secondaryText)
                }.frame(minHeight: 34).contentShape(Rectangle())
            }.buttonStyle(.plain).help(stage.current?.chordLabel ?? "Edit chords")
            Spacer(minLength: 4)
            if let notes = current?.notes, !notes.isEmpty {
                Text(notes).foregroundStyle(colors.secondaryText).lineLimit(1).help(notes)
            }
            Button { studio.sheet = .cue(studio.cue) } label: {
                Label((current?.fadeSeconds ?? 0).formatted() + " s", systemImage: "arrow.triangle.swap")
                    .monospacedDigit().fixedSize()
            }.buttonStyle(MacButtonStyle(colors, .plain)).help("Edit part, bars and transition")
        }.frame(height: 46)
    }

    private var mixHeader: some View {
        HStack(spacing: 10) {
            StudioCaption(entry.song.usesBloom ? "Bloom" : "Mix", colors)
            Text("/").foregroundStyle(colors.secondaryText)
            Text(current?.name ?? "Full song").panelFont(.headline).lineLimit(1)
            if entry.song.usesSectionMix {
                StudioCaption("\(layers.filter { (entry.song.level($0.name, in: studio.cue) ?? 0) > 0 }.count) on", colors)
            }
            Spacer(minLength: 0)
            Button { studio.browse() } label: {
                Label("Layer", systemImage: "plus")
            }.buttonStyle(MacButtonStyle(colors, .plain)).accessibilityLabel("Browse layers")
                .accessibilityIdentifier("studio.addLayer")
        }.frame(height: 41)
    }

    /// Let the order use most of the height, even on a 13-inch Mac.
    /// Selecting a level uses the same edit controls as Grid.
    private var compactMix: some View {
        HStack(spacing: 12) {
            ScrollView(.horizontal) {
                HStack(spacing: 8) {
                    ForEach(layers, id: \.name) { layer in
                        HStack(spacing: 6) {
                            Button { studio.inspect(layer.name) } label: {
                                Text(layer.name).panelFont(.subheadline.weight(.semibold))
                                    .lineLimit(1).frame(maxWidth: 124, alignment: .leading)
                                    .frame(height: 44).contentShape(Rectangle())
                            }.buttonStyle(.plain).help("Edit " + layer.name)
                            gridCell(layer.name, in: studio.cue).frame(width: 63)
                        }
                        Divider().frame(height: 25)
                    }
                }
            }
            Button { studio.browse() } label: { Label("Layer", systemImage: "plus") }
                .buttonStyle(MacButtonStyle(colors, .plain)).accessibilityLabel("Browse layers")
                .accessibilityIdentifier("studio.addLayer")
        }.frame(height: 59)
    }

    private var enablePartLevels: some View {
        VStack(alignment: .leading, spacing: 9) {
            Text("This song uses the iPad’s current faders. Part levels start each layer at 70%.")
                .foregroundStyle(colors.secondaryText).fixedSize(horizontal: false, vertical: true)
            Button("Use part levels") {
                studio.update {
                    if $0.song.sections?.isEmpty != false { $0.song.addSection("Full song") }
                    $0.song.startSectionMix()
                }
            }.buttonStyle(MacButtonStyle(colors))
        }
    }

    // Keep four layers above the transport at the minimum window height.
    // Leave the full fader and patch targets in place when rows tighten.
    private func mix(compact: Bool) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            Divider()
            mixHeader
            Divider()
            if layers.isEmpty {
                Button { studio.browse() } label: {
                    Label("Choose a sound or drop one here", systemImage: "square.stack.3d.up")
                        .panelFont(.headline).frame(maxWidth: .infinity, minHeight: 92)
                        .contentShape(Rectangle())
                }.buttonStyle(.plain).foregroundStyle(colors.accentInk)
            } else if !entry.song.usesSectionMix {
                enablePartLevels.padding(.vertical, 12)
            }
            ForEach(layers, id: \.name) { layer in
                layerRow(layer).frame(height: compact ? 43 : 54)
                Divider()
            }
        }
        .overlay {
            if dropping { RoundedRectangle(cornerRadius: ThemeStyle.radius(8)).strokeBorder(colors.accentInk, lineWidth: 2) }
        }
        .dropDestination(for: StudioSound.self, action: { items, _ in studio.drop(items, at: studio.cue) },
                         isTargeted: { dropping = $0 })
    }

    private func layerName(_ layer: KeyframeKit.Element, glyph: Bool) -> some View {
        let role = layer.bloomPart?.rawValue.capitalized ?? (layer.channel != nil ? "iPad channel" : "Keyboard")
        let detail = [role, layer.bloomStyle?.rawValue.capitalized].compactMap { $0 }.joined(separator: " · ")
        return Button { studio.inspect(layer.name) } label: {
            HStack(spacing: 10) {
                if glyph {
                    LayerGlyph(role: role).stroke(style: .init(lineWidth: 1.7, lineCap: .round, lineJoin: .round))
                        .frame(width: 31, height: 18).accessibilityHidden(true)
                }
                VStack(alignment: .leading, spacing: 3) {
                    Text(layer.name).font(TEFonts.display(15, weight: .semibold)).lineLimit(1)
                    Text(detail).panelFont(.caption).foregroundStyle(colors.secondaryText).lineLimit(1)
                }
                Spacer(minLength: 0)
                Image(systemName: "chevron.right").font(.caption).foregroundStyle(colors.secondaryText)
            }.frame(maxWidth: .infinity, minHeight: 38).contentShape(Rectangle())
        }
        .buttonStyle(.plain).help("Edit \(layer.name) patch and routing").accessibilityLabel("Edit layer \(layer.name)")
        .accessibilityIdentifier("studio.layer." + layer.name)
    }

    private func layerRow(_ layer: KeyframeKit.Element) -> some View {
        let name = layer.name, index = studio.cue
        let explicit = entry.song.usesSectionMix
        let active = !explicit || entry.song.level(name, in: index) != nil
        let selected = studio.inspectorVisible && studio.layer == name && studio.pane == .layer
        let solo = stage.listening && stage.solo == name
        return GeometryReader { geometry in
            HStack(spacing: geometry.size.width > 575 ? 14 : 6) {
                mute(name, in: index)
                layerName(layer, glyph: geometry.size.width >= 570)
                    .frame(width: max(112, min(265, geometry.size.width * 0.32)))
                if explicit {
                    fader(name, in: index)
                } else {
                    Spacer()
                    Text("iPad level").foregroundStyle(colors.secondaryText)
                }
                StudioIcon(stage.problems[name] == nil ? "desktopcomputer" : "exclamationmark.triangle",
                           "Choose a Mac sound for \(name)", colors, stage.problems[name] == nil ? .plain : .danger) {
                    studio.sheet = .macSound(name)
                }.accessibilityIdentifier("studio.mapping." + name)
                Button { stage.toggleSolo(name) } label: {
                    Text("S").font(TEFonts.mono(13, weight: .semibold))
                }
                .buttonStyle(MacButtonStyle(colors, solo ? .selected : .standard))
                .accessibilityIdentifier("studio.solo." + name)
                .accessibilityLabel(solo ? "Return to part mix" : "Listen to \(name) alone")
                .help(solo ? "Return to part mix" : "Listen to \(name) alone")
                .disabled(stage.chartProblem != nil)
            }
            .foregroundStyle(active ? colors.primaryText : colors.secondaryText)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .background(selected ? colors.rowHighlight : .clear)
    }

    private func mute(_ name: String, in index: Int) -> some View {
        let amount = entry.song.level(name, in: index)
        let active = !entry.song.usesSectionMix || amount != nil
        let last = levels[index]?[name] ?? 0.7
        return Button {
            if let amount { levels[index, default: [:]][name] = amount }
            studio.update { $0.song.setLevel(active ? nil : last, for: name, in: index) }
        } label: {
            RoundedRectangle(cornerRadius: ThemeStyle.radius(4))
                .fill(active ? colors.accent : colors.controlBackground)
                .overlay {
                    if active {
                        Image(systemName: "checkmark").font(.caption.bold()).foregroundStyle(colors.accentText)
                    } else {
                        RoundedRectangle(cornerRadius: ThemeStyle.radius(4)).strokeBorder(colors.secondaryText)
                    }
                }
                .frame(width: 19, height: 19).frame(width: 28, height: 32).contentShape(Rectangle())
        }
        .buttonStyle(.plain).disabled(!entry.song.usesSectionMix)
        .accessibilityLabel((active ? "Mute " : "Enable ") + name)
        .accessibilityIdentifier("studio.mute." + name)
        .help((active ? "Mute " : "Enable ") + name)
    }

    private func fader(_ name: String, in index: Int) -> some View {
        let amount = entry.song.level(name, in: index)
        let binding = Binding<Double>(get: {
            studio.entry?.song.level(name, in: index) ?? levels[index]?[name] ?? 0.7
        }, set: { level in
            guard studio.row == entry.id else { return }
            studio.update("gain-\(index)-\(name)") { $0.song.setLevel(level, for: name, in: index) }
        })
        return HStack(spacing: 10) {
            StudioLevelFader(value: binding, label: name + " level", colors: colors)
                .disabled(amount == nil).opacity(amount == nil ? 0.38 : 1)
                .accessibilityLabel("\(name) level").accessibilityValue(amount.map { $0.formatted(.percent) } ?? "Muted")
                .accessibilityIdentifier("studio.gain." + name)
                .frame(minWidth: 68, maxWidth: .infinity)
            Text(amount.map { $0.formatted(.percent.precision(.fractionLength(0))) } ?? "Off")
                .font(TEFonts.mono(13, weight: .medium)).frame(width: 44, alignment: .trailing)
        }
    }

    private func grid(width: CGFloat) -> some View {
        let first = min(208, max(126, width * 0.235))
        let available = (width - first - 3) / CGFloat(max(1, sections.count)) - 7
        let column = min(204, max(109, available.rounded(.down)))
        return HStack(alignment: .top, spacing: 10) {
            VStack(spacing: 7) {
                StudioCaption("Layers", colors).frame(maxWidth: .infinity, minHeight: 86, alignment: .bottomLeading)
                ForEach(layers, id: \.name) { layer in
                    layerName(layer, glyph: first > 167).frame(height: 44)
                }
            }.frame(width: first)
            ScrollViewReader { proxy in
                ScrollView(.horizontal) {
                    HStack(alignment: .top, spacing: 7) {
                        ForEach(0..<max(1, sections.count), id: \.self) { index in
                            VStack(spacing: 7) {
                                StudioPart(studio: studio, colors: colors, entry: entry, index: index, compact: true)
                                    .frame(height: 86)
                                ForEach(layers, id: \.name) { layer in
                                    gridCell(layer.name, in: index)
                                }
                            }.frame(width: column).id(index)
                        }
                    }.padding(.bottom, 5)
                }
                .onChange(of: studio.cue, initial: true) { proxy.scrollTo(studio.cue) }
                .onChange(of: width) { proxy.scrollTo(studio.cue) }
            }
        }
    }

    private func gridCell(_ name: String, in index: Int) -> some View {
        let id = Cell(row: entry.id, cue: index, layer: name)
        let value: MixValue = entry.song.usesSectionMix ? entry.song.level(name, in: index).map(MixValue.level) ?? .off : .unchanged
        let title = sections.indices.contains(index) ? sections[index].name : "Full song"
        return Button {
            studio.selectCue(index)
            editingCell = id
        } label: {
            MixCell(value: value, selected: studio.cue == index, colors: colors)
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("studio.cell.\(index).\(name)")
        .accessibilityLabel("\(title), \(name)").accessibilityValue(value.spoken)
        .help("\(title) · \(name) · \(value.spoken)")
        .popover(isPresented: Binding(get: { editingCell == id }, set: { if !$0 && editingCell == id { editingCell = nil } })) {
            VStack(alignment: .leading, spacing: 12) {
                Text(name).panelFont(.headline)
                Text(title).foregroundStyle(colors.secondaryText)
                if entry.song.usesSectionMix {
                    HStack { mute(name, in: index); fader(name, in: index) }
                } else {
                    enablePartLevels
                }
                Button("Edit sound…") { editingCell = nil; studio.inspect(name) }
                    .buttonStyle(MacButtonStyle(colors))
            }.padding(16).frame(width: 286).background(colors.sectionBackground).macAppearance(colors)
        }
    }

    private var navigation: some View {
        HStack(spacing: 8) {
            step(stage.previous, "Previous", symbol: "backward.end.fill")
            step(stage.next, "Next", symbol: "forward.end.fill")
            Menu {
                ForEach(stage.cues) { cue in
                    Button("\(cue.songIndex + 1)  \(cue.title) · \(cue.name)") { stage.select(cue) }
                }
            } label: { Label("Jump", systemImage: "arrow.turn.down.right") }
                .fixedSize().disabled(stage.cues.isEmpty).help("Jump to any part")
            Spacer(minLength: 0)
            StudioIcon("sidebar.right", studio.inspectorVisible ? "Close inspector" : "Show inspector", colors,
                       studio.inspectorVisible ? .selected : .plain) {
                if studio.inspectorVisible { studio.closeInspector() }
                else { studio.inspectorVisible = true }
            }.accessibilityIdentifier("studio.inspector")
            Button { stage.enter() } label: { Label("Stage", systemImage: "rectangle.expand.vertical") }
                .buttonStyle(MacButtonStyle(colors)).disabled(stage.chartProblem != nil)
                .accessibilityIdentifier("studio.stage")
        }.padding(.horizontal, 13).frame(height: 55).background(colors.sectionBackground)
    }

    private func step(_ destination: StudioScore.Cue?, _ label: String, symbol: String) -> some View {
        let name = destination.map { $0.id.row == entry.id ? $0.name : $0.title }
        return Button { if let destination { stage.select(destination) } } label: {
            HStack(spacing: 10) {
                Image(systemName: symbol).font(.caption)
                VStack(alignment: .leading, spacing: 1) {
                    Text(label).panelFont(.subheadline.bold())
                    Text(name ?? "—").font(.caption).foregroundStyle(colors.secondaryText)
                }.lineLimit(1)
                Spacer(minLength: 0)
            }.padding(.horizontal, 10)
                .frame(minWidth: 87, idealWidth: 159, maxWidth: 195, minHeight: 39)
                .background(colors.controlBackground, in: .rect(cornerRadius: ThemeStyle.radius(6)))
                .contentShape(Rectangle())
        }.buttonStyle(PadPressStyle()).disabled(destination == nil).opacity(destination == nil ? 0.5 : 1)
            .accessibilityIdentifier("studio." + label.lowercased())
            .help(name.map { label + " · " + $0 } ?? label)
    }

    @ViewBuilder private var reminders: some View {
        let notes = [entry.notes, entry.song.notes].compactMap { $0 }.filter { !$0.isEmpty }
        if !notes.isEmpty {
            DisclosureGroup(isExpanded: $revealNotes) {
                Text(notes.joined(separator: "\n\n")).lineSpacing(3).textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading).padding(.vertical, 6)
            } label: { Label("Rehearsal notes", systemImage: "note.text") }
            .foregroundStyle(colors.secondaryText)
        }
    }
}
