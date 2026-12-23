import SwiftUI

/// The document stores MIDI targets as indices. Edit a whole song as a value
/// so that cancelling either sheet also cancels its pending assignments.
struct SongDraft: Identifiable {
    var song: MacSong
    private(set) var triggers: [SongTriggerMapping]
    private let originalTriggerIDs: Set<UUID>
    let isNew: Bool
    var id: UUID { song.id }

    init(song: MacSong, mappings: [SongTriggerMapping], isNew: Bool = false) {
        self.song = song
        self.isNew = isNew
        triggers = mappings.filter { $0.targetSongId == song.id }
        originalTriggerIDs = Set(triggers.map(\.id))
    }

    func assignments(at index: Int) -> [SongTriggerMapping] {
        triggers.filter { $0.targetSectionIndex == index }
    }

    mutating func learn(_ mapping: SongTriggerMapping) {
        triggers.removeAll { $0.hasSameInput(as: mapping) }
        triggers.append(mapping)
    }

    mutating func clear(_ mapping: SongTriggerMapping) {
        triggers.removeAll { $0.id == mapping.id }
    }

    mutating func removeSection(at index: Int) {
        guard song.sections.indices.contains(index) else { return }
        song.sections.remove(at: index)
        for i in song.sections.indices { song.sections[i].order = i }
        triggers.removeAll { $0.targetSectionIndex == index }
        for i in triggers.indices {
            if let target = triggers[i].targetSectionIndex, target > index {
                triggers[i].targetSectionIndex = target - 1
            }
        }
    }

    /// Keep unaffected triggers in their original order. Only an explicitly
    /// learned input can displace an assignment from another song.
    func merged(with current: [SongTriggerMapping]) -> [SongTriggerMapping] {
        let new = triggers.filter { !originalTriggerIDs.contains($0.id) }
        let kept = current.compactMap { item -> SongTriggerMapping? in
            if originalTriggerIDs.contains(item.id) { return triggers.first { $0.id == item.id } }
            return new.contains { $0.hasSameInput(as: item) } ? nil : item
        }
        return (kept + new).map { item in
            guard item.targetSongId == id, let index = item.targetSectionIndex,
                  song.sections.indices.contains(index) else { return item }
            var updated = item
            updated.displayName = "\(song.name) / \(song.sections[index].name)"
            return updated
        }
    }

    func save(to store: MacSessionStore, midi: MacMIDIEngine) {
        var session = store.currentSession
        var selection = store.currentSectionIndex
        if let index = session.songs.firstIndex(where: { $0.id == id }) {
            let old = session.songs[index].sections
            if store.currentSongId == id, let active = selection, old.indices.contains(active) {
                selection = song.sections.firstIndex { $0.id == old[active].id }
                    ?? (song.sections.isEmpty ? nil : min(max(0, active - 1), song.sections.count - 1))
            }
            session.songs[index] = song
        } else if isNew {
            session.songs.append(song)
        } else { return }
        session.songTriggerMappings = merged(with: session.songTriggerMappings)
        store.currentSession = session
        if midi.songTriggerMappings != session.songTriggerMappings {
            midi.songTriggerMappings = session.songTriggerMappings
        }
        // A reorder can change every global index after the edited song.
        // Publish the new bank and its selection together.
        let suppressed = store.suppressBroadcast
        store.suppressBroadcast = true
        if selection != store.currentSectionIndex { store.currentSectionIndex = selection }
        store.suppressBroadcast = suppressed
        store.saveCurrentSession()
        if !suppressed { store.onSectionListChanged?() }
    }
}

private extension SongTriggerMapping {
    func hasSameInput(as other: Self) -> Bool {
        triggerType == other.triggerType && data1 == other.data1 &&
        channel == other.channel && sourceName == other.sourceName
    }
}

private struct SectionEdit: Identifiable {
    let draft: SongDraft
    let section: SongSection
    var id: UUID { section.id }
}

struct PresetGridView: View {
    @EnvironmentObject var sessionStore: MacSessionStore
    @EnvironmentObject var audioEngine: MacAudioEngine
    @EnvironmentObject var midiEngine: MacMIDIEngine
    @ObservedObject var themeProvider: ThemeProvider = .shared
    @State private var editingSong: SongDraft?
    @State private var editingSection: SectionEdit?
    @State private var songToDelete: MacSong?
    @State private var expandedSongIds: Set<UUID> = []
    private var colors: ThemeColors { themeProvider.colors }
    private var songs: [MacSong] { sessionStore.currentSession.songs }

