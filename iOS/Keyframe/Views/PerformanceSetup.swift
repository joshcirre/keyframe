import SwiftUI
import UniformTypeIdentifiers

/// A view over the existing pedal order. Only adjacent parts can be in one row.
/// The flat indices are also the preset numbers shown on stage and to VoiceOver.
struct SetupOrder {
    struct Row: Identifiable, Equatable {
        let id: UUID
        let title: String
        let indices: Range<Int>

        // Use a separate identity from the first pad in the horizontal scroller.
        var scrollID: String { "song-" + id.uuidString }
    }

    let rows: [Row]
    let focused: Int?
    let row: Int?

    init(songs: [PerformanceSong], focusedID: UUID?, activeID: UUID?) {
        var rows: [Row] = []
        var start = 0
        while start < songs.count {
            let first = songs[start]
            let name = first.songName?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            var end = start + 1
            while end < songs.count, songs[end].chart?.occurrence == first.chart?.occurrence,
                  (songs[end].songName?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "") == name {
                end += 1
            }
            let fallback = end - start == 1 ? first.name : "Presets"
            rows.append(Row(id: first.id, title: name.isEmpty ? fallback : name, indices: start..<end))
            start = end
        }
        self.rows = rows
        let selected = songs.firstIndex { $0.id == focusedID } ?? songs.firstIndex { $0.id == activeID } ?? songs.indices.first
        focused = selected
        row = selected.flatMap { index in rows.firstIndex { $0.indices.contains(index) } }
    }
}

extension PerformanceSong {
    func mixValue(for id: UUID) -> MixValue {
        guard let state = channelStates.first(where: { $0.channelId == id }) else { return .unchanged }
        if state.muted == true { return .off }
        if let level = state.volume { return .level(Double(level)) }
        return .unchanged
    }

    var setupName: String {
        guard let title = songName, !title.isEmpty, title != name else { return name }
        return "\(name) in \(title)"
    }

    var partDetail: String? {
        if let bars = chart?.bars ?? chart?.chords.count, bars > 0 { return "\(bars) \(bars == 1 ? "bar" : "bars")" }
        return bpm.map { "\($0) BPM" }
    }

    /// Preserve input, pan and insert bypass fields when only a level is edited.
    mutating func setMixState(_ state: ChannelPresetState?, for id: UUID) {
        if let state {
            guard state.channelId == id else { return }
            if let index = channelStates.firstIndex(where: { $0.channelId == id }) {
                channelStates[index] = state
            } else { channelStates.append(state) }
        } else { channelStates.removeAll { $0.channelId == id } }
    }
}

struct PerformanceSetup<Summary: View, Tools: View>: View {
    let store: SessionStore
    let coordinator: PerformanceCoordinator
    let audio: AudioEngine
    @Binding var layout: SetupLayout
    @Binding var editing: PerformanceSong?
    @Binding var newPreset: Bool
    @Binding var channel: ChannelConfiguration?
    @ViewBuilder let summary: () -> Summary
    @ViewBuilder let channelTools: (_ compact: Bool) -> Tools

    @State private var browsing: UUID?
    @State private var reordering = false
    @State private var dragging: UUID?
    @State private var mixTarget: MixTarget?
    @State private var position = ScrollPosition(edge: .top)
    @State private var mixPosition = ScrollPosition(edge: .top)
    @State private var lastPart: [UUID: UUID] = [:]

    private var colors: ThemeColors { .setup }
    private var session: Session { store.currentSession }
    private var songs: [PerformanceSong] { session.songs }
    private var activeID: UUID? { session.activeSongId }
    private var order: SetupOrder { SetupOrder(songs: songs, focusedID: browsing, activeID: activeID) }
    private var liveID: UUID? {
        guard let song = session.activeSong, !song.needsRecall(after: coordinator.lastRecalledSong) else { return nil }
        return song.id
    }

