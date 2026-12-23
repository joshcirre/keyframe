import SwiftUI

/// A degree can have several buttons. Keep the engine's note-to-degree representation
/// throughout editing so that changing just the octave never drops other assignments.
struct ChordMapDraft {
    var mapping: ChordMapping

    func notes(secondary: Bool) -> [Int: Int] {
        guard secondary else { return mapping.buttonMap }
        if mapping.secondaryButtonMap.isEmpty, let start = mapping.secondaryStartNote, (0...127).contains(start) {
            return Dictionary(uniqueKeysWithValues: (start...min(127, start + 6)).map { ($0, $0 - start + 1) })
        }
        return mapping.secondaryButtonMap
    }

    mutating func clear(_ degree: Int? = nil, secondary: Bool) {
        let remaining = notes(secondary: secondary).filter { degree != nil && $0.value != degree }
        if secondary {
            mapping.secondaryButtonMap = remaining
            mapping.secondaryStartNote = nil
        } else {
            mapping.buttonMap = remaining
        }
    }

    mutating func assign(_ note: Int, degree: Int, secondary: Bool) {
        guard (0...127).contains(note), (1...7).contains(degree) else { return }
        guard notes(secondary: secondary)[note] != degree else { return }
        clear(degree, secondary: secondary)
        if secondary {
            mapping.buttonMap.removeValue(forKey: note)
            mapping.secondaryButtonMap[note] = degree
        } else {
            if notes(secondary: true)[note] != nil {
                var remaining = notes(secondary: true)
                remaining.removeValue(forKey: note)
                mapping.secondaryStartNote = nil
                mapping.secondaryButtonMap = remaining
            }
            mapping.buttonMap[note] = degree
        }
    }
}

struct ChordMapView: View {
    private struct Target: Equatable {
        var degree: Int
        var secondary: Bool
        var title: String { secondary ? "\(degree)" : ["I", "II", "III", "IV", "V", "VI", "VII"][degree - 1] }
        var label: String { secondary ? "Note \(degree)" : "Chord \(title)" }
    }

    @Environment(\.dismiss) private var dismiss
    @State private var midiEngine = MIDIEngine.shared
    @State private var draft = ChordMapDraft(mapping: MIDIEngine.shared.chordMapping)
    @State private var learning: Target?
    @State private var clearSecondary: Bool?

    var body: some View {
        VStack(spacing: 0) {
            EditorHeader(title: "Chord map", cancel: { dismiss() }, confirmTitle: "Save") {
                stopLearning()
                midiEngine.chordMapping = draft.mapping
                dismiss()
            }
            GeometryReader { geometry in
                let columns = geometry.size.width >= 690 ? 7 : (geometry.size.width >= 396 ? 4 : 3)
                ScrollViewReader { proxy in
                    ScrollView {
                        VStack(alignment: .leading, spacing: 16) {
                            instructions
                            zone(secondary: false, columns: columns)
                            VStack(alignment: .leading, spacing: 10) {
                                TEToggle(label: "Secondary zone", isOn: $draft.mapping.secondaryZoneEnabled)
                                    .accessibilityIdentifier("map.secondary")
                                EditorHelp("Split the controller to send single notes to channels with Single note target enabled.")
                            }
                            .editorPanel()
                            .id("secondary-zone")
                            if draft.mapping.secondaryZoneEnabled { zone(secondary: true, columns: columns) }
                        }
                        .padding(16)
                    }
                    .scrollBounceBehavior(.basedOnSize)
                    .onChange(of: draft.mapping.secondaryZoneEnabled) { _, enabled in
                        stopLearning()
                        if enabled { proxy.scrollTo("secondary-zone", anchor: .top) }
                    }
                }
            }
        }
        .background(ThemeColors.setup.windowBackground)
        .foregroundStyle(ThemeColors.setup.primaryText)
        .preferredColorScheme(ThemeColors.setup.scheme)
        .onDisappear { stopLearning() }
        .alert("Clear this zone?", isPresented: .init(
            get: { clearSecondary != nil }, set: { if !$0 { clearSecondary = nil } }
        ), presenting: clearSecondary) { secondary in
            Button("Cancel", role: .cancel) {}
            Button("Clear zone", role: .destructive) { draft.clear(secondary: secondary) }
        } message: { secondary in
            Text(secondary ? "Remove all single note assignments?" : "Remove all chord assignments?")
        }
    }