    var body: some View {
        VStack(spacing: 0) {
            header
            if songs.isEmpty {
                ContentUnavailableView {
                    Label("No songs yet", systemImage: "music.note.list")
                } description: {
                    Text("Create a song to save a mix for each section.")
                } actions: {
                    Button("New song", action: newSong).buttonStyle(MacButtonStyle(colors, .primary))
                }
            } else {
                ScrollView {
                    LazyVStack(spacing: 8) {
                        ForEach(songs) { song in songRow(song) }
                    }.padding(12)
                }
            }
        }
        .foregroundStyle(colors.primaryText)
        .background(colors.windowBackground)
        .macAppearance(colors)
        .sheet(item: $editingSong) { draft in
            SongEditorSheet(draft: draft, colors: colors, onSave: saveSong)
        }
        .sheet(item: $editingSection) { edit in
            SectionEditorSheet(draft: edit.draft, section: edit.section, colors: colors, onSave: saveSong)
        }
        .alert("Delete song?", isPresented: Binding(
            get: { songToDelete != nil }, set: { if !$0 { songToDelete = nil } }
        ), presenting: songToDelete) { song in
            Button("Cancel", role: .cancel) {}
            Button("Delete", role: .destructive) { deleteSong(song) }
        } message: { song in
            Text("“\(song.name)” and all its sections and MIDI triggers will be removed.")
        }
        .onAppear {
            if let id = sessionStore.currentSongId { expandedSongIds.insert(id) }
        }
        .onDisappear { midiEngine.cancelSongTriggerLearn() }
    }

    private var header: some View {
        HStack(spacing: 10) {
            if let song = songs.first(where: { $0.id == sessionStore.currentSongId }) {
                Image(systemName: "music.note").foregroundStyle(colors.accentInk)
                Text(song.name).panelFont(.headline)
                if let index = sessionStore.currentSectionIndex, song.sections.indices.contains(index) {
                    Image(systemName: "chevron.right").panelFont(.caption).foregroundStyle(colors.secondaryText)
                    Text(song.sections[index].name).panelFont(.headline).foregroundStyle(colors.accentInk)
                }
            } else {
                Text("Songs").panelFont(.headline)
                Text("\(songs.count)").monospacedDigit().foregroundStyle(colors.secondaryText)
            }
            Spacer(minLength: 0)
            Button("New song", systemImage: "plus", action: newSong)
                .buttonStyle(MacButtonStyle(colors, .primary))
                .fixedSize()
        }
        .lineLimit(1)
        .padding(.horizontal, 14).padding(.vertical, 10)
        .background(colors.sectionBackground)
        .overlay(alignment: .bottom) { Divider() }
    }

