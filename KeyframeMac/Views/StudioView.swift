import SwiftUI
import KeyframeKit

private struct StudioFocus: FocusedValueKey { typealias Value = StudioWorkspace }
extension FocusedValues {
    var setlistStudio: StudioWorkspace? {
        get { self[StudioFocus.self] }
        set { self[StudioFocus.self] = newValue }
    }
}

struct StudioView: View {
    @Bindable var studio: StudioWorkspace
    @ObservedObject var theme: ThemeProvider = .shared
    @AppStorage(SetupLayout.preference) private var layout: SetupLayout = .board
    @Environment(\.scenePhase) private var phase
    private var colors: ThemeColors { theme.colors }

    var body: some View {
        ZStack {
            if studio.stage.presented {
                StageView(studio: studio, colors: colors)
            } else {
                editor
            }
        }
        .foregroundStyle(colors.primaryText)
        .background(colors.windowBackground)
        .macAppearance(colors)
        .focusedSceneValue(\.setlistStudio, studio)
        .sheet(item: $studio.sheet, onDismiss: { studio.sounds.stop() }) { item in
            sheet(item).macAppearance(colors)
        }
        .task {
            if studio.started { await studio.checkLibrary() } else { await studio.start() }
        }
        .onChange(of: phase) {
            if phase == .active && !studio.stage.presented { Task { await studio.checkLibrary() } }
        }
        .onDisappear { studio.sounds.stop(); studio.stage.close() }
    }

    private var editor: some View {
        VStack(spacing: 0) {
            bar
            Divider()
            if studio.libraryChanged {
                HStack(spacing: 12) {
                    Label("Another app updated this library.", systemImage: "folder.badge.gearshape")
                    Spacer()
                    if studio.dirty {
                        Button("New arrangement…") { studio.duplicate() }.buttonStyle(MacButtonStyle(colors))
                    }
                    Button("Reload library") {
                        if studio.canLeave("reload the library") { Task { await studio.reload() } }
                    }.buttonStyle(MacButtonStyle(colors, .primary))
                }.padding(.horizontal, 14).padding(.vertical, 8).background(colors.sectionBackground)
                Divider()
            }
            if let message = studio.problem ?? studio.sounds.message {
                HStack {
                    Label(message, systemImage: "exclamationmark.triangle").foregroundStyle(colors.error)
                    Spacer()
                    Button("Dismiss") { studio.problem = nil; studio.sounds.clearMessage() }
                        .buttonStyle(MacButtonStyle(colors, .plain))
                }.padding(.horizontal, 14).padding(.vertical, 6)
                Divider()
            }
            Group {
                if let draft = studio.draft {
                    GeometryReader { geo in
                        HStack(spacing: 0) {
                            if layout != .runSheet || studio.entry == nil {
                                StudioOrder(studio: studio, colors: colors, draft: draft)
                                    .frame(width: min(284, max(220, geo.size.width * 0.215)))
                                    .background(colors.sectionBackground)
                                Divider()
                            }
                            if let entry = studio.entry {
                                StudioSongView(studio: studio, colors: colors, entry: entry, layout: layout)
                                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                                if studio.inspectorVisible {
                                    Divider()
                                    StudioInspector(studio: studio, colors: colors)
                                        .frame(width: min(366, max(300, geo.size.width * 0.26)))
                                        .background(colors.sectionBackground)
                                }
                            } else {
                                emptySet.frame(maxWidth: .infinity, maxHeight: .infinity)
                            }
                        }
                    }
                } else if studio.busy {
                    ProgressView(studio.pending ?? "Opening…").frame(maxWidth: .infinity, maxHeight: .infinity)
                } else { welcome }
            }
            Divider()
            footer
        }
        .disabled(studio.busy)
        .onKeyPress(characters: CharacterSet(charactersIn: "zZ"), phases: .down) { key in
            guard studio.sheet == nil, !studio.busy, !(NSApp.keyWindow?.firstResponder is NSTextView) else { return .ignored }
            if key.modifiers == .command, studio.canUndo { studio.undo(); return .handled }
            if key.modifiers == [.command, .shift], studio.canRedo { studio.redo(); return .handled }
            return .ignored
        }
    }