    var body: some View {
        let index = order
        GeometryReader { proxy in
            let size = proxy.size
            let fold = StageDivision(proxy)
            if let fold {
                let panels = fold.stacked ? AnyLayout(VStackLayout(spacing: fold.gap)) : AnyLayout(HStackLayout(spacing: fold.gap))
                panels {
                    primary(index, size: fold.stacked ? CGSize(width: size.width, height: fold.start) : CGSize(width: fold.start, height: size.height), split: true)
                        .frame(width: fold.stacked ? nil : fold.start, height: fold.stacked ? fold.start : nil)
                    secondary(index)
                        .frame(width: fold.stacked ? nil : fold.end, height: fold.stacked ? fold.end : nil)
                }
            } else if size.width >= 620 && size.height < 425 {
                HStack(spacing: 0) {
                    primary(index, size: CGSize(width: size.width * 0.55, height: size.height), split: true)
                        .frame(width: size.width * 0.55)
                    Divider()
                    secondary(index)
                }
            } else if size.width >= 815, layout != .runSheet, !reordering, !index.rows.isEmpty {
                let width = min(276, max(218, size.width * 0.24))
                HStack(spacing: 0) {
                    orderRail(index).frame(width: width)
                    Divider()
                    primary(index, size: CGSize(width: size.width - width - 1, height: size.height), rail: true)
                }
            } else {
                primary(index, size: size)
            }
        }
        .foregroundStyle(colors.primaryText)
        .scrollBounceBehavior(.basedOnSize)
        .sheet(item: $mixTarget) { target in
            SetupMixEditor(store: store, target: target)
                .presentationDetents([.medium, .large])
        }
        .onChange(of: session.id) {
            browsing = nil
            lastPart = [:]
            dragging = nil
            reordering = false
            mixTarget = nil
            position.scrollTo(edge: .top)
            mixPosition.scrollTo(edge: .top)
        }
        .onChange(of: activeID) { browsing = nil }
        .onChange(of: songs.count) { before, after in
            if after > before {
                browsing = songs.last?.id
                position.scrollTo(edge: layout == .runSheet || reordering ? .bottom : .top)
            }
            if after < 2 { reordering = false }
            if !songs.contains(where: { $0.id == browsing }) { browsing = nil }
        }
        .onChange(of: layout) {
            reordering = false
            dragging = nil
            if layout != .runSheet { position.scrollTo(edge: .top) }
        }
    }

    private func primary(_ index: SetupOrder, size: CGSize, split: Bool = false, rail: Bool = false) -> some View {
        let margin: CGFloat = size.width < 560 ? 12 : 19
        let width = max(1, size.width - margin * 2)
        // In a shallow, wide panel one header leaves room for a dry guitar
        // and four accompaniment channels without shrinking touch targets.
        let shortPanel = size.height < 620 && width >= 540
        let focusedRow = layout == .runSheet && !reordering ? index.row.map { index.rows[$0].scrollID } : nil
        return ScrollView {
            VStack(alignment: .leading, spacing: shortPanel ? 6 : 10) {
                if reordering {
                    controls("Preset order")
                    reorderGrid
                } else if let current = index.focused, let row = index.row {
                    let group = index.rows[row]
                    if layout == .runSheet {
                        controls("Set order")
                        runSheet(index, width: width)
                    } else {
                        header(index, at: row, current: current, menu: !rail, inlineActions: shortPanel)
                        if !shortPanel { controls("Parts · \(group.indices.count)") }
                        if layout == .grid {
                            levelGrid(group, current: current, width: width)
                        } else {
                            pads(group, current: current, width: width, compact: false, shortPanel: shortPanel)
                        }
                    }
                    chart(songs[current])
                } else {
                    controls("Presets")
                    Text("Save a key, tempo and mix for a song or part with New.")
                        .panelFont(.subheadline).foregroundStyle(colors.secondaryText)
                }
                if !split && !reordering {
                    mix(index, compact: width < 490, inlineTools: width >= 680, shortPanel: shortPanel)
                    summary()
                }
            }.padding(.horizontal, margin).padding(.vertical, shortPanel ? 7 : 12)
        }
        .scrollPosition($position)
        .onChange(of: reordering) {
            if reordering || layout != .runSheet { position.scrollTo(edge: .top) }
        }
        .onChange(of: focusedRow, initial: true) {
            if let focusedRow {
                if index.row == 0 { position.scrollTo(edge: .top) }
                else { position.scrollTo(id: focusedRow) }
            }
        }
        .onChange(of: audio.channelStrips.count) { old, count in
            if count > old && !split, let last = audio.channelStrips.last {
                position.scrollTo(id: last.id, anchor: .bottom)
            }
        }
    }

