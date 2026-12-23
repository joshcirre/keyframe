import SwiftUI

/// The zone editor is hosted by previews and tests. Keep changes local to the
/// sheet so Cancel doesn't write back to the channel.
struct ZoneEditorView: View {
    @Binding var zones: [KeyboardZone]
    let channelName: String
    let onSave: () -> Void

    @ObservedObject private var theme = ThemeProvider.shared
    @Environment(\.dismiss) private var dismiss
    @State private var draft: [KeyboardZone]
    @State private var selection: UUID?
    private var colors: ThemeColors { theme.colors }

    init(zones: Binding<[KeyboardZone]>, channelName: String, onSave: @escaping () -> Void) {
        _zones = zones
        _draft = State(initialValue: zones.wrappedValue)
        _selection = State(initialValue: zones.wrappedValue.first?.id)
        self.channelName = channelName
        self.onSave = onSave
    }

    var body: some View {
        VStack(spacing: 0) {
            MacSheetHeader(title: "\(channelName)  /  Keyboard zones", colors: colors,
                           canSave: draft.allSatisfy { $0.lowNote <= $0.highNote },
                           cancel: { dismiss() }) {
                zones = draft
                onSave()
                dismiss()
            }
            KeyboardVisualization(zones: draft, colors: colors)
                .frame(height: 79)
                .padding(.horizontal, 16).padding(.vertical, 12)
            if draft.isEmpty {
                ContentUnavailableView {
                    Label("All notes pass through", systemImage: "pianokeys")
                } description: {
                    Text("Add zones to split the keyboard or filter a range of notes.")
                } actions: {
                    Button("Add zone", action: addZone).buttonStyle(MacButtonStyle(colors, .primary))
                }
            } else {
                HStack(alignment: .top, spacing: 10) {
                    VStack(spacing: 8) {
                        List(selection: $selection) {
                            ForEach(Array(draft.enumerated()), id: \.element.id) { index, zone in
                                Label {
                                    VStack(alignment: .leading, spacing: 3) {
                                        Text(zone.name).panelFont(.headline).lineLimit(1)
                                        Text("\(KeyboardZone.noteName(for: zone.lowNote)) – \(KeyboardZone.noteName(for: zone.highNote))")
                                            .monospacedDigit()
                                    }
                                } icon: {
                                    if zone.isEnabled {
                                        Circle().fill(colors.zoneColors[index % colors.zoneColors.count]).frame(width: 10, height: 10)
                                    } else {
                                        Image(systemName: "minus.circle").accessibilityLabel("Disabled")
                                    }
                                }
                                .tag(zone.id)
                                .padding(.vertical, 5)
                                .contextMenu {
                                    Button("Delete zone", role: .destructive) { remove(zone.id) }
                                }
                            }.onDelete { indices in
                                let ids = indices.map { draft[$0].id }
                                ids.forEach(remove)
                            }
                        }.listStyle(.inset).scrollContentBackground(.hidden)
                        HStack {
                            Button("Add zone", systemImage: "plus", action: addZone)
                                .buttonStyle(MacButtonStyle(colors))
                            Spacer()
                            Button { if let selection { remove(selection) } } label: { Image(systemName: "trash") }
                                .buttonStyle(MacButtonStyle(colors, .plain))
                                .accessibilityLabel("Delete selected zone").disabled(selection == nil)
                        }
                    }
                    .macPanel(colors, inset: 10)
                    .frame(width: 202)
                    if let selected = draft.first(where: { $0.id == selection }) {
                        ScrollView {
                            ZoneDetailEditor(zone: binding(for: selected), colors: colors)
                                .id(selected.id)
                        }
                    } else {
                        ContentUnavailableView("Select a zone", systemImage: "pianokeys")
                    }
                }.padding([.horizontal, .bottom], 14)
            }
        }
        .foregroundStyle(colors.primaryText)
        .background(colors.windowBackground)
        .macAppearance(colors)
        .frame(minWidth: 650, idealWidth: 780, minHeight: 440, idealHeight: 610)
    }

    private func binding(for zone: KeyboardZone) -> Binding<KeyboardZone> {
        Binding(get: { draft.first { $0.id == zone.id } ?? zone }, set: { edited in
            if let index = draft.firstIndex(where: { $0.id == zone.id }) { draft[index] = edited }
        })
    }

    private func addZone() {
        let added: KeyboardZone
        if draft.isEmpty {
            added = KeyboardZone(name: "Zone 1")
        } else if draft.count == 1, draft[0].lowNote < 60, draft[0].highNote >= 60 {
            draft[0].highNote = 59
            if draft[0].name == "Zone 1" { draft[0].name = "Lower" }
            added = KeyboardZone(name: "Upper", lowNote: 60, highNote: 127)
        } else {
            added = KeyboardZone(name: "Zone \(draft.count + 1)", lowNote: 60, highNote: 72)
        }
        draft.append(added)
        selection = added.id
    }

    private func remove(_ id: UUID) {
        draft.removeAll { $0.id == id }
        if selection == id { selection = draft.first?.id }
    }
}

private struct ZoneDetailEditor: View {
    @Binding var zone: KeyboardZone
    let colors: ThemeColors