    @ViewBuilder private func sheet(_ panel: StudioWorkspace.Sheet) -> some View {
        switch panel {
        case .delivery: StudioDelivery(studio: studio, colors: colors)
        case .library: StudioLibraryPicker(studio: studio, colors: colors)
        case .set, .newSet, .copySet: StudioSetDetails(studio: studio, colors: colors, mode: panel)
        case .song, .newSong:
            StudioSongDetails(studio: studio, colors: colors, entry: panel == .newSong ? nil : studio.entry)
        case .cue(let index):
            if let song = studio.entry?.song {
                StudioCueDetails(studio: studio, colors: colors, song: song, index: index)
            }
        case .sound(let plugin, let layer):
            StudioSoundSheet(studio: studio, colors: colors, pluginID: plugin, replacing: layer)
        case .macUnit(let plugin, let layer):
            StudioSoundSheet(studio: studio, colors: colors, pluginID: plugin, replacing: layer, local: true)
        case .macSound(let name):
            if let cue = studio.stage.current, let layer = cue.layers.first(where: { $0.id == name }) {
                StageMapping(studio: studio, colors: colors, cue: cue, layer: layer)
            }
        }
    }

    private var bar: some View {
        HStack(spacing: 10) {
            KeyframeMark(height: 18, colors: colors)
            Text("KEYFRAME").font(TEFonts.legend(17)).tracking(0.9).fixedSize()
            Divider().frame(height: 24).padding(.horizontal, 4)
            Menu {
                Button("New setlist…") { studio.create() }
                Button("Open library folder…") { studio.chooseFolder(cloud: false) }
                if !studio.library.setlists.isEmpty {
                    Divider()
                    ForEach(studio.library.setlists) { show in
                        Button {
                            studio.open(show.id)
                        } label: {
                            let name = [show.name, show.date].compactMap { $0 }.joined(separator: " · ")
                            if show.id == studio.draft?.id { Label(name, systemImage: "checkmark") }
                            else { Text(name) }
                        }
                    }
                }
            } label: {
                HStack(spacing: 7) {
                    if studio.dirty { Circle().fill(colors.accentInk).frame(width: 6, height: 6).accessibilityLabel("Unsaved") }
                    Text(studio.draft?.name ?? "Setlists").panelFont(.system(size: 14, weight: .semibold))
                        .lineLimit(1).truncationMode(.middle)
                }
            }
            .menuStyle(.borderlessButton).frame(minWidth: 110, maxWidth: 286)
            .help("Open a saved setlist").accessibilityLabel("Setlists").accessibilityIdentifier("studio.shows")
            if studio.draft != nil {
                StudioIcon("pencil", "Setlist details", colors) { studio.sheet = .set }
                StudioIcon("doc.on.doc", "New arrangement from this setlist", colors) { studio.duplicate() }
            }
            Spacer(minLength: 0)
            if studio.draft != nil {
                SetupLayoutPicker(selection: $layout, colors: colors).fixedSize()
                Spacer(minLength: 0)
            }
            Button { studio.create() } label: {
                if studio.draft == nil { Label("New setlist", systemImage: "plus") }
                else { Image(systemName: "plus") }
            }
                .accessibilityLabel("New setlist").help("New setlist")
                .buttonStyle(MacButtonStyle(colors)).accessibilityIdentifier("studio.new")
            Divider().frame(height: 24)
            StudioIcon("arrow.uturn.backward", "Undo last Studio edit", colors) { studio.undo() }
                .disabled(!studio.canUndo)
            StudioIcon("arrow.uturn.forward", "Redo Studio edit", colors) { studio.redo() }
                .disabled(!studio.canRedo)
            Button("Save") { Task { await studio.save() } }
                .buttonStyle(MacButtonStyle(colors, .primary))
                .disabled(!studio.dirty)
                .help("Save to the Mac library (⌘S)").accessibilityIdentifier("studio.save")
            Button { studio.sheet = .delivery } label: {
                if studio.draft?.entries.isEmpty == false {
                    Label("Send to iPad", systemImage: "ipad.and.arrow.forward")
                } else {
                    Label("iPad setup", systemImage: "ipad")
                }
            }
                .buttonStyle(MacButtonStyle(colors, .selected))
                .accessibilityIdentifier("studio.delivery")
        }
        .padding(.horizontal, 15).frame(height: 56).background(colors.sectionBackground)
    }

