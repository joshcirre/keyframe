import SwiftUI

/// The Mac performance window recalls presets from the open document. The
/// library that sends setlists to iPad is separate from this window.
struct SetlistView: View {
    @EnvironmentObject var sessionStore: MacSessionStore
    @EnvironmentObject var audioEngine: MacAudioEngine
    @EnvironmentObject var midiEngine: MacMIDIEngine
    @ObservedObject var themeProvider: ThemeProvider = .shared
    @Environment(\.openWindow) private var openWindow
    @State private var showingPicker = false
    @State private var editAfterPicker = false
    @State private var editor: Editor?

    private enum Editor: Identifiable { case manage, create
        var id: Self { self }
    }
    private var colors: ThemeColors { themeProvider.colors }
    private var session: MacSession { sessionStore.currentSession }
    private var active: Setlist? { session.activeSetlist }

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            if let setlist = active, !setlist.entries.isEmpty {
                GeometryReader { proxy in
                    HStack(spacing: 0) {
                        VStack(spacing: 0) {
                            selection(setlist)
                            navigation(setlist)
                        }
                        .padding(20)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        Divider()
                        runningOrder(setlist)
                            .frame(width: max(240, min(440, proxy.size.width * 0.41)))
                    }
                }
            } else {
                empty
            }
        }
        .foregroundStyle(colors.primaryText)
        .background(colors.windowBackground)
        .macAppearance(colors)
        .sheet(isPresented: $showingPicker, onDismiss: {
            if editAfterPicker {
                editAfterPicker = false
                editor = .manage
            }
        }) {
            SetlistPickerView(setlists: session.setlists, activeID: active?.id, onSelect: { set in
                sessionStore.setActiveSetlist(set)
                showingPicker = false
            }, onEdit: {
                editAfterPicker = true
                showingPicker = false
            })
        }
        .sheet(item: $editor) { destination in
            SetlistEditorView(startWithNew: destination == .create)
        }
    }

    private var header: some View {
        HStack(spacing: 10) {
            Button { showingPicker = true } label: {
                HStack(spacing: 8) {
                    Image(systemName: "list.number")
                    Text(active?.name ?? "Choose setlist").lineLimit(1)
                    Image(systemName: "chevron.down").panelFont(.caption.bold())
                }
            }
            .buttonStyle(MacButtonStyle(colors))
            Spacer()
            Button { openWindow(id: "ipad-sounds") } label: { Label("iPad sounds", systemImage: "ipad") }
                .buttonStyle(MacButtonStyle(colors))
                .help("Browse the instruments and effects on your iPad")
            Button { editor = .manage } label: { Label("Edit setlists", systemImage: "pencil") }
                .buttonStyle(MacButtonStyle(colors))
            Button { editor = .create } label: { Label("New", systemImage: "plus") }
                .buttonStyle(MacButtonStyle(colors, .primary))
                .accessibilityLabel("New setlist")
        }
        .padding(14)
        .background(colors.sectionBackground)
    }

    private func preset(_ entry: SetlistEntry) -> MacPreset? {
        session.presets.first { $0.id == entry.presetId }
    }

    private func selection(_ setlist: Setlist) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            if let entry = setlist.currentEntry {
                HStack {
                    Text("\(setlist.currentIndex + 1) of \(setlist.entries.count)").monospacedDigit()
                    if entry.pauseAfter { Label("Pause after", systemImage: "pause.circle.fill") }
                }
                .panelFont(.headline)
                .foregroundStyle(colors.accentInk)
                if let current = preset(entry) {
                    Text(current.title)
                        .panelFont(.system(size: 45, weight: .bold))
                        .minimumScaleFactor(0.55)
                        .lineLimit(2)
                        .help(current.title)
                    if current.songName != nil {
                        Text(current.name).panelFont(.title2.weight(.medium)).lineLimit(1)
                    }
                    Text(current.details)
                        .panelFont(.system(size: 18, weight: .semibold))
                        .monospacedDigit()
                        .foregroundStyle(colors.secondaryText)
                        .lineLimit(1)
                } else {
                    Label("Preset unavailable", systemImage: "exclamationmark.triangle")
                        .panelFont(.title3.bold())
                    Text("The saved preset is missing from this session. Choose a different entry or edit the setlist.")
                        .foregroundStyle(colors.secondaryText)
                }
                if !entry.notes.isEmpty {
                    Divider()
                    ScrollView {
                        Text(entry.notes)
                            .panelFont(.system(size: 16))
                            .lineSpacing(4)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .textSelection(.enabled)
                    }
                    .frame(minHeight: 36)
                }
            } else {
                Text("Select an entry").panelFont(.title.bold())
            }
            Spacer(minLength: 6)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func navigation(_ setlist: Setlist) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            Divider()
            VStack(alignment: .leading, spacing: 4) {
                Text("Up next").foregroundStyle(colors.secondaryText)
                if setlist.hasNext, setlist.entries.indices.contains(setlist.currentIndex + 1) {
                    Text(preset(setlist.entries[setlist.currentIndex + 1])?.title ?? "Preset unavailable")
                        .panelFont(.title3.bold()).lineLimit(1)
                } else {
                    Text("End of setlist").panelFont(.title3.bold())
                }
            }
            HStack(spacing: 10) {
                Button(action: previousSong) {
                    Label("Previous", systemImage: "chevron.left").frame(maxWidth: .infinity, minHeight: 42)
                }
                .buttonStyle(MacButtonStyle(colors))
                .keyboardShortcut(.leftArrow, modifiers: [])
                .disabled(!setlist.hasPrevious)
                Button(action: nextSong) {
                    HStack { Text("Next"); Image(systemName: "chevron.right") }
                        .frame(maxWidth: .infinity, minHeight: 42)
                }
                .buttonStyle(MacButtonStyle(colors, .selected))
                .keyboardShortcut(.rightArrow, modifiers: [])
                .disabled(!setlist.hasNext)
            }
        }
    }

    private func runningOrder(_ setlist: Setlist) -> some View {
        ScrollViewReader { scroll in
            ScrollView {
                LazyVStack(spacing: 6) {
                    ForEach(Array(setlist.entries.enumerated()), id: \.element.id) { index, entry in
                        let selected = index == setlist.currentIndex
                        Button { goToSong(at: index) } label: {
                            HStack(spacing: 10) {
                                Text(String(format: "%02d", index + 1))
                                    .font(TEFonts.mono(12, weight: .semibold))
                                    .foregroundStyle(selected ? colors.padText : colors.secondaryText)
                                SetlistEntryTitle(preset: preset(entry), selected: selected, colors: colors)
                                Spacer(minLength: 0)
                                if entry.pauseAfter {
                                    Image(systemName: "pause.circle").help("Pause after this entry")
                                }
                                if selected { Image(systemName: "play.fill").panelFont(.caption) }
                            }
                            .padding(12)
                            .foregroundStyle(selected ? colors.padText : colors.primaryText)
                            .background(selected ? colors.selectedPad : colors.sectionBackground, in: RoundedRectangle(cornerRadius: ThemeStyle.radius(8)))
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .disabled(preset(entry) == nil)
                        .accessibilityAddTraits(selected ? .isSelected : [])
                        .id(entry.id)
                    }
                }
                .padding(10)
            }
            .background(colors.sectionBackground)
            .onChange(of: setlist.currentEntry?.id, initial: true) { _, id in
                if let id { scroll.scrollTo(id) }
            }
        }
    }

    private var empty: some View {
        VStack(spacing: 14) {
            Image(systemName: "music.note.list").panelFont(.system(size: 32)).foregroundStyle(colors.accentInk)
            Text(active == nil ? "Choose a setlist" : "This setlist is empty").panelFont(.title2.bold())
            Text(session.presets.isEmpty ? MacPreset.emptyLibrary : "Use presets from this session to build a running order.")
                .foregroundStyle(colors.secondaryText)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 390)
            HStack {
                if !session.setlists.isEmpty {
                    Button("Choose setlist") { showingPicker = true }.buttonStyle(MacButtonStyle(colors))
                }
                Button(active == nil ? "Create setlist" : "Edit setlist") {
                    editor = active == nil ? .create : .manage
                }.buttonStyle(MacButtonStyle(colors, .primary))
            }
        }
        .padding()
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func nextSong() {
        if let preset = sessionStore.nextSetlistEntry() {
            activatePreset(preset)
        }
    }

    private func previousSong() {
        if let preset = sessionStore.previousSetlistEntry() {
            activatePreset(preset)
        }
    }

    private func goToSong(at index: Int) {
        if let preset = sessionStore.goToSetlistEntry(at: index) {
            activatePreset(preset)
        }
    }

    private func activatePreset(_ preset: MacPreset) {
        // Apply scale settings
        if let scale = preset.scale, let rootNote = preset.rootNote {
            midiEngine.currentRootNote = rootNote.midiValue
            midiEngine.currentScaleType = scale
        }

        // Apply BPM
        if let bpm = preset.bpm {
            audioEngine.setTempo(bpm)
            midiEngine.currentBPM = Int(bpm)
            midiEngine.sendTapTempo(bpm: Int(bpm))
        }

        // Apply channel states with spillover support
        audioEngine.applyChannelStates(
            preset.channelStates,
            spilloverEnabled: sessionStore.currentSession.spilloverEnabled
        )

        // Send external MIDI messages
        midiEngine.sendExternalMIDIMessages(preset.externalMIDIMessages)

        // Handle backing track
        if let backingTrack = preset.backingTrack, backingTrack.autoStart {
            audioEngine.loadAndPlayBackingTrack(backingTrack)
        } else {
            audioEngine.unloadBackingTrack()
        }

        print("SetlistView: Activated preset '\(preset.name)'")
    }
}