    var body: some View {
        VStack(alignment: .leading, spacing: 15) {
            HStack(spacing: 14) {
                TextField("Zone name", text: $zone.name).macField(colors).panelFont(.headline)
                Toggle("Enabled", isOn: $zone.isEnabled)
            }
            Divider()
            HStack {
                notePicker("Low", $zone.lowNote)
                notePicker("High", $zone.highNote)
                Spacer()
                if zone.highNote >= zone.lowNote {
                    let count = zone.highNote - zone.lowNote + 1
                    Text(count == 1 ? "1 note" : "\(count) notes")
                        .monospacedDigit().foregroundStyle(colors.secondaryText)
                }
            }
            if zone.highNote < zone.lowNote {
                Text("The high note must be at or above the low note.").foregroundStyle(colors.error)
            }
            Divider()
            Stepper(value: $zone.transpose, in: -48...48) {
                HStack {
                    Text("Transpose")
                    Spacer()
                    Text("\(zone.transpose > 0 ? "+" : "")\(zone.transpose) semitones").monospacedDigit()
                }
            }
            HStack(spacing: 6) {
                ForEach([-12, -1, 0, 1, 12], id: \.self) { amount in
                    Button {
                        zone.transpose = amount == 0 ? 0 : zone.transpose + amount
                    } label: {
                        Text(amount == 0 ? "Reset" : "\(amount > 0 ? "+" : "")\(amount)")
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(MacButtonStyle(colors))
                    .disabled(amount != 0 && !(-48...48).contains(zone.transpose + amount))
                }
            }
            Divider()
            Picker("Velocity curve", selection: $zone.velocityCurve) {
                ForEach(VelocityCurve.allCases, id: \.self) { curve in Text(curve.rawValue).tag(curve) }
            }
            if zone.velocityCurve == .fixed {
                Stepper("Fixed velocity  \(zone.velocityFixed)", value: $zone.velocityFixed, in: 1...127)
            }
            VelocityCurveView(curve: zone.velocityCurve, fixed: zone.velocityFixed, colors: colors)
                .frame(height: 65)
            Text("Overlapping zones can play the same note more than once.")
                .foregroundStyle(colors.secondaryText)
        }.macPanel(colors)
    }

    private func notePicker(_ title: String, _ value: Binding<Int>) -> some View {
        Picker(title, selection: value) {
            ForEach(0..<128, id: \.self) { note in
                Text(KeyboardZone.noteName(for: note)).tag(note)
            }
        }.frame(maxWidth: 150)
    }
}

private struct KeyboardVisualization: View {
    let zones: [KeyboardZone]

    let colors: ThemeColors

    var body: some View {
        Canvas { context, size in
            let whites = (36...96).filter { [0, 2, 4, 5, 7, 9, 11].contains($0 % 12) }
            let width = size.width / CGFloat(whites.count)
            func key(_ note: Int, _ bounds: CGRect, black: Bool) {
                let shape = Path(roundedRect: bounds.insetBy(dx: 0.5, dy: 1), cornerRadius: ThemeStyle.radius(3))
                let zone = zones.firstIndex { $0.contains(note: note) }
                let base = zone.map { colors.zoneColors[$0 % colors.zoneColors.count] } ?? (black ? colors.keyDark : colors.keyLight)
                context.fill(shape, with: .color(base))
                if black {
                    context.fill(shape, with: .color(colors.keyDark.opacity(0.55)))
                } else {
                    context.fill(shape, with: .color(colors.keyLight.opacity(0.56)))
                    if note.isMultiple(of: 12) {
                        let label = Text(KeyboardZone.noteName(for: note))
                            .panelFont(.system(size: 10, weight: .bold)).foregroundStyle(colors.keyDark)
                        context.draw(label, at: CGPoint(x: bounds.midX, y: bounds.maxY - 13))
                    }
                }
            }
            for (offset, note) in whites.enumerated() {
                key(note, CGRect(x: CGFloat(offset) * width, y: 0, width: width, height: size.height), black: false)
            }
            for (offset, note) in whites.enumerated() where note < 96 && [0, 2, 5, 7, 9].contains(note % 12) {
                key(note + 1, CGRect(x: (CGFloat(offset) + 0.67) * width, y: 0,
                                     width: width * 0.66, height: size.height * 0.62), black: true)
            }
        }
        .background(colors.rail, in: RoundedRectangle(cornerRadius: ThemeStyle.radius(5)))
        .accessibilityLabel("Keyboard from C2 to C7")
        .accessibilityValue(zones.filter(\.isEnabled).map {
            "\($0.name), \(KeyboardZone.noteName(for: $0.lowNote)) through \(KeyboardZone.noteName(for: $0.highNote))"
        }.joined(separator: ". "))
    }
}

private struct VelocityCurveView: View {
    let curve: VelocityCurve
    let fixed: Int
    let colors: ThemeColors

    var body: some View {
        Canvas { context, size in
            var line = Path()
            for value in 0...127 {
                let input = CGFloat(value) / 127
                let output: CGFloat
                switch curve {
                case .linear: output = input
                case .soft: output = sqrt(input)
                case .hard: output = input * input
                case .fixed: output = CGFloat(fixed) / 127
                }
                let point = CGPoint(x: input * size.width, y: (1 - output) * size.height)
                if value == 0 { line.move(to: point) } else { line.addLine(to: point) }
            }
            context.stroke(line, with: .color(colors.accentInk), lineWidth: 2)
        }
        .padding(5)
        .background(colors.field, in: RoundedRectangle(cornerRadius: ThemeStyle.radius(6)))
        .accessibilityHidden(true)
    }
}

#Preview {
    ZoneEditorView(
        zones: .constant([
            KeyboardZone(name: "Lower", lowNote: 0, highNote: 59),
            KeyboardZone(name: "Upper", lowNote: 60, highNote: 127)
        ]),
        channelName: "Piano",
        onSave: {}
    )
}