    private func songRow(_ song: MacSong) -> some View {
        let expanded = expandedSongIds.contains(song.id)
        let active = sessionStore.currentSongId == song.id
        return VStack(spacing: 0) {
            HStack(spacing: 4) {
                Button { toggleExpand(song) } label: {
                    Image(systemName: expanded ? "chevron.down" : "chevron.right")
                }
                .buttonStyle(MacButtonStyle(colors, .plain))
                .accessibilityLabel("\(expanded ? "Collapse" : "Expand") \(song.name)")
                Button { selectSong(song) } label: {
                    HStack(spacing: 8) {
                        VStack(alignment: .leading, spacing: 3) {
                            Text(song.name)
                                .panelFont(.system(size: 16, weight: .semibold))
                                .foregroundStyle(active ? colors.accentInk : colors.primaryText)
                            Text(song.summary)
                                .monospacedDigit().foregroundStyle(colors.secondaryText)
                        }
                        Spacer(minLength: 0)
                    }
                    .lineLimit(1).contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help("Start \(song.name) from the first section")
                .accessibilityAddTraits(active ? .isSelected : [])
                Button { editSong(song) } label: { Image(systemName: "pencil") }
                    .buttonStyle(MacButtonStyle(colors, .plain))
                    .accessibilityLabel("Edit \(song.name)").help("Edit song")
                Menu { songActions(song) } label: { Image(systemName: "ellipsis.circle") }
                    .menuStyle(.borderlessButton).menuIndicator(.hidden)
                    .frame(width: 30, height: 30).accessibilityLabel("Actions for \(song.name)")
            }
            .padding(.vertical, 5)
            .contextMenu { songActions(song) }
            if expanded {
                Divider().padding(.vertical, 5)
                ForEach(Array(song.sections.enumerated()), id: \.element.id) { index, section in
                    SongSectionRow(section: section, index: index, songID: song.id, colors: colors,
                        active: active && sessionStore.currentSectionIndex == index,
                        mappings: midiEngine.songTriggerMappings.filter {
                            $0.targetSongId == song.id && $0.targetSectionIndex == index
                        },
                        select: { selectSection(song: song, sectionIndex: index) },
                        edit: {
                            midiEngine.cancelSongTriggerLearn()
                            editingSection = SectionEdit(draft: draft(for: song), section: section)
                        },
                        learn: {
                            midiEngine.startSongTriggerLearn(songId: song.id, songName: song.name,
                                sectionIndex: index, sectionName: section.name)
                        },
                        clear: { midiEngine.removeSongTriggerMapping($0) })
                }
                HStack {
                    Button("Add section", systemImage: "plus") { addSection(to: song) }
                        .buttonStyle(MacButtonStyle(colors, .plain)).help("Capture the current mix in a new section")
                    Spacer()
                }.padding(.top, 4)
            }
        }
        .macPanel(colors, inset: 9)
        .overlay { if active { RoundedRectangle(cornerRadius: ThemeStyle.radius(11)).strokeBorder(colors.accentInk, lineWidth: 1.5) } }
    }

    @ViewBuilder private func songActions(_ song: MacSong) -> some View {
        Button("Select song") { selectSong(song) }
        Button("Add section") { addSection(to: song) }
        Button("Edit song") { editSong(song) }
        Divider()
        Button("Delete song", role: .destructive) { songToDelete = song }
    }

    private func newSong() {
        midiEngine.cancelSongTriggerLearn()
        let intro = SongSection(name: "Intro", channelStates: audioEngine.captureChannelStates())
        let song = MacSong(name: "", bpm: 120, sections: [intro], order: songs.count)
        editingSong = SongDraft(song: song, mappings: [], isNew: true)
    }

    private func draft(for song: MacSong) -> SongDraft {
        SongDraft(song: song, mappings: sessionStore.currentSession.songTriggerMappings)
    }

    private func editSong(_ song: MacSong) {
        midiEngine.cancelSongTriggerLearn()
        editingSong = draft(for: song)
    }

    private func saveSong(_ draft: SongDraft) {
        draft.save(to: sessionStore, midi: midiEngine)
        if draft.isNew { expandedSongIds.insert(draft.id) }
    }

    private func addSection(to song: MacSong) {
        var updated = draft(for: song)
        updated.song.addSection(mix: audioEngine.captureChannelStates())
        saveSong(updated)
        expandedSongIds.insert(song.id)
    }

    private func deleteSong(_ song: MacSong) {
        if midiEngine.songTriggerLearnTarget?.songId == song.id { midiEngine.cancelSongTriggerLearn() }
        sessionStore.currentSession.songs.removeAll { $0.id == song.id }
        sessionStore.currentSession.songTriggerMappings.removeAll { $0.targetSongId == song.id }
        midiEngine.songTriggerMappings.removeAll { $0.targetSongId == song.id }
        expandedSongIds.remove(song.id)
        if sessionStore.currentSongId == song.id {
            sessionStore.currentSongId = nil
            sessionStore.currentSectionIndex = nil
        }
        sessionStore.saveCurrentSession()
        if !sessionStore.suppressBroadcast { sessionStore.onSectionListChanged?() }
    }

    private func toggleExpand(_ song: MacSong) {
        if expandedSongIds.contains(song.id) {
            if midiEngine.songTriggerLearnTarget?.songId == song.id { midiEngine.cancelSongTriggerLearn() }
            expandedSongIds.remove(song.id)
        } else {
            expandedSongIds.insert(song.id)
        }
    }

    private func selectSong(_ song: MacSong) {
        let previousSongId = sessionStore.currentSongId

        sessionStore.currentSongId = song.id
        sessionStore.currentSectionIndex = song.sections.isEmpty ? nil : 0

        // Only send song-level settings if we changed songs
        if previousSongId != song.id {
            applySongSettings(song)
        }

        // Apply first section's channel states
        if let firstSection = song.sections.first {
            applySectionSettings(firstSection)
        }

        // Auto-expand the selected song
        expandedSongIds.insert(song.id)
    }

    private func selectSection(song: MacSong, sectionIndex: Int) {
        let previousSongId = sessionStore.currentSongId

        sessionStore.currentSongId = song.id
        sessionStore.currentSectionIndex = sectionIndex

        // Only send song-level settings if we changed songs
        if previousSongId != song.id {
            applySongSettings(song)
        }

        // Apply section's channel states and MIDI
        if sectionIndex < song.sections.count {
            applySectionSettings(song.sections[sectionIndex])
        }
    }

    private func applySongSettings(_ song: MacSong) {
        // Set BPM (song level controls tempo for all sections)
        if let bpm = song.bpm {
            audioEngine.setTempo(bpm)
            midiEngine.currentBPM = Int(bpm)
            midiEngine.sendTapTempo(bpm: Int(bpm))
        }

        // Set scale/key (song level defines the key signature)
        if let scale = song.scale, let rootNote = song.rootNote {
            midiEngine.currentRootNote = rootNote.midiValue
            midiEngine.currentScaleType = scale
        }

        // NOTE: External MIDI messages are now handled at section/preset level only
        // Song level only controls BPM and key signature

        print("PresetGridView: Applied song settings for '\(song.name)' (BPM + key only)")
    }

    private func applySectionSettings(_ section: SongSection) {
        // Apply channel states
        audioEngine.applyChannelStates(section.channelStates)

        // Send section's external MIDI (e.g., Helix snapshot)
        midiEngine.sendExternalMIDIMessages(section.externalMIDIMessages)

        print("PresetGridView: Applied section '\(section.name)'")
    }

}

private extension MacSong {
    var summary: String {
        var info: [String] = []
        if let rootNote, let scale { info.append("\(rootNote.musicalName) \(scale.displayName.lowercased())") }
        if let bpm { info.append("\(bpm.formatted(.number.precision(.fractionLength(0...2)))) BPM") }
        info.append(sections.count == 1 ? "1 section" : "\(sections.count) sections")
        return info.joined(separator: "   ·   ")
    }

    mutating func addSection(mix: [MacChannelState]) {
        sections.append(SongSection(name: "Section \(sections.count + 1)", channelStates: mix, order: sections.count))
    }
}

private struct SongSectionRow: View {
    @EnvironmentObject private var midi: MacMIDIEngine
    let section: SongSection
    let index: Int
    let songID: UUID
    let colors: ThemeColors
    var active = false
    let mappings: [SongTriggerMapping]
    var select: (() -> Void)?
    let edit: () -> Void
    let learn: () -> Void
    let clear: (SongTriggerMapping) -> Void
    var delete: (() -> Void)?
    @State private var confirmingDelete = false
    @State private var removing: SongTriggerMapping?

