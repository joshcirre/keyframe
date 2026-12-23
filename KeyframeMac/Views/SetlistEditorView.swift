import SwiftUI

/// Keep a setlist in a draft until it is saved. Changing the selection, pressing
/// Escape or closing the sheet must not silently drop changes or create an empty set.
struct SetlistEditorView: View {
    @EnvironmentObject private var sessionStore: MacSessionStore
    @Environment(\.dismiss) private var dismiss
    @Environment(\.colorScheme) private var scheme
    @State private var draft: Setlist?
    @State private var original: Setlist?
    @State private var activateWhenSaved = false
    @State private var pending: Destination?
    @State private var removing: Setlist?
    @State private var started = false
    var startWithNew = false

    private enum Destination { case existing(Setlist), new, close }
    private var colors: ThemeColors { ThemeColors(isDarkMode: scheme == .dark) }
    private var session: MacSession { sessionStore.currentSession }
    private var changed: Bool { draft != original }
    private var valid: Bool { draft?.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false }

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text("Setlists").panelFont(.title3.bold())
                if changed { Text("Unsaved changes").foregroundStyle(colors.secondaryText) }
                Spacer()
                Button("Done") { request(.close) }
                    .buttonStyle(MacButtonStyle(colors))
            }
            .padding(14)
            .background(colors.sectionBackground)
            Divider()
            HSplitView {
                sidebar
                if let editing = draft {
                    SetlistDetailEditor(setlist: binding(for: editing), presets: session.presets, onSave: save, onCancel: { begin(nil) })
                        .id(editing.id)
                } else {
                    ContentUnavailableView {
                        Label("Choose a setlist", systemImage: "music.note.list")
                    } description: {
                        Text("Select a setlist on the left to edit the running order and notes.")
                    } actions: {
                        Button("New setlist") { request(.new) }.buttonStyle(MacButtonStyle(colors, .primary))
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }
        }
        .frame(minWidth: 770, idealWidth: 890, maxWidth: .infinity, minHeight: 480, idealHeight: 590, maxHeight: .infinity)
        .foregroundStyle(colors.primaryText)
        .background(colors.windowBackground)
        .interactiveDismissDisabled(changed)
        .onAppear {
            guard !started else { return }
            started = true
            if startWithNew { begin(nil, new: true, activate: true) }
            else { begin(session.activeSetlist ?? session.setlists.first) }
        }
        .alert("Save changes to this setlist?", isPresented: .init(
            get: { pending != nil }, set: { if !$0 { pending = nil } }
        ), presenting: pending) { destination in
            Button("Save") {
                if let draft { save(draft) }
                navigate(destination)
            }.disabled(!valid)
            Button("Discard changes", role: .destructive) { navigate(destination) }
            Button("Cancel", role: .cancel) {}
        }
        .alert("Delete setlist?", isPresented: .init(
            get: { removing != nil }, set: { if !$0 { removing = nil } }
        ), presenting: removing) { item in
            Button("Delete", role: .destructive) {
                if item.id == draft?.id { begin(nil) }
                sessionStore.deleteSetlist(item)
            }
            Button("Cancel", role: .cancel) {}
        } message: { item in
            Text("“\(item.name)” and its notes will be removed. Your presets will stay in the session.")
        }
    }

    // The outgoing text field may read or write once more while SwiftUI
    // removes it. Its binding only belongs to this particular draft.
    private func binding(for item: Setlist) -> Binding<Setlist> {
        Binding(
            get: { draft.flatMap { $0.id == item.id ? $0 : nil } ?? item },
            set: { if draft?.id == item.id { draft = $0 } }
        )
    }

    private var sidebar: some View {
        VStack(spacing: 0) {
            ScrollView {
                LazyVStack(spacing: 4) {
                    if original == nil, let draft {
                        Text(draft.name.isEmpty ? "Untitled" : draft.name)
                            .panelFont(.headline)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(10)
                            .background(colors.field, in: RoundedRectangle(cornerRadius: ThemeStyle.radius(8)))
                    }
                    ForEach(session.setlists) { item in
                        let selected = draft?.id == item.id
                        HStack(spacing: 4) {
                            Button { request(.existing(item)) } label: {
                                VStack(alignment: .leading, spacing: 4) {
                                    Text(item.name).fontWeight(.semibold).lineLimit(2)
                                    HStack(spacing: 5) {
                                        if session.activeSetlistId == item.id {
                                            Label("Active", systemImage: "checkmark.circle.fill")
                                                .foregroundStyle(colors.accentInk)
                                        }
                                        Text(item.countLabel).foregroundStyle(colors.secondaryText)
                                    }
                                    .panelFont(.system(size: 12, weight: .medium)).lineLimit(1)
                                }
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .padding(.vertical, 9)
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .accessibilityAddTraits(selected ? .isSelected : [])
                            Menu { actions(item) } label: { Image(systemName: "ellipsis.circle") }
                                .menuStyle(.borderlessButton)
                                .menuIndicator(.hidden)
                                .fixedSize()
                                .accessibilityLabel("Options for \(item.name)")
                        }
                        .padding(.horizontal, 10)
                        .background(selected ? colors.field : Color.clear, in: RoundedRectangle(cornerRadius: ThemeStyle.radius(8)))
                        .contextMenu { actions(item) }
                    }
                }
                .padding(8)
            }
            Divider()
            Button { request(.new) } label: { Label("New setlist", systemImage: "plus").frame(maxWidth: .infinity) }
                .buttonStyle(MacButtonStyle(colors))
                .padding(12)
        }
        .frame(minWidth: 200, idealWidth: 220, maxWidth: 270, maxHeight: .infinity)
        .background(colors.sectionBackground)
    }

    @ViewBuilder
    private func actions(_ item: Setlist) -> some View {
        Button("Edit") { request(.existing(item)) }
        Button("Set as active") { sessionStore.setActiveSetlist(item) }
            .disabled(session.activeSetlistId == item.id)
        Button("Duplicate") {
            var copy = item
            copy.id = UUID()
            copy.name += " Copy"
            sessionStore.addSetlist(copy)
        }
        Divider()
        Button("Delete…", role: .destructive) { removing = item }
    }

    private func request(_ destination: Destination) {
        if case let .existing(item) = destination, draft?.id == item.id { return }
        if changed { pending = destination } else { navigate(destination) }
    }

    private func navigate(_ destination: Destination) {
        switch destination {
        case let .existing(item): begin(item)
        case .new: begin(nil, new: true)
        case .close: dismiss()
        }
    }

    private func begin(_ item: Setlist?, new: Bool = false, activate: Bool = false) {
        original = item
        draft = new ? Setlist() : item
        activateWhenSaved = activate
    }

    private func save(_ value: Setlist) {
        var saved = value
        saved.name = saved.name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !saved.name.isEmpty else { return }
        if let latest = session.setlists.first(where: { $0.id == value.id }) {
            // Playback can advance while the editor is open.
            if let current = latest.currentEntry?.id, let index = saved.entries.firstIndex(where: { $0.id == current }) {
                saved.currentIndex = index
            }
            sessionStore.updateSetlist(saved)
        } else {
            sessionStore.addSetlist(saved)
            if activateWhenSaved { sessionStore.setActiveSetlist(saved) }
        }
        begin(saved)
    }
}