    private var footer: some View {
        // Use the existing status line for playback. Inserting a new row
        // above the mix would move the solo controls under the pointer.
        let stage = studio.stage
        let transport = stage.listening || stage.message != nil || stage.chartProblem != nil
        return HStack(spacing: 12) {
            Menu {
                Button("Choose library folder…") { studio.chooseFolder(cloud: false) }
                if studio.storage.root != nil {
                    Button("Use the app’s local library") {
                        if studio.canLeave("change libraries") { Task { await studio.connect(nil, cloud: false) } }
                    }
                }
                Button("Reload library") {
                    if studio.canLeave("reload the library") { Task { await studio.reload() } }
                }
            } label: {
                Label(studio.libraryTitle, systemImage: "folder")
                    .lineLimit(1).truncationMode(.middle)
            }
            .menuStyle(.borderlessButton).frame(width: 210, alignment: .leading)
            .help(studio.storage.root?.path ?? "Choose a library to work with your CLI and MCP songs.")
            Divider().frame(height: 16)
            RehearsalOutputButton(stage: stage, colors: colors)
            if let pending = studio.pending {
                ProgressView().controlSize(.small)
                Text(pending)
            } else if transport {
                StageStatus(studio: studio, colors: colors)
                    .foregroundStyle(colors.primaryText).layoutPriority(1)
            } else if let draft = studio.draft {
                Text("\(draft.entries.count) songs · \(draft.cueCount) parts").monospacedDigit()
                Text(studio.dirty ? "Unsaved changes" : studio.notice ?? draft.date ?? "")
                    .foregroundStyle(studio.dirty ? colors.accentInk : colors.secondaryText).lineLimit(1)
            }
            Spacer(minLength: 0)
            Button { studio.sheet = .delivery } label: {
                if let device = studio.device {
                    HStack(spacing: 6) {
                        Image(systemName: "ipad")
                        Text(device.name).lineLimit(1).frame(maxWidth: transport ? 102 : nil, alignment: .leading)
                        if !transport {
                            Text("· \(device.plugins.count) plug-ins · \(device.publishedAt.formatted(date: .abbreviated, time: .shortened))")
                                .lineLimit(1).monospacedDigit()
                        }
                    }
                } else { Label("Connect an iPad", systemImage: "ipad") }
            }
            .buttonStyle(.plain).help("Review iPad reports, sounds and delivery")
            .layoutPriority(transport ? 2 : 0)
            StudioIcon("arrow.clockwise", "Refresh iPad reports and check for library changes", colors) {
                Task { await studio.refresh(); await studio.checkLibrary() }
            }
                .disabled(studio.refreshing)
        }
        .panelFont(.callout.weight(.medium)).foregroundStyle(colors.secondaryText)
        .padding(.horizontal, 14).frame(height: 38)
        .background(colors.sectionBackground)
    }