    private var listening: Bool {
        midi.songTriggerLearnTarget?.songId == songID && midi.songTriggerLearnTarget?.sectionIndex == index
    }

    private func toggleLearn() {
        if listening { midi.cancelSongTriggerLearn() } else { learn() }
    }

    var body: some View {
        HStack(spacing: 5) {
            Button(action: select ?? edit) {
                HStack(spacing: 9) {
                    Text("\(index + 1)").font(TEFonts.mono(12, weight: .medium))
                        .foregroundStyle(active ? colors.padText : colors.secondaryText)
                        .frame(width: 26, height: 26)
                        .background(active ? colors.selectedPad : colors.field, in: RoundedRectangle(cornerRadius: ThemeStyle.radius(6)))
                    VStack(alignment: .leading, spacing: 3) {
                        Text(section.name)
                            .panelFont(.system(size: 14, weight: .semibold))
                            .foregroundStyle(colors.primaryText)
                        Text(detail)
                            .panelFont(.callout).foregroundStyle(listening ? colors.accentInk : colors.secondaryText)
                    }
                    .lineLimit(1)
                    Spacer(minLength: 0)
                }.contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help(select == nil ? "Edit \(section.name)" : "Recall \(section.name)")
            .accessibilityAddTraits(active ? .isSelected : [])
            Button(action: toggleLearn) {
                ViewThatFits(in: .horizontal) {
                    Text(listening ? "Stop learning" : "MIDI Learn").fixedSize()
                    Image(systemName: listening ? "stop.circle" : "antenna.radiowaves.left.and.right")
                }
            }
            .buttonStyle(MacButtonStyle(colors, listening ? .selected : .standard))
            .accessibilityLabel(listening ? "Stop learning" : "Learn a MIDI trigger for \(section.name)")
            .help(midi.isAvailable ? (listening ? "Stop listening for MIDI" : "Learn a MIDI trigger") : "MIDI unavailable")
            .disabled(!midi.isAvailable)
            Button(action: edit) { Image(systemName: "pencil") }
                .buttonStyle(MacButtonStyle(colors, .plain))
                .accessibilityLabel("Edit \(section.name)").help("Edit section")
            if delete != nil {
                Button { confirmingDelete = true } label: { Image(systemName: "trash") }
                    .buttonStyle(MacButtonStyle(colors, .plain))
                    .accessibilityLabel("Delete \(section.name)").help("Delete section")
            }
        }
        .padding(.horizontal, 6).padding(.vertical, 7)
        .background(active ? colors.rowHighlight : .clear, in: RoundedRectangle(cornerRadius: ThemeStyle.radius(8)))
        .contextMenu {
            if let select { Button("Select section", action: select) }
            Button("Edit section", action: edit)
            Button(listening ? "Stop learning" : "MIDI Learn", action: toggleLearn)
                .disabled(!midi.isAvailable)
            ForEach(mappings) { mapping in
                Button("Clear \(mapping.triggerDescription)", role: .destructive) { removing = mapping }
            }
            if delete != nil { Button("Delete section", role: .destructive) { confirmingDelete = true } }
        }
        .alert("Delete section?", isPresented: $confirmingDelete) {
            Button("Cancel", role: .cancel) {}
            Button("Delete", role: .destructive) { delete?() }
        } message: { Text("“\(section.name)” and its MIDI triggers will be removed from this song.") }
        .alert("Clear MIDI trigger?", isPresented: Binding(
            get: { removing != nil }, set: { if !$0 { removing = nil } }
        ), presenting: removing) { mapping in
            Button("Cancel", role: .cancel) {}
            Button("Clear", role: .destructive) { clear(mapping) }
        } message: { mapping in
            Text("\(mapping.triggerDescription) will no longer recall “\(section.name)”.")
        }
    }

    private var detail: String {
        if listening { return "Waiting for MIDI…" }
        var parts = mappings.map(\.triggerDescription)
        if !section.externalMIDIMessages.isEmpty { parts.append("\(section.externalMIDIMessages.count) MIDI out") }
        parts.append(section.channelStates.count == 1 ? "1 channel" : "\(section.channelStates.count) channels")
        return parts.joined(separator: "  ·  ")
    }
}

struct SongEditorSheet: View {
    @Environment(\.dismiss) private var dismiss
    @EnvironmentObject private var audio: MacAudioEngine
    @EnvironmentObject private var midi: MacMIDIEngine
    @State var draft: SongDraft
    let colors: ThemeColors
    let onSave: (SongDraft) -> Void
    @State private var editingSection: SongSection?
    @State private var bpm: Double
    @State private var useBPM: Bool
    @State private var root: NoteName
    @State private var scale: ScaleType
    @State private var useScale: Bool
    @FocusState private var nameFocused: Bool

