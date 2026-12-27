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
    @State private var dropping = false
    @State private var revealNotes = false
    @State private var levels: [Int: [String: Double]] = [:]

    private var sections: [KeyframeKit.SongSection] { entry.song.sections ?? [] }
    private var layers: [KeyframeKit.Element] { entry.song.elements ?? [] }
    private var current: KeyframeKit.SongSection? { sections.indices.contains(studio.cue) ? sections[studio.cue] : nil }
    private var stage: StudioStage { studio.stage }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            header
            Divider()
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    cueStrip
                    mix
                    reminders
                }.padding(17)
            }
        }
        .onChange(of: sections.map(\.name)) { levels = [:] }
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                StudioCaption("Song " + String(format: "%02d", (studio.selectedIndex ?? 0) + 1), colors)
                Spacer()
                Button { stage.togglePlayback() } label: {
                    ZStack {
                        Label("Listen", systemImage: "play.fill").hidden().accessibilityHidden(true)
                        Label(stage.listening ? "Stop" : "Listen", systemImage: stage.listening ? "stop.fill" : "play.fill")
                    }
                }
                .buttonStyle(MacButtonStyle(colors, stage.listening ? .selected : .primary))
                .disabled(!stage.listening && (layers.isEmpty || stage.chartProblem != nil))
                .accessibilityIdentifier("studio.listen")
                .help("Loop this cue using its key, chord chart and mix")
                Button { stage.enter() } label: { Label("Stage", systemImage: "rectangle.expand.vertical") }
                    .buttonStyle(MacButtonStyle(colors)).disabled(stage.chartProblem != nil)
                    .accessibilityIdentifier("studio.stage")
                Button("Song details…") { studio.sheet = .song }
                    .buttonStyle(MacButtonStyle(colors, .plain)).accessibilityIdentifier("studio.editSong")
            }
            Text(entry.title).panelFont(.system(size: 23, weight: .bold)).lineLimit(2)
                .fixedSize(horizontal: false, vertical: true).help(entry.title)
            HStack(spacing: 14) {
                metric("Key", entry.soundingKey?.name)
                Divider().frame(height: 18)
                metric("BPM", entry.tempo?.formatted())
                Divider().frame(height: 18)
                metric("Meter", entry.song.timeSignature)
                if let played = entry.song.playedKey?.name {
                    Divider().frame(height: 18)
                    metric("Play", played)
                }
                Spacer(minLength: 0)
            }
        }
        .padding(.horizontal, 19).padding(.top, 8).padding(.bottom, 16)
        .background(colors.sectionBackground)
    }

    private func metric(_ title: String, _ value: String?) -> some View {
        Button { studio.sheet = .song } label: {
            HStack(spacing: 6) {
                StudioCaption(title, colors)
                Text(value ?? "—").font(TEFonts.mono(16, weight: .semibold)).lineLimit(1)
                    .foregroundStyle(value == nil ? colors.warning : colors.primaryText)
            }.frame(minHeight: 26).contentShape(Rectangle())
        }.buttonStyle(.plain)
            .accessibilityLabel("Edit \(title), \(value ?? "unset")")
            .help("Edit \(title.lowercased()) and song details")
    }

    private var cueStrip: some View {
        VStack(alignment: .leading, spacing: 7) {
            HStack {
                StudioCaption(sections.isEmpty ? "Cues" : "CUE \(studio.cue + 1) / \(sections.count)", colors)
                Spacer()
                if !sections.isEmpty {
                    StudioIcon("chevron.left", "Previous cue", colors) { studio.selectCue(studio.cue - 1) }
                        .disabled(studio.cue == 0)
                    StudioIcon("chevron.right", "Next cue", colors) { studio.selectCue(studio.cue + 1) }
                        .disabled(studio.cue + 1 >= sections.count)
                    Menu {
                        Button("Edit cue…") { studio.sheet = .cue(studio.cue) }
                        Button("Duplicate cue") { studio.duplicateCue() }
                        Divider()
                        Button("Move earlier") { studio.moveCue(-1) }.disabled(studio.cue == 0)
                        Button("Move later") { studio.moveCue(1) }.disabled(studio.cue + 1 >= sections.count)
                        Divider()
                        Button("Remove cue", role: .destructive) { studio.removeCue() }.disabled(sections.count <= 1)
                    } label: {
                        Image(systemName: "ellipsis.circle").frame(width: 24, height: 26)
                    }.menuStyle(.borderlessButton).fixedSize().accessibilityLabel("Cue actions")
                        .help("Edit, duplicate, move or remove this cue")
                }
                Button { studio.sheet = .cue(sections.count) } label: { Label("Cue", systemImage: "plus") }
                    .buttonStyle(MacButtonStyle(colors)).accessibilityLabel("Add cue").accessibilityIdentifier("studio.addCue")
            }
            if !sections.isEmpty {
                GeometryReader { box in
                    let available = (box.size.width + 6) / CGFloat(max(1, sections.count)) - 6
                    let width = max(116, min(148, available.rounded(.down)))
                    ScrollViewReader { scroll in
                        ScrollView(.horizontal) {
                            LazyHStack(spacing: 6) {
                                ForEach(sections.indices, id: \.self) { index in
                                    StudioCueButton(studio: studio, colors: colors, section: sections[index], index: index,
                                                    layers: layers.count, explicit: entry.song.usesSectionMix, width: width)
                                        .id(index)
                                }
                            }
                        }
                        .onChange(of: studio.cue) { scroll.scrollTo(studio.cue) }
                        .onChange(of: width) { scroll.scrollTo(studio.cue) }
                        .onAppear { scroll.scrollTo(studio.cue) }
                    }
                }.frame(height: 74)
            } else {
                Text("This song plays as one cue. Add cues for different mixes.")
                    .foregroundStyle(colors.secondaryText)
            }
        }
    }

    private var mix: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 10) {
                Text(current?.name ?? "Full song").panelFont(.system(size: 15, weight: .semibold)).lineLimit(1)
                if let fade = current?.fadeSeconds, fade > 0 {
                    Label("\(fade.formatted()) s", systemImage: "chart.line.uptrend.xyaxis")
                        .monospacedDigit().foregroundStyle(colors.secondaryText)
                }
                Spacer(minLength: 0)
                if current != nil {
                    StudioIcon("pencil", "Edit cue and transition", colors) { studio.sheet = .cue(studio.cue) }
                }
                Button { studio.browse() } label: { Label("Layer", systemImage: "plus") }
                    .buttonStyle(MacButtonStyle(colors)).accessibilityLabel("Browse layers")
            }.padding(.horizontal, 13).frame(height: 49)
            Divider()
            if let notes = current?.notes, !notes.isEmpty {
                Text(notes).panelFont(.callout).foregroundStyle(colors.secondaryText).lineLimit(3)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 14).padding(.vertical, 9).help(notes)
                Divider()
            }
            if layers.isEmpty {
                VStack(spacing: 10) {
                    Image(systemName: "square.stack.3d.up").font(.system(size: 23)).foregroundStyle(colors.accentInk)
                    Text("Drop a sound here").panelFont(.headline)
                    Text("Or choose + beside a sound to add your first layer.").foregroundStyle(colors.secondaryText)
                }.frame(maxWidth: .infinity, minHeight: 142)
            } else if !entry.song.usesSectionMix {
                VStack(alignment: .leading, spacing: 9) {
                    Text("This song uses the iPad’s current faders. Switching to cue levels starts each layer at 70%.")
                        .foregroundStyle(colors.secondaryText).fixedSize(horizontal: false, vertical: true)
                    Button("Use cue levels") {
                        studio.update {
                            if $0.song.sections?.isEmpty != false { $0.song.addSection("Full song") }
                            $0.song.startSectionMix()
                        }
                    }.buttonStyle(MacButtonStyle(colors))
                }.padding(14)
            }
            LazyVStack(spacing: 0) {
                ForEach(layers, id: \.name) { layer in
                    layerRow(layer)
                    Divider()
                }
            }
        }
        .background(colors.sectionBackground)
        .clipShape(.rect(cornerRadius: ThemeStyle.radius(10)))
        .overlay {
            RoundedRectangle(cornerRadius: ThemeStyle.radius(10))
                .strokeBorder(dropping ? colors.accentInk : colors.border, lineWidth: dropping ? 2 : colors.borderWidth)
        }
        .dropDestination(for: StudioSound.self, action: { items, _ in studio.drop(items, at: studio.cue) },
                         isTargeted: { dropping = $0 })
    }

    private func layerRow(_ layer: KeyframeKit.Element) -> some View {
        let name = layer.name, index = studio.cue
        let explicit = entry.song.usesSectionMix
        let amount = entry.song.level(name, in: index)
        let active = !explicit || amount != nil
        let selected = studio.layer == name && studio.pane == .layer
        let last = levels[index]?[name] ?? 0.7
        let binding = Binding<Double>(get: { amount ?? last }, set: { level in
            studio.update("gain-\(index)-\(name)") { $0.song.setLevel(level, for: name, in: index) }
        })
        let auditioning = stage.listening && stage.solo == name
        return HStack(spacing: 7) {
            StudioIcon(active ? "speaker.wave.2.fill" : "speaker.slash", (active ? "Mute " : "Enable ") + name, colors,
                       active ? .standard : .plain) {
                if let amount { levels[index, default: [:]][name] = amount }
                studio.update { $0.song.setLevel(active ? nil : last, for: name, in: index) }
            }.disabled(!explicit)
            StudioIcon("headphones", auditioning ? "Return to cue mix" : "Listen to \(name) alone",
                       colors, auditioning ? .selected : .plain) { stage.toggleSolo(name) }
                .frame(width: 38, height: 30)
                .accessibilityIdentifier("studio.solo." + name)
                .disabled(stage.chartProblem != nil)
            Button { studio.inspect(name) } label: {
                VStack(alignment: .leading, spacing: 3) {
                    Text(name).panelFont(.headline).lineLimit(1)
                    Text(layer.bloomPart?.rawValue.capitalized ?? (layer.channel != nil ? "iPad channel" : "Keyboard"))
                        .panelFont(.caption).foregroundStyle(colors.secondaryText)
                }.frame(minWidth: 80, idealWidth: 128, maxWidth: 162, alignment: .leading).contentShape(Rectangle())
            }
            .buttonStyle(.plain).help("Edit \(name)").accessibilityLabel("Edit layer \(name)")
            if explicit {
                Slider(value: binding, in: 0...1).disabled(!active).opacity(active ? 1 : 0.34)
                    .accessibilityLabel("\(name) level").accessibilityValue(amount.map { $0.formatted(.percent) } ?? "Muted")
                    .frame(minWidth: 75)
                Text(amount.map { $0.formatted(.percent.precision(.fractionLength(0))) } ?? "Off")
                    .font(TEFonts.mono(12, weight: .medium)).frame(width: 46, alignment: .trailing)
            } else {
                Spacer()
                Text("iPad level").foregroundStyle(colors.secondaryText)
            }
            StudioIcon(stage.problems[name] == nil ? "desktopcomputer" : "exclamationmark.triangle",
                       "Choose a Mac sound for \(name)", colors, stage.problems[name] == nil ? .plain : .danger) {
                studio.sheet = .macSound(name)
            }.accessibilityIdentifier("studio.mapping." + name)
            StudioIcon("slider.horizontal.3", "Edit \(name) patch and routing", colors, selected ? .selected : .plain) { studio.inspect(name) }
        }
        .foregroundStyle(active ? colors.primaryText : colors.secondaryText)
        .padding(.horizontal, 12).frame(height: 55)
        .background(selected ? colors.rowHighlight : colors.sectionBackground)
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

private struct StudioCueButton: View {
    let studio: StudioWorkspace
    let colors: ThemeColors
    let section: KeyframeKit.SongSection
    let index: Int
    let layers: Int
    let explicit: Bool
    let width: CGFloat
    @State private var targeted = false

    var body: some View {
        let active = studio.cue == index
        let count = explicit ? section.elements?.filter { $0.level > 0 }.count ?? 0 : layers
        return Button { studio.selectCue(index) } label: {
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Text(String(format: "%02d", index + 1))
                    Spacer()
                    Text("\(count) \(count == 1 ? "layer" : "layers")")
                }.font(TEFonts.mono(11, weight: .medium))
                Text(section.name).panelFont(.headline).lineLimit(1)
            }
            .padding(.horizontal, 10).frame(width: width, height: 61)
            .foregroundStyle(active ? colors.accentText : colors.primaryText)
            .background(active ? colors.accent : colors.sectionBackground, in: .rect(cornerRadius: ThemeStyle.radius(8)))
            .overlay { RoundedRectangle(cornerRadius: ThemeStyle.radius(8)).strokeBorder(targeted ? colors.primaryText : colors.border, lineWidth: targeted ? 2 : colors.borderWidth) }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain).accessibilityAddTraits(active ? .isSelected : [])
        .help("\(section.name) · Drop a sound here to add it to this cue")
        .accessibilityIdentifier("studio.cue.\(index)")
        .dropDestination(for: StudioSound.self, action: { items, _ in studio.drop(items, at: index) },
                         isTargeted: { targeted = $0 })
    }
}
