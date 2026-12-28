import SwiftUI
import KeyframeKit

struct StudioPart: View {
    let studio: StudioWorkspace
    let colors: ThemeColors
    let entry: StudioEntry
    let index: Int
    let compact: Bool
    @State private var targeted = false

    var body: some View {
        let song = entry.song
        let section = song.sections.flatMap { $0.indices.contains(index) ? $0[index] : nil }
        let active = studio.row == entry.id && studio.cue == index
        let layers = (song.elements ?? []).map { !song.usesSectionMix || (song.level($0.name, in: index) ?? 0) > 0 }
        let bars = section?.bars ?? section?.chords?.count
        let title = section?.name ?? "Full song"
        return Button {
            studio.select(entry.id)
            studio.selectCue(index)
        } label: {
            PartPad(number: index + 1, title: title,
                    detail: bars.flatMap { $0 > 0 ? "\($0) \($0 == 1 ? "bar" : "bars")" : nil },
                    states: (studio.isGuitar ? [true] : []) + layers, selected: active,
                    colors: colors, size: compact ? .compact : .board, live: active && studio.stage.listening)
                .overlay {
                    if targeted { RoundedRectangle(cornerRadius: ThemeStyle.radius(7)).strokeBorder(colors.primaryText, lineWidth: 2) }
                }
        }
        .buttonStyle(PadPressStyle()).accessibilityAddTraits(active ? .isSelected : [])
        .help("\(title) · Drop a sound here to add it to this part")
        .accessibilityIdentifier(studio.row == entry.id ? "studio.cue.\(index)" : "studio.part.\(entry.id).\(index)")
        .dropDestination(for: StudioSound.self, action: { items, _ in
            guard items.count == 1, items[0].makeLayer(on: studio.device, guitar: studio.isGuitar, mac: studio.stage.installed) != nil else { return false }
            studio.select(entry.id)
            return studio.drop(items, at: index)
        }, isTargeted: { targeted = $0 })
    }
}

struct StudioPads: View {
    let studio: StudioWorkspace
    let colors: ThemeColors
    let entry: StudioEntry
    let compact: Bool

    var body: some View {
        GeometryReader { box in
            let count = max(1, entry.song.sections?.count ?? 0)
            let spacing: CGFloat = compact ? 7 : 10
            let available = (box.size.width + spacing) / CGFloat(count) - spacing
            let width = max(compact ? 106 : 121, min(compact ? 225 : 246, available.rounded(.down)))
            ScrollViewReader { proxy in
                ScrollView(.horizontal) {
                    LazyHStack(spacing: spacing) {
                        ForEach(0..<count, id: \.self) { index in
                            StudioPart(studio: studio, colors: colors, entry: entry, index: index, compact: compact)
                                .frame(width: width, height: max(1, box.size.height - 6)).id(index)
                        }
                    }
                    .padding(.bottom, 5)
                }.scrollBounceBehavior(.basedOnSize)
                    .onChange(of: studio.cue, initial: true) { if studio.row == entry.id { proxy.scrollTo(studio.cue) } }
                    .onChange(of: studio.row) { if studio.row == entry.id { proxy.scrollTo(studio.cue) } }
                    .onChange(of: width) { if studio.row == entry.id { proxy.scrollTo(studio.cue) } }
            }
        }
    }
}