extension MacPreset {
    static let emptyLibrary = "This setlist uses presets saved in a Mac session. Open a session with presets, or use Songs to play song sections."
    var title: String {
        guard let songName, !songName.isEmpty else { return name }
        return songName
    }

    var details: String {
        var values = [String]()
        if let rootNote { values.append([rootNote.musicalName, scale?.shortName].compactMap { $0 }.joined(separator: " ")) }
        if let bpm { values.append("\(Int(bpm)) BPM") }
        return values.joined(separator: "    ")
    }
}

extension Setlist {
    var countLabel: String {
        entries.count == 1 ? "1 entry" : "\(entries.count) entries"
    }
}

struct SetlistEntryTitle: View {
    @Environment(\.backgroundProminence) private var prominence
    let preset: MacPreset?
    var selected = false
    let colors: ThemeColors

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            if let preset {
                Text(preset.title).panelFont(.system(size: 14, weight: .semibold)).lineLimit(1).help(preset.title)
                    .foregroundStyle(prominence == .increased ? Color(nsColor: .alternateSelectedControlTextColor) : (selected ? colors.padText : colors.primaryText))
                let details = [preset.songName != nil ? preset.name : nil, preset.details]
                    .compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " · ")
                if !details.isEmpty {
                    Text(details).panelFont(.system(size: 12, weight: .medium)).monospacedDigit()
                        .foregroundStyle(prominence == .increased ? Color(nsColor: .alternateSelectedControlTextColor) : (selected ? colors.padText : colors.secondaryText))
                        .lineLimit(1).help(details)
                }
            } else {
                Label("Preset unavailable", systemImage: "exclamationmark.triangle")
                    .foregroundStyle(selected ? colors.padText : colors.warning)
            }
        }
    }
}