    private func secondary(_ index: SetupOrder) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                mix(index, compact: true)
                summary()
            }.padding(12)
        }
        .scrollPosition($mixPosition)
        .onChange(of: audio.channelStrips.count) { old, count in
            if count > old, let last = audio.channelStrips.last { mixPosition.scrollTo(id: last.id, anchor: .bottom) }
        }
        .background(colors.sectionBackground)
    }

    private func controls(_ title: String) -> some View {
        HStack(spacing: 8) {
            Text(title.uppercased()).font(TEFonts.mono(12, weight: .semibold)).tracking(0.7)
                .foregroundStyle(colors.secondaryText).lineLimit(1).minimumScaleFactor(0.75).accessibilityAddTraits(.isHeader)
            Spacer(minLength: 2)
            presetActions
        }.dynamicTypeSize(...DynamicTypeSize.xLarge)
    }

    @ViewBuilder private var presetActions: some View {
        if songs.count > 1 {
            Button(reordering ? "Done" : "Reorder") { reordering.toggle(); dragging = nil }
                .buttonStyle(PanelButtonStyle(reordering ? .lit : .quiet))
                .accessibilityIdentifier("edit.reorder")
        }
        Button { newPreset = true } label: { Label("New", systemImage: "plus") }
            .buttonStyle(PanelButtonStyle(.secondary))
            .accessibilityLabel("New preset").accessibilityIdentifier("edit.new")
    }

    private func choose(_ row: SetupOrder.Row) {
        let preferred = lastPart[row.id] ?? activeID
        let index = row.indices.first(where: { songs[$0].id == preferred }) ?? row.indices.lowerBound
        browsing = songs[index].id
        if layout != .runSheet { position.scrollTo(edge: .top) }
    }

    private func orderRail(_ index: SetupOrder) -> some View {
        VStack(spacing: 0) {
            Text("SET ORDER").font(TEFonts.mono(12, weight: .semibold)).tracking(0.7)
                .foregroundStyle(colors.secondaryText).frame(maxWidth: .infinity, alignment: .leading)
                .padding(17).accessibilityAddTraits(.isHeader)
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(spacing: 5) {
                        ForEach(Array(index.rows.enumerated()), id: \.element.id) { number, row in
                            rowButton(row, number: number, selected: index.row == number).id(row.id)
                        }
                    }.padding(.horizontal, 9)
                }.onChange(of: index.row, initial: true) {
                    if let row = index.row { proxy.scrollTo(index.rows[row].id) }
                }
            }
            if let current = index.focused, songs.indices.contains(current + 1) {
                let next = songs[current + 1]
                Divider()
                Button {
                    browsing = next.id
                    position.scrollTo(edge: .top)
                } label: {
                    VStack(alignment: .leading, spacing: 4) {
                        HStack { PanelTitle("Next"); Spacer(); Image(systemName: "arrow.right").foregroundStyle(colors.accentInk) }
                        Text(next.name).font(TEFonts.legend(25)).lineLimit(1)
                        if let songName = next.songName, songName != songs[current].songName {
                            Text(songName).panelFont(.caption).foregroundStyle(colors.secondaryText).lineLimit(1)
                        }
                    }.padding(16).contentShape(Rectangle())
                }.buttonStyle(PressFeedback()).accessibilityLabel("Browse \(next.setupName)")
                    .accessibilityIdentifier("setup.next")
            }
        }.background(colors.sectionBackground)
    }

    private func rowButton(_ row: SetupOrder.Row, number: Int, selected: Bool) -> some View {
        let song = songs[row.indices.lowerBound]
        return Button { choose(row) } label: {
            HStack(alignment: .top, spacing: 9) {
                Text(String(format: "%02d", number + 1)).font(TEFonts.mono(12, weight: .semibold))
                    .foregroundStyle(selected ? colors.accentInk : colors.secondaryText).padding(.top, 3)
                VStack(alignment: .leading, spacing: 4) {
                    Text(row.title).panelFont(.headline).lineLimit(2)
                    Text([song.musicalKey, song.bpm.map { "\($0) BPM" }, "\(row.indices.count) \(row.indices.count == 1 ? "part" : "parts")"]
                        .compactMap { $0 }.joined(separator: " · "))
                        .panelFont(.caption).foregroundStyle(colors.secondaryText).lineLimit(1)
                }
                Spacer(minLength: 0)
            }.padding(.horizontal, 12).padding(.vertical, 11)
                .frame(maxWidth: .infinity, minHeight: 64, alignment: .leading)
                .background(selected ? colors.controlBackground : .clear, in: .rect(cornerRadius: ThemeStyle.radius(7)))
                .overlay(alignment: .leading) { if selected { Capsule().fill(colors.accentInk).frame(width: 3, height: 30) } }
                .contentShape(Rectangle())
        }
        .buttonStyle(PressFeedback())
        .accessibilityIdentifier("setup.song.\(number + 1)")
        .accessibilityHint("Browse parts without playing")
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    private func header(_ index: SetupOrder, at row: Int, current: Int, menu: Bool, inlineActions: Bool) -> some View {
        let group = index.rows[row]
        let song = songs[current]
        return HStack(spacing: 9) {
            if menu && index.rows.count > 1 {
                Menu {
                    ForEach(Array(index.rows.enumerated()), id: \.element.id) { offset, item in
                        Button {
                            choose(item)
                        } label: {
                            let text = String(format: "%02d  ", offset + 1) + item.title
                            if offset == row { Label(text, systemImage: "checkmark") } else { Text(text) }
                        }
                    }
                } label: {
                    HStack(spacing: 5) {
                        Text(group.title).font(TEFonts.legend(29)).lineLimit(2).minimumScaleFactor(0.74)
                        Image(systemName: "chevron.down").font(.caption.bold()).foregroundStyle(colors.accentInk)
                    }.frame(minHeight: 44).contentShape(Rectangle())
                }.buttonStyle(.plain).accessibilityLabel("Browse songs, \(group.title)")
                    .accessibilityIdentifier("setup.songs")
            } else {
                Text(group.title).font(TEFonts.legend(33)).lineLimit(2).minimumScaleFactor(0.7)
                    .accessibilityAddTraits(.isHeader)
            }
            Spacer(minLength: 0)
            Button { editing = song } label: {
                HStack(spacing: 9) {
                    metric("Key", song.musicalKey)
                    Divider().frame(height: 28)
                    metric("BPM", song.bpm.map(String.init) ?? "—")
                    if let meter = song.chart?.meter {
                        Divider().frame(height: 28)
                        metric("Time", meter)
                    }
                }
                .fixedSize(horizontal: true, vertical: false).frame(minHeight: 44).contentShape(Rectangle())
            }
            .buttonStyle(PressFeedback()).accessibilityLabel("Edit \(song.setupName), \(song.spokenKey)")
            .accessibilityIdentifier("setup.details")
            if inlineActions {
                HStack(spacing: 8) { presetActions }
                    .dynamicTypeSize(...DynamicTypeSize.xLarge)
                    .fixedSize(horizontal: true, vertical: false)
            }
        }
    }

    private func metric(_ label: String, _ value: String) -> some View {
        VStack(spacing: 3) {
            Text(value).font(TEFonts.mono(17, weight: .bold))
            Text(label.uppercased()).font(TEFonts.mono(10, weight: .medium)).foregroundStyle(colors.secondaryText)
        }.lineLimit(1)
    }

    @ViewBuilder private func chart(_ song: PerformanceSong) -> some View {
        let symbols = song.chart?.symbols(in: song.rootNote) ?? []
        let fade = song.bloom?.fadeSeconds ?? song.chart?.fade
        if !symbols.isEmpty || song.transposeEnabled || song.triggerNote != nil || (fade ?? 0) > 0 {
            HStack(spacing: 8) {
                if !symbols.isEmpty {
                    ScrollView(.horizontal) {
                        Text(symbols.joined(separator: "   |   ")).font(TEFonts.display(17, weight: .semibold))
                            .accessibilityLabel(symbols.joined(separator: ", "))
                    }
                } else if song.transposeEnabled {
                    Text("Play \(song.playedKey) → \(song.musicalKey)").panelFont(.subheadline.weight(.medium))
                }
                Spacer(minLength: 0)
                if let trigger = song.triggerNote {
                    Label("Note \(trigger)", systemImage: "pianokeys").panelFont(.footnote)
                }
                if let fade, fade > 0 {
                    Label("\(fade.formatted()) s", systemImage: "arrow.triangle.swap").panelFont(.footnote)
                }
            }.foregroundStyle(colors.secondaryText)
        }
    }

    private func pads(_ group: SetupOrder.Row, current: Int, width: CGFloat, compact: Bool,
                      shortPanel: Bool = false) -> some View {
        let available = max(1, width)
        let count = group.indices.count
        let target: CGFloat = compact ? 101 : (width < 390 ? 99 : 117)
        let columns = max(1, min(count, Int((available + 8) / (target + 8))))
        // Leave the leading edge of the next pad in view when the row overflows.
        let visible = CGFloat(columns) + (count > columns ? 0.25 : 0)
        let padWidth = min(compact ? 171 : 225, floor((available + 8) / visible - 8))
        return ScrollViewReader { proxy in
            ScrollView(.horizontal) {
                LazyHStack(spacing: 8) {
                    ForEach(group.indices, id: \.self) { offset in
                        part(offset, current: current, group: group, compact: compact)
                            .frame(width: max(88, padWidth)).id(songs[offset].id)
                    }
                }.padding(.bottom, 4)
            }
            .frame(height: compact ? 98 : (shortPanel ? 112 : width < 470 ? 120 : 132))
            .onChange(of: current, initial: true) {
                if group.indices.contains(current) { proxy.scrollTo(songs[current].id) }
            }
            .onChange(of: width) {
                if group.indices.contains(current) { proxy.scrollTo(songs[current].id) }
            }
        }
    }

    private func part(_ offset: Int, current: Int, group: SetupOrder.Row, compact: Bool) -> some View {
        let song = songs[offset]
        let isLive = liveID == song.id
        let pending = activeID == song.id && !isLive
        let selected = offset == current
        let states = session.channels.map { channel in
            let state = song.channelStates.first { $0.channelId == channel.id }
            return !(state?.muted ?? channel.isMuted) && (state?.volume ?? channel.volume) > 0
        }
        let key = coordinator.isFreeModeEnabled && isLive
            ? "Free key \(NoteName(rawValue: coordinator.freeModeRootNote)?.spokenName ?? song.spokenKey)"
            : song.spokenKey
        return ZStack(alignment: .topTrailing) {
            Button {
                UIImpactFeedbackGenerator(style: .medium).impactOccurred()
                lastPart[group.id] = song.id
                browsing = nil
                coordinator.activateSong(song)
            } label: {
                PartPad(number: offset + 1, title: song.name, detail: song.partDetail,
                        states: states, selected: isLive, colors: colors, size: compact ? .compact : .board,
                        live: isLive, editable: true)
                    .overlay {
                        if selected && !isLive {
                            RoundedRectangle(cornerRadius: ThemeStyle.radius(7))
                                .strokeBorder(colors.accentInk, lineWidth: 2)
                        }
                    }
                    .overlay(alignment: .topLeading) {
                        if isLive || pending {
                            Image(systemName: isLive ? "speaker.wave.2.fill" : "arrow.clockwise")
                                .font(.system(size: compact ? 10 : 12, weight: .bold))
                                .foregroundStyle(isLive ? colors.padText : colors.accentInk)
                                .padding(.top, compact ? 9 : 12)
                                .padding(.leading, offset >= 999 ? 48 : offset >= 99 ? 40 : 33)
                        }
                    }
            }
            .buttonStyle(PadPressStyle())
            .accessibilityLabel([song.songName, song.name, key, song.bpm.map { "\($0) BPM" }]
                .compactMap { $0 }.joined(separator: ", "))
            .accessibilityValue(pending ? "Tap to apply" : "")
            .accessibilityAddTraits(isLive ? .isSelected : [])
            .accessibilityIdentifier("preset.\(offset + 1)")
            .highPriorityGesture(LongPressGesture(minimumDuration: 0.5).onEnded { _ in
                UIImpactFeedbackGenerator(style: .heavy).impactOccurred()
                editing = song
            })
            Button { editing = song } label: {
                Image(systemName: "pencil").font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(isLive ? colors.padText : colors.secondaryText)
                    .frame(width: 44, height: 44).contentShape(Rectangle())
            }
            .buttonStyle(PressFeedback())
            .accessibilityLabel("Edit \(song.setupName)")
            .accessibilityIdentifier("preset.\(offset + 1).edit")
        }
    }

    private func runSheet(_ index: SetupOrder, width: CGFloat) -> some View {
        let wide = width >= 690
        let columns = wide ? AnyLayout(HStackLayout(spacing: 14)) : AnyLayout(VStackLayout(alignment: .leading, spacing: 4))
        return LazyVStack(alignment: .leading, spacing: 9) {
            ForEach(Array(index.rows.enumerated()), id: \.element.id) { number, row in
                columns {
                    rowButton(row, number: number, selected: index.row == number)
                        .frame(width: wide ? 212 : nil)
                    pads(row, current: index.focused ?? -1, width: wide ? width - 226 : width, compact: true)
                }.id(row.scrollID)
                if row.indices.upperBound < songs.count {
                    let from = songs[row.indices.upperBound - 1]
                    let to = songs[row.indices.upperBound]
                    HStack(spacing: 10) {
                        Image(systemName: "arrow.down")
                        Text("\(from.musicalKey) → \(to.musicalKey)")
                        if let tempo = to.bpm {
                            Text("\(from.bpm.map(String.init) ?? "—") → \(tempo) BPM")
                        } else { Text("Hold tempo") }
                        Rectangle().fill(colors.border).frame(height: 1)
                    }.font(TEFonts.mono(12, weight: .medium)).foregroundStyle(colors.secondaryText)
                }
            }
        }
    }

    private func levelGrid(_ group: SetupOrder.Row, current: Int, width: CGFloat) -> some View {
        let first = max(98, min(177, width * (width >= 540 ? 0.265 : 0.3)))
        let room = width - first - 8
        let visible = max(1, min(group.indices.count, Int((room + 8) / 108)))
        let columns = CGFloat(visible) + (group.indices.count > visible ? 0.25 : 0)
        let cell = min(184, max(88, floor((room + 8) / columns - 8)))
        return HStack(alignment: .top, spacing: 8) {
            VStack(spacing: 7) {
                PanelTitle("Channels").frame(maxWidth: .infinity, minHeight: 93, alignment: .bottomLeading)
                ForEach(session.channels) { item in
                    Button { channel = item } label: {
                        Text(item.name).panelFont(.subheadline.weight(.semibold)).lineLimit(2)
                            .frame(maxWidth: .infinity, minHeight: 44, maxHeight: 44, alignment: .leading)
                            .contentShape(Rectangle())
                    }.buttonStyle(PressFeedback()).accessibilityLabel("Edit \(item.name)")
                }
            }.frame(width: first)
            ScrollViewReader { scroll in
                ScrollView(.horizontal) {
                    LazyHStack(alignment: .top, spacing: 8) {
                        ForEach(group.indices, id: \.self) { offset in
                            let song = songs[offset]
                            VStack(spacing: 7) {
                                part(offset, current: current, group: group, compact: true).frame(height: 93)
                                ForEach(Array(session.channels.enumerated()), id: \.element.id) { number, item in
                                    let value = song.mixValue(for: item.id)
                                    Button {
                                        browsing = song.id
                                        lastPart[group.id] = song.id
                                        mixTarget = MixTarget(song: song, channel: item, number: number + 1)
                                    } label: {
                                        MixCell(value: value, selected: offset == current, colors: colors)
                                    }
                                    .buttonStyle(PressFeedback())
                                    .accessibilityLabel("\(song.setupName), \(item.name)")
                                    .accessibilityValue(value.spoken)
                                    .accessibilityIdentifier("setup.cell.\(offset + 1).\(number + 1)")
                                }
                            }.frame(width: cell).id(song.id)
                        }
                    }.padding(.bottom, 4)
                }
                .onChange(of: current, initial: true) { scroll.scrollTo(songs[current].id) }
                .onChange(of: width) { scroll.scrollTo(songs[current].id) }
            }
        }
    }

    private func mix(_ index: SetupOrder, compact: Bool, inlineTools: Bool = false,
                     shortPanel: Bool = false) -> some View {
        let current = index.focused.map { songs[$0] }
        return VStack(alignment: .leading, spacing: shortPanel ? 4 : 6) {
            Divider()
            HStack(spacing: compact ? 7 : 12) {
                if let current {
                    HStack(spacing: 6) {
                        PanelTitle(current.bloom == nil ? "Mix" : "Bloom").fixedSize()
                        Text("/").foregroundStyle(colors.secondaryText)
                        Text(current.name).panelFont(.headline).lineLimit(1)
                    }
                    Spacer(minLength: 0)
                    if liveID != current.id {
                        Button {
                            browsing = nil
                            coordinator.activateSong(current)
                        } label: {
                            Label(activeID == current.id ? "Apply" : "Recall", systemImage: "play.fill")
                        }
                        .buttonStyle(PanelButtonStyle(.secondary))
                        .accessibilityIdentifier("setup.recall")
                        .fixedSize()
                    } else {
                        Label("Live", systemImage: "speaker.wave.2.fill")
                            .panelFont(.caption.weight(.semibold)).foregroundStyle(colors.accentInk)
                            .fixedSize()
                    }
                } else {
                    PanelTitle("Channels")
                    Spacer(minLength: 0)
                }
                channelTools(!inlineTools).fixedSize()
            }
            .dynamicTypeSize(...DynamicTypeSize.xLarge)
            .frame(minHeight: 44)
            if !audio.channelStrips.isEmpty {
                Divider()
                ForEach(Array(audio.channelStrips.enumerated()), id: \.element.id) { number, strip in
                    if let item = session.channels.first(where: { $0.id == strip.id }) {
                        SetupLayer(strip: strip, config: item, number: number + 1, song: current,
                                   compact: compact, openChannel: { channel = item },
                                   openLevel: {
                            if let current { mixTarget = MixTarget(song: current, channel: item, number: number + 1) }
                        }, setVolume: { value in
                            guard let current, var latest = songs.first(where: { $0.id == current.id }),
                                  let position = latest.channelStates.firstIndex(where: { $0.channelId == item.id }),
                                  latest.channelStates[position].volume != nil else { return }
                            latest.channelStates[position].volume = value
                            store.updateSong(latest)
                        }).id(strip.id)
                        Divider()
                    }
                }
                if let current, session.channels.contains(where: { current.mixValue(for: $0.id) == .unchanged }) {
                    Text("— keeps the live level. Tap a value to edit what this part recalls.")
                        .panelFont(.footnote).foregroundStyle(colors.secondaryText)
                }
            }
        }
    }

    private var reorderGrid: some View {
        let titles = PresetTitles(songs.lazy.map(\.songName))
        return VStack(alignment: .leading, spacing: 10) {
            Text("Drag a preset to move it.").panelFont(.subheadline).foregroundStyle(colors.secondaryText)
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 140), spacing: 10)], spacing: 10) {
                ForEach(Array(songs.enumerated()), id: \.element.id) { index, song in
                    PresetPad(number: index + 1, title: titles.heading(song.name, in: song.songName),
                              key: song.musicalKey, bpm: song.bpm, playedKey: song.transposeEnabled ? song.playedKey : nil,
                              isActive: song.id == liveID, editing: true, reordering: true)
                        .frame(height: 132).contentShape(Rectangle())
                        .onDrag {
                            dragging = song.id
                            return NSItemProvider(object: song.id.uuidString as NSString)
                        }
                        .onDrop(of: [.text], delegate: SongDropDelegate(song: song, songs: songs, draggingSongId: $dragging,
                            isReorderMode: reordering, onMoveSong: { store.moveSong(from: $0, to: $1) }))
                        .accessibilityElement(children: .combine)
                        .accessibilityIdentifier("reorder.\(index + 1)")
                        .accessibilityLabel("Move \(song.setupName)")
                        .accessibilityValue("Position \(index + 1) of \(songs.count)")
                        .accessibilityAdjustableAction { direction in
                            let target = index + (direction == .increment ? 1 : -1)
                            if songs.indices.contains(target) { store.moveSong(from: index, to: target) }
                        }
                }
            }
        }
    }
}

