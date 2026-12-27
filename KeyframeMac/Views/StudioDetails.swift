import SwiftUI
import KeyframeKit

private extension String {
    var trimmed: String { trimmingCharacters(in: .whitespacesAndNewlines) }
    var optional: String? { trimmed.isEmpty ? nil : trimmed }
}

private struct DetailField: View {
    let name: String
    let placeholder: String
    let colors: ThemeColors
    var lines: Int = 1
    @Binding var value: String
    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            StudioCaption(name, colors)
            TextField(placeholder, text: $value, axis: lines == 1 ? .horizontal : .vertical)
                .lineLimit(1...lines).macField(colors)
                .accessibilityLabel(name)
        }
    }
}

private struct StudioForm<Content: View>: View {
    let title: String
    let action: String
    let colors: ThemeColors
    let save: () throws -> Void
    @ViewBuilder var content: () -> Content
    @Environment(\.dismiss) private var dismiss
    @State private var error: String?
    var body: some View {
        VStack(spacing: 0) {
            MacSheetHeader(title: title, colors: colors, action: action, cancel: { dismiss() }) {
                do { try save(); dismiss() } catch { self.error = error.localizedDescription }
            }
            VStack(alignment: .leading, spacing: 14) {
                content()
                if let error {
                    Label(error, systemImage: "exclamationmark.triangle").foregroundStyle(colors.error)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }.padding(20)
        }
        .frame(width: 520).foregroundStyle(colors.primaryText).background(colors.windowBackground)
    }
}

struct StudioSetDetails: View {
    let studio: StudioWorkspace
    let colors: ThemeColors
    let mode: StudioWorkspace.Sheet
    @State private var name: String
    @State private var date: String
    @State private var notes: String

    init(studio: StudioWorkspace, colors: ThemeColors, mode: StudioWorkspace.Sheet) {
        self.studio = studio
        self.colors = colors
        self.mode = mode
        let show = mode == .newSet ? nil : studio.draft
        let proposed = mode == .copySet ? "\(show?.name ?? "Setlist") · Copy" : show?.name ?? "New setlist"
        let title = mode == .set ? proposed : proposed.uniqueStudioName(among: studio.library.setlists.map(\.name))
        _name = State(initialValue: title)
        _notes = State(initialValue: show?.notes ?? "")
        _date = State(initialValue: mode == .copySet && show?.setlist.isPastForImport() == true ? "" : show?.date ?? "")
    }

    var body: some View {
        let title = mode == .set ? "Setlist details" : mode == .copySet ? "New arrangement" : "New setlist"
        StudioForm(title: title, action: mode == .set ? "Apply" : "Create", colors: colors, save: save) {
            DetailField(name: "Setlist name", placeholder: "Sunday evening", colors: colors, value: $name)
            DetailField(name: "Service date", placeholder: "YYYY-MM-DD · optional", colors: colors, value: $date)
            DetailField(name: "Set notes", placeholder: "Rehearsal notes", colors: colors, lines: 4, value: $notes)
            if mode == .copySet {
                Text("This creates an independent copy of the songs, cues and patches. Leave the date blank to rehearse at any time.")
                    .foregroundStyle(colors.secondaryText).fixedSize(horizontal: false, vertical: true)
            } else {
                Text("The iPad skips new deliveries more than a day after the service date.")
                    .foregroundStyle(colors.secondaryText)
            }
        }
    }

    private func save() throws {
        var next = StudioDraft(name: name.trimmed, date: date.optional)
        try next.setlist.validate()
        guard !studio.library.setlists.contains(where: {
            (mode != .set || $0.id != studio.draft?.id) && $0.name.localizedCaseInsensitiveCompare(name.trimmed) == .orderedSame && $0.date == date.optional
        }) else { throw LibraryError("This name and date are already in use.") }
        if mode == .set {
            studio.edit { $0.name = name.trimmed; $0.date = date.optional; $0.notes = notes.optional }
        } else {
            if mode == .copySet, let draft = studio.draft { next = draft.arrangement(named: name.trimmed) }
            next.date = date.optional
            next.notes = notes.optional
            studio.load(next)
        }
    }
}

struct StudioSongDetails: View {
    let studio: StudioWorkspace
    let colors: ThemeColors
    let existing: Bool
    @State private var value: StudioEntry
    @State private var stage: String
    @State private var key: String
    @State private var tempo: String
    @State private var meter: String
    @State private var played: String
    @State private var note: String