    init(draft: SongDraft, colors: ThemeColors, onSave: @escaping (SongDraft) -> Void) {
        _draft = State(initialValue: draft)
        self.colors = colors
        self.onSave = onSave
        _bpm = State(initialValue: draft.song.bpm ?? 120)
        _useBPM = State(initialValue: draft.song.bpm != nil)
        _root = State(initialValue: draft.song.rootNote ?? .c)
        _scale = State(initialValue: draft.song.scale ?? .major)
        _useScale = State(initialValue: draft.song.scale != nil && draft.song.rootNote != nil)
    }

    private var canSave: Bool {
        !draft.song.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && (!useBPM || (40...240).contains(bpm))
    }

    var body: some View {
        VStack(spacing: 0) {
            MacSheetHeader(title: draft.isNew ? "New song" : "Edit song", colors: colors,
                           canSave: canSave, cancel: { dismiss() }, save: save)
            ScrollView {
                VStack(spacing: 12) {
                    songInfo
                    sections
                }.padding(16)
            }
        }
        .foregroundStyle(colors.primaryText)
        .background(colors.windowBackground)
        .frame(minWidth: 540, idealWidth: 630, minHeight: 440, idealHeight: 610)
        .macAppearance(colors)
        .onAppear { if draft.isNew { nameFocused = true } }
        .onDisappear { midi.cancelSongTriggerLearn() }
        .sheet(item: $editingSection) { section in
            SectionEditorSheet(draft: draft, section: section, colors: colors) { draft = $0 }
        }
    }

    private var songInfo: some View {
        Grid(alignment: .leading, horizontalSpacing: 15, verticalSpacing: 14) {
            GridRow {
                Text("Song name").fontWeight(.medium)
                TextField("Song name", text: $draft.song.name)
                    .macField(colors).panelFont(.system(size: 16, weight: .semibold)).focused($nameFocused)
            }
            GridRow {
                Toggle("Set tempo", isOn: $useBPM)
                HStack(spacing: 10) {
                    Slider(value: $bpm, in: 40...240, step: 1) { Text("Tempo") }.labelsHidden()
                    TextField("BPM", value: $bpm, format: .number.precision(.fractionLength(0...2)))
                        .macField(colors).frame(width: 70).monospacedDigit()
                    Text("BPM").foregroundStyle(colors.secondaryText)
                }.disabled(!useBPM)
            }
            if useBPM && !(40...240).contains(bpm) {
                GridRow {
                    Color.clear.frame(width: 1, height: 1)
                    Text("Enter a tempo from 40 to 240 BPM.").foregroundStyle(colors.error)
                }
            }
            GridRow {
                Toggle("Set key", isOn: $useScale)
                HStack {
                    Picker("Root", selection: $root) {
                        ForEach(NoteName.allCases, id: \.self) { note in Text(note.musicalName).tag(note) }
                    }.labelsHidden().frame(width: 80)
                    Picker("Scale", selection: $scale) {
                        ForEach(ScaleType.allCases, id: \.self) { value in Text(value.displayName).tag(value) }
                    }.labelsHidden()
                }.disabled(!useScale)
            }
        }.toggleStyle(.checkbox).macPanel(colors)
    }


    private var sections: some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack {
                Text("Sections").panelFont(.headline)
                Text("\(draft.song.sections.count)").foregroundStyle(colors.secondaryText).monospacedDigit()
                Spacer()
                Button("Add section", systemImage: "plus") {
                    draft.song.addSection(mix: audio.captureChannelStates())
                }.buttonStyle(MacButtonStyle(colors))
            }
            Text("Each new section starts with the current mix. Select a section to edit its mix and MIDI messages.")
                .foregroundStyle(colors.secondaryText).fixedSize(horizontal: false, vertical: true)
                .padding(.bottom, 7)
            ForEach(Array(draft.song.sections.enumerated()), id: \.element.id) { index, section in
                Divider()
                SongSectionRow(section: section, index: index, songID: draft.id, colors: colors,
                    mappings: draft.assignments(at: index),
                    edit: {
                        midi.cancelSongTriggerLearn()
                        editingSection = section
                    },
                    learn: {
                        midi.startSongTriggerLearn(songId: draft.id, songName: draft.song.name,
                            sectionIndex: index, sectionName: section.name) { draft.learn($0) }
                    },
                    clear: { draft.clear($0) },
                    delete: {
                        midi.cancelSongTriggerLearn()
                        draft.removeSection(at: index)
                    })
            }
        }.macPanel(colors)
    }

    private func save() {
        guard canSave else { return }
        midi.cancelSongTriggerLearn()
        draft.song.bpm = useBPM ? bpm : nil
        draft.song.rootNote = useScale ? root : nil
        draft.song.scale = useScale ? scale : nil
        onSave(draft)
        dismiss()
    }
}

struct SectionEditorSheet: View {
    @Environment(\.dismiss) private var dismiss
    @EnvironmentObject private var audio: MacAudioEngine
    @EnvironmentObject private var midi: MacMIDIEngine
    @EnvironmentObject private var store: MacSessionStore
    @State var draft: SongDraft
    @State var section: SongSection
    let colors: ThemeColors
    let onSave: (SongDraft) -> Void
    @State private var mix: [MacChannelState] = []
    @State private var loaded = false
    @State private var showingMIDIEditor = false
    @State private var showingHelixPicker = false
    @State private var confirmingDelete = false
    @State private var mixBeforeCapture: [MacChannelState]?