struct StudioRunSheet: View {
    let studio: StudioWorkspace
    let colors: ThemeColors
    let draft: StudioDraft

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                StudioCaption("Set order", colors)
                Text("\(draft.entries.count) songs · \(draft.cueCount) parts").foregroundStyle(colors.secondaryText)
                Spacer()
                StudioIcon("guitars", "Guitar setup", colors) { studio.inspectGuitar() }
                Button { studio.sheet = .library } label: { Label("Library", systemImage: "books.vertical") }
                    .buttonStyle(MacButtonStyle(colors)).disabled(studio.library.songs.isEmpty)
                Button { studio.sheet = .newSong } label: { Label("Song", systemImage: "plus") }
                    .buttonStyle(MacButtonStyle(colors))
                    .accessibilityLabel("Add song").accessibilityIdentifier("studio.addSong")
            }.padding(.horizontal, 20).frame(height: 48)
            Divider()
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(spacing: 0) {
                        ForEach(Array(draft.entries.enumerated()), id: \.element.id) { index, entry in
                            HStack(spacing: 13) {
                                song(entry, at: index)
                                StudioPads(studio: studio, colors: colors, entry: entry, compact: true)
                                    .frame(height: 91)
                            }.padding(.horizontal, 20).padding(.vertical, 7).id(entry.id)
                            if index + 1 < draft.entries.count {
                                transition(entry, to: draft.entries[index + 1])
                            }
                        }
                    }
                }.onChange(of: studio.row, initial: true) {
                    if let row = studio.row { proxy.scrollTo(row) }
                }
            }
        }
    }

    private func song(_ entry: StudioEntry, at index: Int) -> some View {
        let selected = studio.row == entry.id
        return HStack(spacing: 4) {
            Button { studio.select(entry.id) } label: {
                HStack(alignment: .top, spacing: 10) {
                    Text(String(format: "%02d", index + 1)).font(TEFonts.mono(12, weight: .medium))
                        .foregroundStyle(selected ? colors.accentInk : colors.secondaryText).padding(.top, 3)
                    VStack(alignment: .leading, spacing: 6) {
                        Text(entry.title).font(TEFonts.display(18)).lineLimit(2)
                        Text([entry.soundingKey?.name, entry.tempo.map { "\($0.formatted()) BPM" }, entry.song.timeSignature]
                            .compactMap { $0 }.joined(separator: " · ")).font(TEFonts.mono(11)).foregroundStyle(colors.secondaryText)
                    }
                    Spacer(minLength: 0)
                }.padding(.leading, 10).frame(maxWidth: .infinity, minHeight: 70).contentShape(Rectangle())
            }
            .buttonStyle(.plain).accessibilityIdentifier("studio.row.\(index)")
            .accessibilityAddTraits(selected ? .isSelected : [])
            Menu {
                Button("Song details…") { studio.select(entry.id); studio.sheet = .song }
                Button("Move up") { studio.move(IndexSet(integer: index), to: index - 1) }.disabled(index == 0)
                Button("Move down") { studio.move(IndexSet(integer: index), to: index + 2) }
                    .disabled(index + 1 == draft.entries.count)
                Divider()
                Button("Remove song", role: .destructive) { studio.select(entry.id); studio.removeSong() }
            } label: { Image(systemName: "ellipsis").frame(width: 22, height: 26) }
                .menuStyle(.borderlessButton).fixedSize().padding(.trailing, 6)
                .accessibilityLabel("Song actions for " + entry.title)
        }.frame(width: studio.inspectorVisible ? 187 : 237)
            .background(selected ? colors.controlBackground : .clear, in: .rect(cornerRadius: ThemeStyle.radius(7)))
            .overlay(alignment: .leading) { if selected { Capsule().fill(colors.accentInk).frame(width: 3, height: 38) } }
    }

    private func transition(_ before: StudioEntry, to after: StudioEntry) -> some View {
        let keys = (before.soundingKey?.name ?? "—") + " → " + (after.soundingKey?.name ?? "—")
        let bpm = after.tempo.map { (before.tempo?.formatted() ?? "—") + " → " + $0.formatted() + " BPM" } ?? "Hold tempo"
        return HStack(spacing: 14) {
            Rectangle().fill(colors.border).frame(width: 20, height: 1)
            Image(systemName: "arrow.down")
            Text(keys)
            Text(bpm)
            Rectangle().fill(colors.border).frame(height: 1)
        }.font(TEFonts.mono(11, weight: .medium)).foregroundStyle(colors.secondaryText).padding(.leading, 19)
    }
}