extension Setlist {
    /// A multi-selection is a Set, so its iteration order is not the order on screen.
    static func entries(for selected: Set<UUID>, in presets: [MacPreset]) -> [SetlistEntry] {
        presets.filter { selected.contains($0.id) }.map { SetlistEntry(presetId: $0.id) }
    }

    mutating func moveEntries(from source: IndexSet, to destination: Int) {
        let current = currentEntry?.id
        entries.move(fromOffsets: source, toOffset: destination)
        preservePosition(current)
    }

    mutating func deleteEntries(at offsets: IndexSet) {
        let current = currentEntry?.id
        let removedBefore = offsets.filter { $0 < currentIndex }.count
        entries.remove(atOffsets: offsets)
        currentIndex -= removedBefore
        preservePosition(current)
    }

    private mutating func preservePosition(_ current: UUID?) {
        currentIndex = entries.firstIndex(where: { $0.id == current }) ?? max(0, min(entries.count - 1, currentIndex))
    }
}

struct SetlistDetailEditor: View {
    @Binding var setlist: Setlist
    let presets: [MacPreset]
    let onSave: (Setlist) -> Void
    let onCancel: () -> Void
    @Environment(\.colorScheme) private var scheme
    @State private var showingPicker = false
    @State private var editingEntry: SetlistEntry?
    private var colors: ThemeColors { ThemeColors(isDarkMode: scheme == .dark) }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 12) {
                TextField("Setlist name", text: $setlist.name)
                    .panelFont(.system(size: 15, weight: .semibold))
                    .macField(colors)
                    .accessibilityLabel("Setlist name")
                Text(setlist.countLabel).foregroundStyle(colors.secondaryText)
            }
            .padding(14)
            .background(colors.sectionBackground)
            Divider()
            if setlist.entries.isEmpty {
                ContentUnavailableView {
                    Label(presets.isEmpty ? "No presets in this session" : "Add your first preset", systemImage: "music.note.list")
                } description: {
                    Text(presets.isEmpty ? MacPreset.emptyLibrary : "Choose presets below, then drag them into performance order.")
                        .frame(maxWidth: 340)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                rows
            }
            Divider()
            HStack(spacing: 8) {
                Button { showingPicker = true } label: { Label("Add presets", systemImage: "plus") }
                    .buttonStyle(MacButtonStyle(colors))
                    .disabled(presets.isEmpty)
                Spacer()
                Button("Cancel", action: onCancel)
                    .buttonStyle(MacButtonStyle(colors, .plain))
                    .keyboardShortcut(.cancelAction)
                Button("Save") { onSave(setlist) }
                    .buttonStyle(MacButtonStyle(colors, .primary))
                    .keyboardShortcut(.defaultAction)
                    .disabled(setlist.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
            .padding(14)
            .background(colors.sectionBackground)
        }
        .frame(minWidth: 470, maxHeight: .infinity)
        .background(colors.windowBackground)
        .foregroundStyle(colors.primaryText)
        .sheet(isPresented: $showingPicker) {
            PresetPickerView(presets: presets, existingEntries: setlist.entries) { additions in
                setlist.entries.append(contentsOf: additions)
                showingPicker = false
            }
        }
        .sheet(item: $editingEntry) { entry in
            EntryNotesEditor(entry: entry, preset: presets.first { $0.id == entry.presetId }, onSave: { changed in
                if let index = setlist.entries.firstIndex(where: { $0.id == changed.id }) {
                    setlist.entries[index] = changed
                }
                editingEntry = nil
            }, onCancel: { editingEntry = nil })
        }
    }

    private var rows: some View {
        List {
            ForEach(Array(setlist.entries.enumerated()), id: \.element.id) { index, entry in
                HStack(spacing: 10) {
                    Image(systemName: "line.3.horizontal").foregroundStyle(colors.secondaryText)
                        .accessibilityHidden(true)
                    Text(String(format: "%02d", index + 1))
                        .font(TEFonts.mono(12, weight: .semibold))
                        .foregroundStyle(colors.secondaryText)
                    VStack(alignment: .leading, spacing: 4) {
                        SetlistEntryTitle(preset: presets.first { $0.id == entry.presetId }, colors: colors)
                        if !entry.notes.isEmpty {
                            Text(entry.notes).foregroundStyle(colors.secondaryText).lineLimit(1).help(entry.notes)
                        }
                    }
                    Spacer(minLength: 0)
                    Button {
                        guard let current = setlist.entries.firstIndex(where: { $0.id == entry.id }) else { return }
                        setlist.entries[current].pauseAfter.toggle()
                    } label: { Image(systemName: entry.pauseAfter ? "pause.circle.fill" : "pause.circle") }
                        .buttonStyle(MacButtonStyle(colors, entry.pauseAfter ? .selected : .plain))
                        .accessibilityLabel("Pause after entry \(index + 1)")
                        .accessibilityValue(entry.pauseAfter ? "On" : "Off")
                        .help("Pause after this entry")
                    Button { editingEntry = entry } label: { Image(systemName: "note.text") }
                        .buttonStyle(MacButtonStyle(colors, .plain))
                        .accessibilityLabel("Edit notes for entry \(index + 1)")
                        .help("Edit performance notes")
                    Menu {
                        Button("Move up") { setlist.moveEntries(from: [index], to: index - 1) }
                            .disabled(index == 0)
                        Button("Move down") { setlist.moveEntries(from: [index], to: index + 2) }
                            .disabled(index == setlist.entries.count - 1)
                        Divider()
                        Button("Remove from setlist", role: .destructive) { setlist.deleteEntries(at: [index]) }
                    } label: {
                        Image(systemName: "ellipsis.circle")
                    }
                    .menuStyle(.borderlessButton)
                    .menuIndicator(.hidden)
                    .fixedSize()
                    .accessibilityLabel("Options for entry \(index + 1)")
                }
                .padding(.vertical, 6)
            }
            .onMove { setlist.moveEntries(from: $0, to: $1) }
            .onDelete { setlist.deleteEntries(at: $0) }
        }
        .listStyle(.inset)
        .scrollContentBackground(.hidden)
        .background(colors.sectionBackground)
    }
}