struct SetlistPickerView: View {
    let setlists: [Setlist]
    var activeID: UUID?
    let onSelect: (Setlist) -> Void
    let onEdit: () -> Void
    @Environment(\.dismiss) private var dismiss
    @Environment(\.colorScheme) private var scheme
    private var colors: ThemeColors { ThemeColors(isDarkMode: scheme == .dark) }

    var body: some View {
        VStack(spacing: 0) {
            MacSheetHeader(title: "Choose setlist", colors: colors, action: "Edit all", cancel: { dismiss() }, save: onEdit)
            if setlists.isEmpty {
                ContentUnavailableView("No setlists yet", systemImage: "music.note.list",
                                       description: Text("Choose Edit all to create a setlist."))
            } else {
                ScrollView {
                    LazyVStack(spacing: 8) {
                        ForEach(setlists) { setlist in
                            Button { onSelect(setlist) } label: {
                                HStack(spacing: 12) {
                                    Image(systemName: setlist.id == activeID ? "checkmark.circle.fill" : "circle")
                                        .foregroundStyle(setlist.id == activeID ? colors.accentInk : colors.secondaryText)
                                    Text(setlist.name).panelFont(.headline).lineLimit(2)
                                    Spacer()
                                    Text(setlist.countLabel).foregroundStyle(colors.secondaryText)
                                }
                                .macPanel(colors)
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .accessibilityAddTraits(setlist.id == activeID ? .isSelected : [])
                        }
                    }
                    .padding(14)
                }
            }
        }
        .frame(minWidth: 400, idealWidth: 445, minHeight: 320, idealHeight: 440)
        .foregroundStyle(colors.primaryText)
        .background(colors.windowBackground)
    }
}