    private var index: Int? { draft.song.sections.firstIndex { $0.id == section.id } }
    private var isLearning: Bool {
        midi.songTriggerLearnTarget?.songId == draft.id && midi.songTriggerLearnTarget?.sectionIndex == index
    }
    private var canSave: Bool {
        index != nil && !section.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    var body: some View {
        VStack(spacing: 0) {
            MacSheetHeader(title: draft.song.name.isEmpty ? "Edit section" : "\(draft.song.name)  /  Edit section",
                           colors: colors, canSave: canSave, cancel: { dismiss() }, save: save)
            HStack(spacing: 12) {
                Text("Section name").fontWeight(.medium)
                TextField("Section name", text: $section.name)
                    .macField(colors).panelFont(.system(size: 16, weight: .semibold))
                Button("Delete section", systemImage: "trash") { confirmingDelete = true }
                    .buttonStyle(MacButtonStyle(colors, .danger))
            }
            .padding(14).background(colors.sectionBackground)
            HStack(alignment: .top, spacing: 12) {
                mixColumn
                ScrollView {
                    VStack(spacing: 12) {
                        midiInput
                        midiOutput
                    }
                }.frame(width: 300)
            }.padding(14)
        }
        .foregroundStyle(colors.primaryText)
        .background(colors.windowBackground)
        .frame(minWidth: 740, idealWidth: 880, minHeight: 440, idealHeight: 610)
        .macAppearance(colors)
        .onAppear {
            guard !loaded else { return }
            loaded = true
            mix = audio.captureChannelStates().map { current in
                section.channelStates.first { $0.channelId == current.channelId } ?? current
            }
        }
        .onDisappear { if isLearning { midi.cancelSongTriggerLearn() } }
        .sheet(isPresented: $showingMIDIEditor) {
            TEMIDIMessageEditorSheet(colors: colors) { section.externalMIDIMessages.append($0) }
        }
        .sheet(isPresented: $showingHelixPicker) {
            TEHelixSnapshotPickerSheet(colors: colors) { section.externalMIDIMessages.append(contentsOf: $0) }
        }
        .alert("Delete section?", isPresented: $confirmingDelete) {
            Button("Cancel", role: .cancel) {}
            Button("Delete", role: .destructive) {
                guard let index else { return }
                midi.cancelSongTriggerLearn()
                draft.removeSection(at: index)
                onSave(draft)
                dismiss()
            }
        } message: { Text("“\(section.name)” and its MIDI triggers will be removed from this song.") }
    }

    private var mixColumn: some View {
        VStack(spacing: 6) {
            HStack(spacing: 8) {
                Text("Mix").panelFont(.headline)
                Text("\(mix.count)").monospacedDigit().foregroundStyle(colors.secondaryText)
                Spacer()
                if let previous = mixBeforeCapture {
                    Button("Undo capture") {
                        mix = previous
                        mixBeforeCapture = nil
                    }.buttonStyle(MacButtonStyle(colors, .plain))
                }
                Button("Capture mixer", systemImage: "arrow.down.circle") {
                    mixBeforeCapture = mix
                    mix = audio.captureChannelStates()
                }.buttonStyle(MacButtonStyle(colors))
                    .disabled(audio.channelStrips.isEmpty)
            }
            Divider().padding(.top, 4)
            if mix.isEmpty {
                ContentUnavailableView("No channels", systemImage: "slider.vertical.3",
                    description: Text("Add a channel in the mixer to save its level here."))
            } else {
                ScrollView {
                    LazyVStack(spacing: 9) {
                        ForEach($mix) { $state in
                            let name = store.currentSession.channels.first { $0.id == state.channelId }?.name
                                ?? audio.channelStrips.first { $0.id == state.channelId }?.name
                                ?? "Channel"
                            ChannelStateEditorRow(channelState: $state, channelName: name, colors: colors)
                            Divider()
                        }
                    }.padding(.top, 4)
                }
            }
        }.macPanel(colors)
    }

    private var midiInput: some View {
        VStack(alignment: .leading, spacing: 9) {
            HStack {
                Text("MIDI in").panelFont(.headline)
                Spacer()
                Button(isLearning ? "Stop learning" : "MIDI Learn", action: toggleMIDILearn)
                    .buttonStyle(MacButtonStyle(colors, isLearning ? .selected : .standard))
                    .disabled(!midi.isAvailable)
            }
            Text(!midi.isAvailable ? "MIDI is unavailable. See MIDI settings."
                 : isLearning ? "Send a note, CC or program change now." : "Recall this section from a MIDI controller.")
                .foregroundStyle(isLearning ? colors.accentInk : colors.secondaryText)
                .fixedSize(horizontal: false, vertical: true)
            if let index {
                ForEach(draft.assignments(at: index)) { mapping in
                    HStack {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(mapping.triggerDescription).monospacedDigit()
                            if let source = mapping.sourceName {
                                Text(source).panelFont(.callout).foregroundStyle(colors.secondaryText)
                            }
                        }
                        Spacer()
                        Button("Clear") { draft.clear(mapping) }
                            .accessibilityLabel("Clear \(mapping.triggerDescription)")
                            .buttonStyle(MacButtonStyle(colors, .plain))
                    }
                }
            }
        }.macPanel(colors)
    }