struct PresetPickerView: View {
    let presets: [MacPreset]
    let existingEntries: [SetlistEntry]
    let onAdd: ([SetlistEntry]) -> Void
    @Environment(\.dismiss) private var dismiss
    @Environment(\.colorScheme) private var scheme
    @State private var selected = Set<UUID>()
    private var colors: ThemeColors { ThemeColors(isDarkMode: scheme == .dark) }

    var body: some View {
        VStack(spacing: 0) {
            MacSheetHeader(title: "Add presets", colors: colors, action: selected.isEmpty ? "Add" : "Add \(selected.count)",
                           canSave: !selected.isEmpty, cancel: { dismiss() }) {
                onAdd(Setlist.entries(for: selected, in: presets))
            }
            if presets.isEmpty {
                ContentUnavailableView("No presets", systemImage: "music.note.list", description: Text(MacPreset.emptyLibrary))
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                HStack {
                    Text("\(selected.count) selected").monospacedDigit()
                    Spacer()
                    Button("Select all") { selected = Set(presets.map(\.id)) }
                    Button("Select none") { selected.removeAll() }.disabled(selected.isEmpty)
                }
                .padding(14)
                Divider()
                // A checkbox can add individual presets. The list retains the
                // usual Mac arrow, Command and Shift selection behavior.
                List(presets, selection: $selected) { preset in
                    HStack(spacing: 12) {
                        Toggle("Include \(preset.title)", isOn: Binding(
                            get: { selected.contains(preset.id) },
                            set: { picked in
                                if picked { selected.insert(preset.id) }
                                else { selected.remove(preset.id) }
                            }
                        )).toggleStyle(.checkbox).labelsHidden()
                        SetlistEntryTitle(preset: preset, colors: colors)
                        Spacer()
                        if existingEntries.contains(where: { $0.presetId == preset.id }) {
                            Text("In setlist").foregroundStyle(colors.secondaryText)
                        }
                    }
                    .padding(.vertical, 8)
                    .tag(preset.id)
                }
                .listStyle(.inset)
                .foregroundStyle(colors.primaryText)
                .scrollContentBackground(.hidden)
                .background(colors.sectionBackground)
                Text("Presets are added in the order shown. You can move them afterward.")
                    .foregroundStyle(colors.secondaryText)
                    .padding(14)
            }
        }
        .frame(minWidth: 470, idealWidth: 530, minHeight: 440, idealHeight: 580)
        .foregroundStyle(colors.primaryText)
        .background(colors.windowBackground)
    }
}