    init(studio: StudioWorkspace, colors: ThemeColors, entry: StudioEntry?) {
        self.studio = studio
        self.colors = colors
        existing = entry != nil
        _value = State(initialValue: entry ?? StudioEntry(title: ""))
        _stage = State(initialValue: entry?.stageTitle ?? "")
        _key = State(initialValue: entry?.soundingKey?.name ?? "")
        _tempo = State(initialValue: entry?.tempo.map { $0.formatted(.number.grouping(.never).precision(.fractionLength(0...6))) } ?? "")
        _meter = State(initialValue: entry?.song.timeSignature ?? "")
        _played = State(initialValue: entry?.song.playedKey?.name ?? "")
        _note = State(initialValue: entry?.notes ?? "")
    }

    var body: some View {
        StudioForm(title: existing ? "Song details" : "Add song", action: existing ? "Apply" : "Add song", colors: colors, save: save) {
            DetailField(name: "Library title", placeholder: "Song title", colors: colors, value: $value.song.title)
            DetailField(name: "Stage title", placeholder: "Use the library title", colors: colors, value: $stage)
            HStack(alignment: .top) {
                DetailField(name: "Key", placeholder: "D, Bb, F#m", colors: colors, value: $key)
                DetailField(name: "BPM", placeholder: "20–300", colors: colors, value: $tempo)
                DetailField(name: "Meter", placeholder: "4/4", colors: colors, value: $meter)
                DetailField(name: "Play in", placeholder: "As written", colors: colors, value: $played)
            }
            if existing {
                Text("Key and tempo changes apply to this set. Clear a field to use the song’s saved value.")
                    .fixedSize(horizontal: false, vertical: true).foregroundStyle(colors.secondaryText)
            }
            DetailField(name: "Setlist notes", placeholder: "Notes for this arrangement", colors: colors, lines: 4, value: $note)
            if let info = value.song.notes, !info.isEmpty {
                Text(info).foregroundStyle(colors.secondaryText).lineLimit(3).help(info)
            }
        }
    }

    private func save() throws {
        var next = value
        next.song.title = next.song.title.trimmed
        next.stageTitle = stage.optional
        next.notes = note.optional
        next.song.timeSignature = meter.optional
        next.song.playedKey = try played.optional.map { try MusicalKey($0) }
        let newKey = try key.optional.map { try MusicalKey($0) }
        let newTempo = try tempo.optional.map { text -> Double in
            guard let n = Double(text.replacingOccurrences(of: ",", with: ".")), (20...300).contains(n) else {
                throw LibraryError("Enter a tempo from 20 to 300 BPM or leave it blank.")
            }
            return n
        }
        if existing {
            if next.soundingKey != newKey { next.key = newKey }
            if next.tempo != newTempo { next.bpm = newTempo }
        } else {
            next.song.key = newKey
            next.song.bpm = newTempo
        }
        try next.song.validate()
        if existing { studio.update { $0 = next } }
        else { studio.add(next) }
    }
}

struct StudioCueDetails: View {
    let studio: StudioWorkspace
    let colors: ThemeColors
    let index: Int
    let existing: Bool
    @State private var name: String
    @State private var notes: String
    @State private var bars: String
    @State private var chords: String
    @State private var fade: Double
    @State private var copyMix = true

    init(studio: StudioWorkspace, colors: ThemeColors, song: LibrarySong, index: Int) {
        self.studio = studio
        self.colors = colors
        self.index = index
        let field = (song.sections ?? []).enumerated().first { $0.offset == index }?.element
        existing = field != nil
        _name = State(initialValue: field?.name ?? "")
        _notes = State(initialValue: field?.notes ?? "")
        _bars = State(initialValue: field?.bars.map(String.init) ?? "")
        _chords = State(initialValue: field?.chords?.map(\.name).joined(separator: "  ") ?? "")
        _fade = State(initialValue: field?.fadeSeconds ?? 0)
    }