    private var welcome: some View {
        VStack(spacing: 16) {
            KeyframeMark(height: 39, colors: colors)
            Text("Build your live set").panelFont(.system(size: 25, weight: .bold))
            Text("Hear each part as you arrange it. Play live on this Mac or send the set to your iPad.")
                .foregroundStyle(colors.secondaryText)
            HStack(spacing: 10) {
                Button("New setlist…") { studio.create() }.buttonStyle(MacButtonStyle(colors, .primary))
                Button { studio.chooseFolder(cloud: false) } label: { Label("Open library…", systemImage: "folder") }
                    .buttonStyle(MacButtonStyle(colors))
            }
            Button { studio.tryAcousticSet() } label: {
                Label("Try an acoustic set", systemImage: "guitars")
            }
                .buttonStyle(MacButtonStyle(colors, .plain))
                .help("Open an unsaved example with four Bloom parts. Nothing goes to your iPad until you send.")
                .accessibilityIdentifier("studio.example")
            Divider().frame(width: 360).padding(.vertical, 4)
            Text("For sets made with the CLI or MCP, open this library.")
                .foregroundStyle(colors.secondaryText)
            Text("~/Library/Application Support/Keyframe").font(TEFonts.mono(12)).textSelection(.enabled)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var emptySet: some View {
        VStack(spacing: 15) {
            Image(systemName: "music.note.list").panelFont(.system(size: 32)).foregroundStyle(colors.accentInk)
            Text("Add your first song").panelFont(.title2.bold())
            Button("New song…") { studio.sheet = .newSong }.buttonStyle(MacButtonStyle(colors, .primary))
            if !studio.library.songs.isEmpty {
                Button("Choose from library…") { studio.sheet = .library }.buttonStyle(MacButtonStyle(colors))
            }
        }
    }
}

struct StudioIcon: View {
    let symbol: String
    let title: String
    let colors: ThemeColors
    var kind: MacButtonStyle.Kind
    let action: () -> Void

    init(_ symbol: String, _ title: String, _ colors: ThemeColors, _ kind: MacButtonStyle.Kind = .plain,
         action: @escaping () -> Void) {
        self.symbol = symbol
        self.title = title
        self.colors = colors
        self.kind = kind
        self.action = action
    }
    var body: some View {
        Button(action: action) { Image(systemName: symbol) }
            .buttonStyle(MacButtonStyle(colors, kind))
            .help(title).accessibilityLabel(title)
    }
}

struct StudioCaption: View {
    let title: String
    let colors: ThemeColors
    init(_ title: String, _ colors: ThemeColors) { self.title = title; self.colors = colors }
    var body: some View {
        Text(title.uppercased()).font(TEFonts.mono(11, weight: .semibold)).tracking(0.85)
            .foregroundStyle(colors.secondaryText).accessibilityAddTraits(.isHeader)
    }
}

private struct StudioOrder: View {
    let studio: StudioWorkspace
    let colors: ThemeColors
    let draft: StudioDraft

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                StudioCaption("Set order", colors)
                Spacer(minLength: 0)
                Button { studio.sheet = .newSong } label: { Label("Song", systemImage: "plus") }
                    .buttonStyle(MacButtonStyle(colors))
                    .accessibilityLabel("Add song").accessibilityIdentifier("studio.addSong")
            }.padding(.horizontal, 12).frame(height: 54)
            Divider()
            let selection = Binding<UUID?>(get: { studio.row }, set: { if let id = $0 { studio.select(id) } })
            List(selection: selection) {
                ForEach(Array(draft.entries.enumerated()), id: \.element.id) { index, entry in
                    let count = max(entry.song.sections?.count ?? 0, 1)
                    let active = studio.row == entry.id
                    let prompts = entry.tempo == nil || entry.soundingKey == nil
                    HStack(alignment: .top, spacing: 9) {
                        Text(String(format: "%02d", index + 1)).font(TEFonts.mono(12, weight: .semibold))
                            .padding(.top, 1).foregroundStyle(active ? colors.accentInk : colors.secondaryText)
                        VStack(alignment: .leading, spacing: 5) {
                            Text(entry.title).panelFont(.system(size: 15, weight: .semibold)).lineLimit(2)
                                .fixedSize(horizontal: false, vertical: true)
                            HStack(spacing: 7) {
                                Text(entry.soundingKey?.name ?? "Key?")
                                Text(entry.tempo.map { "\($0.formatted()) BPM" } ?? "BPM?")
                                Text("\(count) \(count == 1 ? "part" : "parts")")
                            }.font(TEFonts.mono(11)).lineLimit(1)
                                .foregroundStyle(prompts ? colors.warning : colors.secondaryText)
                        }
                        Spacer(minLength: 0)
                    }
                    .padding(.horizontal, 9).padding(.vertical, 10)
                    .frame(maxWidth: .infinity, minHeight: 62, alignment: .leading)
                    .foregroundStyle(colors.primaryText)
                    .background(active ? colors.controlBackground : colors.sectionBackground,
                                in: .rect(cornerRadius: ThemeStyle.radius(7)))
                    .overlay(alignment: .leading) {
                        if active { Capsule().fill(colors.accentInk).frame(width: 3, height: 32) }
                    }
                    .contentShape(Rectangle())
                    .help(entry.title)
                    .accessibilityIdentifier("studio.row.\(index)")
                    .listRowInsets(.init(top: 2, leading: 6, bottom: 2, trailing: 6))
                    .listRowBackground(colors.sectionBackground)
                    .listRowSeparator(.hidden)
                    .tag(entry.id)
                }.onMove { from, to in studio.move(from, to: to) }
            }
            .listStyle(.plain)
            .scrollContentBackground(.hidden)
            .overlay {
                if draft.entries.isEmpty { Text("No songs yet").foregroundStyle(colors.secondaryText) }
            }
            if studio.entry != nil {
                Divider()
                StudioUpNext(studio: studio, colors: colors)
                Divider()
                Button { studio.inspectGuitar() } label: {
                    HStack(spacing: 10) {
                        Image(systemName: "guitars").font(.title3)
                        Text(studio.isGuitar ? "Guitar + Bloom" : "Guitar setup").panelFont(.headline)
                        Spacer()
                        Image(systemName: "chevron.right").foregroundStyle(colors.secondaryText)
                    }.padding(.horizontal, 16).frame(height: 44).contentShape(Rectangle())
                }
                .buttonStyle(.plain).accessibilityIdentifier("studio.guitar")
            }
            Divider()
            HStack(spacing: 2) {
                let index = studio.selectedIndex ?? -1
                Button { studio.sheet = .library } label: { Label("Library", systemImage: "books.vertical") }
                    .buttonStyle(MacButtonStyle(colors))
                    .disabled(studio.library.songs.isEmpty).help("Add a song from this library")
                Spacer(minLength: 1)
                StudioIcon("arrow.up", "Move song up", colors) { studio.move(IndexSet(integer: index), to: index - 1) }
                    .disabled(index <= 0)
                StudioIcon("arrow.down", "Move song down", colors) { studio.move(IndexSet(integer: index), to: index + 2) }
                    .disabled(index < 0 || index + 1 >= draft.entries.count)
                StudioIcon("minus.circle", "Remove from this setlist", colors) { studio.removeSong() }
                    .disabled(index < 0)
            }.padding(9)
        }
    }
}