private struct SetupLayer: View {
    let strip: ChannelStrip
    let config: ChannelConfiguration
    let number: Int
    let song: PerformanceSong?
    let compact: Bool
    let openChannel: () -> Void
    let openLevel: () -> Void
    let setVolume: (Float) -> Void

    private var colors: ThemeColors { .setup }
    private var notice: ChannelConfiguration.InputNotice? { config.inputNotice(audio: .shared, midi: .shared) }
    private var lane: BloomScene.Lane? { song?.bloom?.lanes.first { $0.channelID == config.id } }
    private var detail: String {
        if let notice, notice.isWarning { return notice.rawValue }
        if !strip.failedSlots.isEmpty { return "Plug-in unavailable" }
        if let lane { return "\(lane.part.rawValue.capitalized) · \(lane.style.rawValue.capitalized)" }
        if let notice { return notice.rawValue }
        if config.kind == .audioInput { return config.audioInputDisplayName ?? "Audio input" }
        return config.instrument?.name ?? "Choose instrument"
    }
    private var value: MixValue { song?.mixValue(for: config.id) ?? .unchanged }

    var body: some View {
        HStack(spacing: compact ? 6 : 10) {
            Button(action: openChannel) {
                HStack(spacing: compact ? 6 : 9) {
                    if let lane {
                        LayerGlyph(role: lane.part.rawValue)
                            .stroke(style: .init(lineWidth: 1.7, lineCap: .round, lineJoin: .round))
                            .frame(width: compact ? 22 : 30, height: 18)
                    } else {
                        Image(systemName: config.kind == .audioInput ? "waveform" : "pianokeys")
                            .frame(width: compact ? 21 : 27).foregroundStyle(config.kind == .audioInput ? colors.input : colors.accentInk)
                    }
                    VStack(alignment: .leading, spacing: 3) {
                        Text(config.name).panelFont(compact ? .subheadline.bold() : .headline).lineLimit(compact ? 2 : 1)
                            .minimumScaleFactor(0.85)
                        Text(detail).panelFont(.caption).lineLimit(1)
                            .foregroundStyle(notice?.isWarning == true || !strip.failedSlots.isEmpty ? colors.error : colors.secondaryText)
                    }
                    Spacer(minLength: 1)
                    if !compact && !strip.effects.isEmpty {
                        Text("\(strip.effects.count) FX").font(TEFonts.mono(11)).foregroundStyle(colors.secondaryText)
                    }
                    if !compact { Image(systemName: "chevron.right").font(.caption).foregroundStyle(colors.secondaryText) }
                }.frame(minWidth: compact ? 119 : 168, maxWidth: .infinity, minHeight: 48, alignment: .leading)
                    .contentShape(Rectangle())
            }
            .buttonStyle(PressFeedback())
            .accessibilityLabel("Edit \(config.name)")
            .accessibilityValue("\(detail), \(Int((strip.volume * 100).rounded()))%, \(strip.isMuted ? "muted" : "unmuted")")
            .accessibilityIdentifier("edit.channel.\(number)")

            ChannelMeter(channel: strip).frame(width: 5, height: 42)
            if let song {
                if case .level(let amount) = value {
                    TESlider(value: Binding(get: { Float(amount) }, set: setVolume), label: "\(config.name) saved volume")
                        .frame(minWidth: 60, maxWidth: compact ? 132 : 390)
                        .accessibilityIdentifier("setup.level.\(number)")
                } else {
                    HStack {
                        Spacer(minLength: 0)
                        if value == .unchanged {
                            Text(strip.isMuted ? "Muted" : strip.volume.formatted(.percent.precision(.fractionLength(0))))
                                .font(TEFonts.mono(12)).foregroundStyle(colors.secondaryText).lineLimit(1)
                        } else {
                            Rectangle().fill(colors.border).frame(height: 1).accessibilityHidden(true)
                        }
                    }.frame(minWidth: 60, maxWidth: compact ? 132 : 390)
                }
                Button(action: openLevel) {
                    MixCell(value: value, selected: false, colors: colors)
                }.buttonStyle(PressFeedback()).frame(width: compact ? 55 : 63)
                    .accessibilityLabel("Edit \(config.name) in \(song.name)").accessibilityValue(value.spoken)
                    .accessibilityIdentifier("setup.mix.\(number)")
            }
        }.dynamicTypeSize(...DynamicTypeSize.xxLarge)
    }
}