struct EntryNotesEditor: View {
    let entry: SetlistEntry
    let preset: MacPreset?
    let onSave: (SetlistEntry) -> Void
    let onCancel: () -> Void

    @State private var notes: String
    @State private var pauseAfter: Bool

    init(entry: SetlistEntry, preset: MacPreset?, onSave: @escaping (SetlistEntry) -> Void, onCancel: @escaping () -> Void) {
        self.entry = entry
        self.preset = preset
        self.onSave = onSave
        self.onCancel = onCancel
        _notes = State(initialValue: entry.notes)
        _pauseAfter = State(initialValue: entry.pauseAfter)
    }

    @Environment(\.colorScheme) private var scheme
    private var colors: ThemeColors { ThemeColors(isDarkMode: scheme == .dark) }

    var body: some View {
        VStack(spacing: 0) {
            MacSheetHeader(title: "Performance notes", colors: colors, cancel: onCancel) {
                var updated = entry
                updated.notes = notes
                updated.pauseAfter = pauseAfter
                onSave(updated)
            }
            VStack(alignment: .leading, spacing: 12) {
                SetlistEntryTitle(preset: preset, colors: colors)
                TextEditor(text: $notes)
                    .panelFont(.system(size: 15))
                    .scrollContentBackground(.hidden)
                    .padding(10)
                    .background(colors.sectionBackground, in: RoundedRectangle(cornerRadius: ThemeStyle.radius(10)))
                    .overlay { RoundedRectangle(cornerRadius: ThemeStyle.radius(10)).strokeBorder(colors.border, lineWidth: colors.borderWidth) }
                    .accessibilityLabel("Performance notes")
                Toggle("Pause after this entry", isOn: $pauseAfter)
            }
            .padding(16)
        }
        .frame(minWidth: 410, idealWidth: 465, minHeight: 320, idealHeight: 370)
        .foregroundStyle(colors.primaryText)
        .background(colors.windowBackground)
    }
}