    private var midiOutput: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("MIDI out").panelFont(.headline)
            Text("These messages are sent in order when the section starts.")
                .foregroundStyle(colors.secondaryText).fixedSize(horizontal: false, vertical: true)
            ForEach(section.externalMIDIMessages) { message in
                HStack {
                    Text(message.displayDescription).monospacedDigit()
                    Spacer()
                    Button { section.externalMIDIMessages.removeAll { $0.id == message.id } } label: {
                        Image(systemName: "minus.circle")
                    }.buttonStyle(MacButtonStyle(colors, .plain))
                        .accessibilityLabel("Remove \(message.displayDescription)").help("Remove message")
                }
            }
            Button {
                midi.cancelSongTriggerLearn()
                showingMIDIEditor = true
            } label: { Label("Add MIDI message", systemImage: "plus").frame(maxWidth: .infinity) }
            Button {
                midi.cancelSongTriggerLearn()
                showingHelixPicker = true
            } label: { Label("Add Helix snapshot", systemImage: "guitars").frame(maxWidth: .infinity) }
        }.buttonStyle(MacButtonStyle(colors)).macPanel(colors)
    }

    private func toggleMIDILearn() {
        guard let index else { return }
        if isLearning {
            midi.cancelSongTriggerLearn()
        } else {
            midi.startSongTriggerLearn(songId: draft.id, songName: draft.song.name,
                sectionIndex: index, sectionName: section.name) { draft.learn($0) }
        }
    }

    private func save() {
        guard canSave, let index else { return }
        midi.cancelSongTriggerLearn()
        let visible = Set(mix.map(\.channelId))
        section.channelStates = mix + section.channelStates.filter { !visible.contains($0.channelId) }
        draft.song.sections[index] = section
        onSave(draft)
        dismiss()
    }
}


private struct ChannelStateEditorRow: View {
    @Binding var channelState: MacChannelState
    let channelName: String
    let colors: ThemeColors

    private var panLabel: String {
        let amount = Int((channelState.pan * 100).rounded())
        return amount == 0 ? "C" : "\(amount > 0 ? "R" : "L")\(abs(amount))"
    }

    var body: some View {
        VStack(spacing: 5) {
            HStack(spacing: 6) {
                Text(channelName).fontWeight(.semibold).lineLimit(1).help(channelName)
                Spacer()
                Button("Mute") { channelState.isMuted.toggle() }
                    .buttonStyle(MacButtonStyle(colors, channelState.isMuted ? .mute : .standard))
                    .accessibilityLabel("Mute \(channelName)").accessibilityValue(channelState.isMuted ? "On" : "Off")
                Button("Solo") { channelState.isSoloed.toggle() }
                    .buttonStyle(MacButtonStyle(colors, channelState.isSoloed ? .selected : .standard))
                    .accessibilityLabel("Solo \(channelName)").accessibilityValue(channelState.isSoloed ? "On" : "Off")
            }
            HStack(spacing: 12) {
                mixSlider("Level", value: $channelState.volume, range: 0...1,
                    label: "\(Int((channelState.volume * 100).rounded()))%")
                mixSlider("Pan", value: $channelState.pan, range: -1...1, label: panLabel)
            }
        }
    }

    private func mixSlider(_ title: String, value: Binding<Float>, range: ClosedRange<Float>, label: String) -> some View {
        HStack(spacing: 7) {
            Text(title).foregroundStyle(colors.secondaryText)
            Slider(value: value, in: range) { Text("\(channelName) \(title)") }
                .labelsHidden().accessibilityValue(label)
            Text(label).monospacedDigit().frame(width: 39, alignment: .trailing)
        }
    }
}

private struct MIDIValueRow: View {
    let title: String
    @Binding var value: Int
    var offset = 0

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text(title).fontWeight(.medium)
                Spacer()
                Stepper(value: $value, in: 0...127) {
                    Text("\(value + offset)").monospacedDigit()
                }
                .accessibilityLabel(title)
                .accessibilityValue("\(value + offset)")
            }
            Slider(value: Binding(get: { Double(value) }, set: { value = Int($0.rounded()) }), in: 0...127, step: 1) {
                Text(title)
            }.labelsHidden().accessibilityValue("\(value + offset)")
        }
    }
}

private struct MIDIPreview: View {
    let messages: [ExternalMIDIMessage]
    let colors: ThemeColors

    var body: some View {
        HStack {
            Text("MIDI out").foregroundStyle(colors.secondaryText)
            Spacer()
            Text(messages.map(\.displayDescription).joined(separator: "  →  "))
                .font(TEFonts.mono(13, weight: .semibold)).foregroundStyle(colors.accentInk)
        }.macPanel(colors)
    }
}

struct TEMIDIMessageEditorSheet: View {
    @Environment(\.dismiss) private var dismiss
    let colors: ThemeColors
    let onSave: (ExternalMIDIMessage) -> Void
    @State private var type: MIDIMessageType = .programChange
    @State private var data1 = 0
    @State private var data2 = 127
    private var message: ExternalMIDIMessage { ExternalMIDIMessage(type: type, data1: data1, data2: data2) }