private struct MixTarget: Identifiable {
    let song: PerformanceSong
    let channel: ChannelConfiguration
    let number: Int
    var id: UUID { channel.id }
}

/// A cell opens a draft of just this channel. Saving preserves changes made to
/// another channel, a renamed preset, or its position while the sheet was open.
private struct SetupMixEditor: View {
    let store: SessionStore
    let target: MixTarget
    @State private var state: ChannelPresetState?
    @Environment(\.dismiss) private var dismiss

    init(store: SessionStore, target: MixTarget) {
        self.store = store
        self.target = target
        _state = State(initialValue: target.song.channelStates.first { $0.channelId == target.channel.id })
    }

    var body: some View {
        VStack(spacing: 0) {
            EditorHeader(title: target.song.name, cancel: { dismiss() }, confirmTitle: "Save") {
                if var song = store.currentSession.songs.first(where: { $0.id == target.song.id }),
                   store.currentSession.channels.contains(where: { $0.id == target.channel.id }) {
                    song.setMixState(state, for: target.channel.id)
                    store.updateSong(song)
                }
                dismiss()
            }
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    ChannelStateEditor(channel: target.channel, number: target.number, state: $state, expanded: true)
                    EditorHelp("This mix takes effect the next time you recall the part.")
                }.padding(16)
            }
        }.foregroundStyle(ThemeColors.setup.primaryText).background(ThemeColors.setup.windowBackground)
            .preferredColorScheme(ThemeColors.setup.scheme)
    }
}