    var body: some View {
        StudioForm(title: existing ? "Cue details" : "New cue", action: existing ? "Apply" : "Add cue", colors: colors, save: save) {
            DetailField(name: "Cue name", placeholder: "Verse, chorus, bridge…", colors: colors, value: $name)
            HStack {
                DetailField(name: "Bars", placeholder: "Optional", colors: colors, value: $bars).frame(width: 108)
                Spacer()
                VStack(alignment: .leading, spacing: 6) {
                    StudioCaption("Transition", colors)
                    HStack {
                        Slider(value: $fade, in: 0...max(10, fade), step: 0.1).accessibilityLabel("Fade seconds")
                        TextField("Seconds", value: $fade, format: .number.precision(.fractionLength(0...2)))
                            .monospacedDigit().macField(colors).frame(width: 65).accessibilityLabel("Transition seconds")
                        Text("s")
                    }
                }
            }
            VStack(alignment: .leading, spacing: 5) {
                DetailField(name: "Chords · song key", placeholder: "Space or comma between chords", colors: colors,
                            lines: 3, value: $chords)
                Text("Studio spreads chords evenly across the bars. Leave blank for a test chord.")
                    .panelFont(.callout).foregroundStyle(colors.secondaryText)
            }
            if !existing, studio.entry?.song.usesSectionMix == true {
                Toggle("Start with the selected cue’s mix", isOn: $copyMix)
            }
            DetailField(name: "Cue notes", placeholder: "Reminders for rehearsal", colors: colors, lines: 4, value: $notes)
            Text("Bloom uses the transition time. Cues advance manually on iPad.")
                .foregroundStyle(colors.secondaryText)
        }
    }

    private func save() throws {
        guard var song = studio.entry?.song, !name.trimmed.isEmpty else { throw LibraryError("Give this cue a name.") }
        guard bars.trimmed.isEmpty || (Int(bars.trimmed) ?? 0) > 0 else { throw LibraryError("Bars must be a positive whole number.") }
        if !existing {
            song.addSection(name.trimmed)
            if copyMix, song.usesSectionMix, index > 0, studio.cue < index {
                let mix = song.sections?[studio.cue].elements ?? []
                song.sections?[index].elements = mix
            }
        }
        song.sections?[index].name = name.trimmed
        song.sections?[index].bars = Int(bars.trimmed)
        let chart = try chords.split(whereSeparator: { $0.isWhitespace || $0 == "," || $0 == "|" }).map { try KeyframeKit.Chord(String($0)) }
        song.sections?[index].chords = chart.isEmpty ? nil : chart
        song.sections?[index].notes = notes.optional
        if fade != 0 || song.sections?[index].fadeSeconds != nil { song.sections?[index].fadeSeconds = fade }
        try song.validate()
        studio.update { $0.song = song }
        studio.selectCue(index)
    }
}

struct StudioLibraryPicker: View {
    let studio: StudioWorkspace
    let colors: ThemeColors
    @Environment(\.dismiss) private var dismiss
    @State private var query = ""

    var body: some View {
        VStack(spacing: 12) {
            HStack {
                Text("Song library").panelFont(.headline)
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction).buttonStyle(MacButtonStyle(colors))
            }
            TextField("Find a title or artist", text: $query).macField(colors)
            let songs = studio.library.songs.filter { query.isEmpty || $0.title.localizedStandardContains(query) || $0.artist?.localizedStandardContains(query) == true }
            List(songs) { song in
                HStack {
                    VStack(alignment: .leading, spacing: 3) {
                        Text(song.title).panelFont(.headline).lineLimit(2)
                        Text([song.artist, song.key?.name, song.bpm.map { "\($0.formatted()) BPM" }, "\(song.elements?.count ?? 0) layers"]
                            .compactMap { $0 }.joined(separator: " · ")).foregroundStyle(colors.secondaryText)
                    }
                    Spacer()
                    Button("Add") { studio.add(StudioEntry(song)); dismiss() }
                        .buttonStyle(MacButtonStyle(colors)).accessibilityLabel("Add \(song.title)")
                }.padding(.vertical, 4)
            }.listStyle(.plain).scrollContentBackground(.hidden)
                .overlay { if songs.isEmpty { ContentUnavailableView.search(text: query) } }
            Text("Shared songs get an independent copy when you edit their mix.")
                .foregroundStyle(colors.secondaryText)
        }.padding(16).frame(width: 544, height: 452).foregroundStyle(colors.primaryText).background(colors.windowBackground)
    }
}