    var body: some View {
        VStack(spacing: 0) {
            MacSheetHeader(title: "MIDI message", colors: colors, action: "Add", cancel: { dismiss() }) {
                onSave(message)
                dismiss()
            }
            VStack(spacing: 14) {
                VStack(spacing: 16) {
                    Picker("Message", selection: $type) {
                        Text("Program change").tag(MIDIMessageType.programChange)
                        Text("Control change").tag(MIDIMessageType.controlChange)
                        Text("Note on").tag(MIDIMessageType.noteOn)
                        Text("Note off").tag(MIDIMessageType.noteOff)
                    }
                    MIDIValueRow(title: type == .controlChange ? "Controller" : type.data1Label.capitalized, value: $data1)
                    if type.requiresData2 {
                        MIDIValueRow(title: type.data2Label.capitalized, value: $data2)
                    }
                }.macPanel(colors)
                MIDIPreview(messages: [message], colors: colors)
            }.padding(16)
        }
        .foregroundStyle(colors.primaryText)
        .background(colors.windowBackground)
        .frame(width: 410)
        .macAppearance(colors)
    }
}

private struct HelixSnapshots: View {
    @Binding var snapshot: Int
    let colors: ThemeColors

    var body: some View {
        LazyVGrid(columns: Array(repeating: GridItem(.flexible()), count: 4), spacing: 8) {
            ForEach(0..<8, id: \.self) { index in
                Button { snapshot = index } label: {
                    Text("\(index + 1)").monospacedDigit()
                        .frame(maxWidth: .infinity, minHeight: 38)
                }
                .buttonStyle(MacButtonStyle(colors, snapshot == index ? .selected : .standard))
                .accessibilityLabel("Snapshot \(index + 1)")
                .accessibilityAddTraits(snapshot == index ? .isSelected : [])
            }
        }
    }
}

struct TEHelixPresetPickerSheet: View {
    @Environment(\.dismiss) private var dismiss
    let colors: ThemeColors
    let onSave: ([ExternalMIDIMessage]) -> Void
    @State private var setlist = 0
    @State private var preset = 0
    @State private var snapshot = 0
    @State private var includeSetlist = true
    @State private var includeSnapshot = false

    var body: some View {
        VStack(spacing: 0) {
            MacSheetHeader(title: "Helix preset", colors: colors, action: "Add", cancel: { dismiss() }) {
                onSave(previewMessages)
                dismiss()
            }
            VStack(spacing: 12) {
                VStack(alignment: .leading, spacing: 14) {
                    HStack {
                        Toggle("Change setlist", isOn: $includeSetlist)
                        Picker("Helix setlist", selection: $setlist) {
                            ForEach(HelixSetlist.allCases, id: \.rawValue) { set in
                                Text(set.displayName).tag(set.rawValue)
                            }
                        }.labelsHidden().disabled(!includeSetlist)
                    }
                    MIDIValueRow(title: "Preset", value: $preset, offset: 1)
                    Divider()
                    Toggle("Include snapshot", isOn: $includeSnapshot)
                    HelixSnapshots(snapshot: $snapshot, colors: colors).disabled(!includeSnapshot)
                }.macPanel(colors)
                MIDIPreview(messages: previewMessages, colors: colors)
            }.toggleStyle(.checkbox).padding(16)
        }
        .foregroundStyle(colors.primaryText)
        .background(colors.windowBackground)
        .frame(width: 500)
        .macAppearance(colors)
    }

    private var previewMessages: [ExternalMIDIMessage] {
        var messages: [ExternalMIDIMessage] = []
        if includeSetlist { messages.append(.helixSetlist(setlist)) }
        messages.append(.helixPreset(preset))
        if includeSnapshot { messages.append(.helixSnapshot(snapshot)) }
        return messages
    }
}

struct TEHelixSnapshotPickerSheet: View {
    @Environment(\.dismiss) private var dismiss
    let colors: ThemeColors
    let onSave: ([ExternalMIDIMessage]) -> Void
    @State private var snapshot = 0

    var body: some View {
        VStack(spacing: 0) {
            MacSheetHeader(title: "Helix snapshot", colors: colors, action: "Add", cancel: { dismiss() }) {
                onSave([.helixSnapshot(snapshot)])
                dismiss()
            }
            VStack(spacing: 12) {
                HelixSnapshots(snapshot: $snapshot, colors: colors).macPanel(colors)
                MIDIPreview(messages: [.helixSnapshot(snapshot)], colors: colors)
            }.padding(16)
        }
        .foregroundStyle(colors.primaryText)
        .background(colors.windowBackground)
        .frame(width: 430)
        .macAppearance(colors)
    }
}

extension ScaleType {
    var shortName: String {
        switch self {
        case .major: return "Maj"
        case .minor: return "Min"
        case .harmonicMinor: return "HMin"
        case .melodicMinor: return "Mel"
        case .dorian: return "Dor"
        case .phrygian: return "Phr"
        case .lydian: return "Lyd"
        case .mixolydian: return "Mix"
        case .locrian: return "Loc"
        case .pentatonicMajor: return "PntM"
        case .pentatonicMinor: return "Pntm"
        case .blues: return "Blu"
        case .chromatic: return "Chr"
        }
    }
}