struct StudioUpNext: View {
    let studio: StudioWorkspace
    let colors: ThemeColors

    var body: some View {
        let stage = studio.stage
        if let next = stage.next, let current = stage.current {
            let sameSong = current.id.row == next.id.row
            let changes = current.layers.filter { layer in
                (layer.level > 0) != next.audible.contains { $0.id == layer.id }
            }
            Button { stage.select(next) } label: {
                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        StudioCaption(sameSong ? "Next" : "Next song", colors)
                        Spacer()
                        Image(systemName: "arrow.right").foregroundStyle(colors.accentInk)
                    }
                    Text(sameSong ? next.name : next.title).font(TEFonts.legend(24)).lineLimit(1)
                    if sameSong && !changes.isEmpty {
                        ForEach(changes.prefix(2)) { layer in
                            HStack {
                                Text(layer.id).lineLimit(1)
                                Spacer()
                                Text(layer.level > 0 ? "OUT" : "IN").font(TEFonts.mono(10))
                            }.foregroundStyle(colors.secondaryText)
                        }
                        if changes.count > 2 { Text("+\(changes.count - 2) more").font(.caption) }
                    } else {
                        Text([sameSong ? nil : next.name, next.key?.name, "\(next.bpm) BPM"]
                            .compactMap { $0 }.joined(separator: " · ")).lineLimit(1).foregroundStyle(colors.secondaryText)
                    }
                }.padding(16).contentShape(Rectangle())
            }.buttonStyle(.plain).accessibilityIdentifier("studio.upNext")
        } else if stage.current != nil {
            StudioCaption("End of set", colors).frame(maxWidth: .infinity, alignment: .leading).padding(16)
        }
    }
}

/// Same cap and keyboard increments as the vertical mixer. The cap stays
/// inside the hit region at both ends and the ticks keep zero easy to find.
struct StudioLevelFader: View {
    @Binding var value: Double
    let label: String
    let colors: ThemeColors

    var body: some View {
        GeometryReader { box in
            let span = max(1, box.size.width - 14)
            let x = min(1, max(0, value)) * span
            ZStack(alignment: .leading) {
                Canvas { context, size in
                    for i in 0...10 {
                        let mark = CGRect(x: 7 + span * CGFloat(i) / 10, y: size.height / 2 + 6,
                                          width: 1, height: i.isMultiple(of: 5) ? 4 : 2)
                        context.fill(Path(mark), with: .color(colors.primaryText.opacity(0.32)))
                    }
                }
                Capsule().fill(colors.primaryText.opacity(0.17)).frame(width: span, height: 4)
                    .overlay(alignment: .leading) {
                        Capsule().fill(colors.isDarkMode ? colors.railFill : colors.accentInk).frame(width: x)
                    }.offset(x: 7)
                FaderCap(colors: colors)
                    .frame(width: 23, height: 13).rotationEffect(.degrees(90)).frame(width: 14, height: 24)
                    .shadow(color: colors.shadow, radius: 1, y: 2)
                    .offset(x: x)
            }
            .contentShape(Rectangle())
            .gesture(DragGesture(minimumDistance: 0).onChanged { event in
                value = max(0, min(1, (event.location.x - 7) / span))
            })
        }
        .frame(height: 36)
        .focusable()
        .onKeyPress(.leftArrow) { step(-0.01) }
        .onKeyPress(.rightArrow) { step(0.01) }
        .accessibilityRepresentation {
            Slider(value: $value, in: 0...1) { Text(label) }
                .accessibilityValue(value.formatted(.percent.precision(.fractionLength(0))))
                .accessibilityAdjustableAction { direction in
                    _ = step(direction == .increment ? 0.01 : -0.01)
                }
        }
    }

    private func step(_ amount: Double) -> KeyPress.Result {
        DispatchQueue.main.async { value = max(0, min(1, value + amount)) }
        return .handled
    }
}