    private var instructions: some View {
        VStack(alignment: .leading, spacing: 10) {
            if let learning {
                HStack {
                    Text("Listening for \(learning.label.lowercased())…").panelFont(.headline)
                    Spacer(minLength: 4)
                    Button("Stop") { stopLearning() }
                        .buttonStyle(PanelButtonStyle())
                        .accessibilityIdentifier("map.stop")
                }
            } else {
                Label(midiEngine.connectedSources.isEmpty ? "No MIDI source connected" : "Map controller buttons",
                      systemImage: "pianokeys")
                    .panelFont(.headline)
                    .foregroundStyle(midiEngine.connectedSources.isEmpty ? ThemeColors.setup.accentInk : ThemeColors.setup.primaryText)
                    .frame(minHeight: 44)
            }
            EditorHelp("Tap a degree and play a MIDI note to replace its assignments. Each note can trigger one degree.")
        }
        .padding(.horizontal, 4)
    }

    private func zone(secondary: Bool, columns: Int) -> some View {
        let map = draft.notes(secondary: secondary)
        return VStack(alignment: .leading, spacing: 14) {
            HStack {
                PanelTitle(secondary ? "Single notes" : "Chords")
                Text("\(Set(map.values).count) of 7").panelFont(.subheadline.monospacedDigit())
                    .foregroundStyle(ThemeColors.setup.secondaryText)
                Spacer(minLength: 4)
                if !map.isEmpty {
                    Button("Clear all") {
                        stopLearning()
                        clearSecondary = secondary
                    }
                    .buttonStyle(PanelButtonStyle(.destructive))
                    .accessibilityIdentifier(secondary ? "map.clearNotes" : "map.clearChords")
                }
            }
            LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 8), count: columns), spacing: 10) {
                ForEach(1...7, id: \.self) { degree in
                    let target = Target(degree: degree, secondary: secondary)
                    degreeCell(target, notes: map.keys.filter { map[$0] == degree }.sorted())
                }
            }
            Divider()
            TEPicker(label: secondary ? "Single note octave" : "Chord octave",
                     selection: secondary ? $draft.mapping.secondaryBaseOctave : $draft.mapping.baseOctave,
                     orderedOptions: (2...5).map { ($0, String($0)) })
            if !secondary { EditorHelp("Octave 4 includes middle C.") }
        }
        .editorPanel()
    }

    private func degreeCell(_ target: Target, notes: [Int]) -> some View {
        let active = learning == target
        let assigned = !notes.isEmpty
        let names = notes.map(noteName).joined(separator: "  ")
        let id = target.secondary ? "note" : "chord"
        return VStack(spacing: 0) {
            Button { learn(target) } label: {
                VStack(spacing: 6) {
                    Text(target.title).panelFont(.title3.bold())
                    Text(active ? "Listening" : (assigned ? names : "Learn"))
                        .panelFont(.caption.monospacedDigit().weight(.semibold))
                        .multilineTextAlignment(.center)
                        .lineLimit(3, reservesSpace: true)
                        .minimumScaleFactor(0.8)
                }
                .foregroundStyle(active ? ThemeColors.setup.accentText : (assigned ? ThemeColors.stage.primaryText : ThemeColors.setup.primaryText))
                .padding(.vertical, 10)
                .padding(.horizontal, 4)
                .frame(maxWidth: .infinity, minHeight: 90)
                .background(active ? ThemeColors.setup.accent : (assigned ? ThemeColors.stage.sectionBackground : ThemeColors.setup.windowBackground), in: .rect(cornerRadius: ThemeStyle.radius(10)))
            }
            .buttonStyle(PressFeedback())
            .accessibilityLabel(target.label)
            .accessibilityHint(active ? "Tap again to stop listening." : "Play a MIDI note after tapping to assign it.")
            .accessibilityValue(active ? "Listening" : (assigned ? names : "Unassigned"))
            .accessibilityIdentifier("map.\(id).\(target.degree)")
            if assigned {
                Button {
                    stopLearning()
                    draft.clear(target.degree, secondary: target.secondary)
                } label: { Image(systemName: "xmark").panelFont(.footnote.bold()) }
                .buttonStyle(PanelButtonStyle(.quiet))
                .accessibilityLabel("Clear \(target.label)")
                .accessibilityIdentifier("map.clear.\(id).\(target.degree)")
            } else {
                Color.clear.frame(height: 44).accessibilityHidden(true)
            }
        }
    }

    private func learn(_ target: Target) {
        if learning == target { stopLearning(); return }
        learning = target
        midiEngine.onNoteLearn = { note, _, _ in
            guard learning == target else { return }
            draft.assign(note, degree: target.degree, secondary: target.secondary)
            stopLearning()
        }
        midiEngine.isLearningMode = true
    }

    private func stopLearning() {
        guard learning != nil else { return }
        midiEngine.isLearningMode = false
        midiEngine.onNoteLearn = nil
        learning = nil
    }

    private func noteName(_ note: Int) -> String {
        guard (0...127).contains(note) else { return "\(note)" }
        let names = ["C", "C♯", "D", "D♯", "E", "F", "F♯", "G", "G♯", "A", "A♯", "B"]
        return "\(names[note % 12])\(note / 12 - 1)"
    }
}

#Preview { ChordMapView() }
