import KeyframeKit
import SwiftUI

struct StageStatus: View {
    let studio: StudioWorkspace
    let colors: ThemeColors
    private var stage: StudioStage { studio.stage }

    private var sources: String {
        guard let cue = stage.current, !cue.audible.isEmpty else { return "No active layers" }
        if stage.scanning { return "Finding Mac instruments…" }
        let routes = cue.audible.map { stage.route($0, in: cue) }
        let nearby = routes.filter(\.onPad).count
        let missing = routes.filter { $0.source == nil }.count
        let local = routes.count - nearby - missing
        return [(local, "on Mac"), (nearby, "from iPad"), (missing, "unavailable")]
            .compactMap { $0.0 == 0 ? nil : "\($0.0) \($0.1)" }.joined(separator: "  ·  ")
    }

    var body: some View {
        HStack(spacing: 10) {
            if let progress = stage.progress {
                ProgressView().controlSize(.small)
                Text(progress).lineLimit(1).help(progress)
            } else if let alert = stage.chartProblem ?? stage.message {
                Image(systemName: stage.problems.isEmpty && stage.chartProblem == nil ? "info.circle" : "exclamationmark.triangle")
                Text(alert).lineLimit(2).help(alert).foregroundStyle(stage.problems.isEmpty ? colors.primaryText : colors.warning)
                if let first = stage.problems.keys.sorted().first {
                    Button("Choose sound…") { studio.sheet = .macSound(first) }
                        .buttonStyle(MacButtonStyle(colors))
                }
            } else if !stage.listening {
                Label("Rehearsal", systemImage: "headphones").panelFont(.headline)
                Text(sources).lineLimit(1).foregroundStyle(colors.secondaryText)
            } else {
                Image(systemName: "waveform").foregroundStyle(colors.accentInk)
                Text(stage.solo.map { "Solo · " + $0 } ?? "Cue mix")
                    .panelFont(.headline).lineLimit(1)
                if !stage.presented {
                    Text(stage.chordLabel).lineLimit(1).foregroundStyle(colors.secondaryText).help(stage.chordLabel)
                }
            }
            Spacer(minLength: 0)
            if stage.solo != nil {
                Button("Hear mix") { stage.listen() }.buttonStyle(MacButtonStyle(colors))
            }
            if stage.pages > 1 {
                StudioIcon("chevron.left", "Previous phrase", colors) { stage.turnPage(stage.page - 1) }
                    .disabled(stage.page == 0)
                Text("\(stage.page + 1)/\(stage.pages)").font(TEFonts.mono(12))
                StudioIcon("chevron.right", "Next phrase", colors) { stage.turnPage(stage.page + 1) }
                    .disabled(stage.page + 1 == stage.pages)
            }
            if stage.listening {
                if !stage.presented {
                    Slider(value: Binding(get: { stage.level }, set: { stage.level = $0 }), in: 0...1)
                        .frame(width: 78).accessibilityLabel("Listen volume")
                }
            } else if stage.chartProblem == nil && stage.message != nil {
                StudioIcon("xmark", "Dismiss", colors) { stage.stop() }
            }
        }.padding(.horizontal, stage.presented ? 16 : 0)
        .frame(height: stage.presented ? 52 : 38)
        .background(colors.sectionBackground)
        .overlay(alignment: .bottom) {
            if stage.frameCount > 0 && stage.listening {
                TimelineView(.animation(minimumInterval: 1 / 20)) { _ in
                    GeometryReader { proxy in
                        Rectangle().fill(colors.border)
                            .overlay(alignment: .leading) {
                                Rectangle().fill(colors.accentInk).frame(width: proxy.size.width * stage.playhead)
                            }
                    }
                }.frame(height: 3).accessibilityHidden(true)
                    .padding(.horizontal, stage.presented ? 16 : 0)
                    .padding(.bottom, stage.presented ? 6 : 0)
            }
        }
    }
}

struct StageView: View {
    let studio: StudioWorkspace
    let colors: ThemeColors
    @State private var setup = false
    @State private var prepare = false
    private var stage: StudioStage { studio.stage }

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            HStack(spacing: 0) {
                order.frame(width: 235).background(colors.sectionBackground).disabled(stage.live.status != nil)
                Divider()
                if let cue = stage.current {
                    VStack(spacing: 0) {
                        heading(cue)
                        Divider()
                        if stage.live.active || stage.live.failure != nil {
                            LiveControls(stage: stage, colors: colors)
                            Divider()
                        } else {
                            StageStatus(studio: studio, colors: colors)
                            Divider()
                        }
                        ScrollView {
                            VStack(alignment: .leading, spacing: 15) {
                                parts(cue)
                                if !cue.notes.isEmpty {
                                    VStack(alignment: .leading, spacing: 6) {
                                        StudioCaption("Notes", colors)
                                        Text(cue.notes).panelFont(.system(size: 16, weight: .medium))
                                            .textSelection(.enabled).lineSpacing(4).fixedSize(horizontal: false, vertical: true)
                                    }.macPanel(colors)
                                }
                            }.padding(17)
                        }.id(cue.id)
                        Divider()
                        transport
                    }.frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    Text(stage.chartProblem ?? "Choose a song in Studio.").frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }
        }
        .foregroundStyle(colors.primaryText)
        .background(colors.windowBackground)
        .sheet(isPresented: $setup) { StageSetup(studio: studio, colors: colors).macAppearance(colors) }
        .sheet(isPresented: $prepare) { PrepareStage(stage: stage, colors: colors).macAppearance(colors) }
        .task { if stage.needsDiscovery { await stage.discover() } }
    }

    private var header: some View {
        HStack(spacing: 14) {
            Button { stage.leave() } label: { Label("Studio", systemImage: "chevron.left") }
                .buttonStyle(MacButtonStyle(colors)).accessibilityIdentifier("stage.back")
            Divider().frame(height: 23)
            StudioCaption("Mac stage", colors)
            Text(studio.draft?.name ?? "").panelFont(.headline).lineLimit(1).truncationMode(.tail)
            Spacer(minLength: 0)
            Button {
                if stage.live.active { stage.stop() }
                else { stage.stop(); setup = true }
            } label: {
                Label(stage.live.active ? "End Live" : "Play live…", systemImage: stage.live.active ? "stop.fill" : "cable.connector")
            }
            .buttonStyle(MacButtonStyle(colors, stage.live.active ? .selected : .standard))
            .accessibilityIdentifier("stage.live")
            Divider().frame(height: 23)
            if stage.live.active {
                Image(systemName: stage.level == 0 ? "speaker.slash" : "speaker.wave.2")
                    .frame(width: 34).help("Live uses the input and output in Mac Sound settings")
            } else {
                RehearsalOutputButton(stage: stage, colors: colors).frame(width: 34)
            }
            Slider(value: Binding(get: { stage.level }, set: { stage.level = $0 }), in: 0...1)
                .frame(width: 118).accessibilityLabel("Stage volume")
            Text(stage.level.formatted(.percent.precision(.fractionLength(0))))
                .font(TEFonts.mono(13, weight: .medium)).frame(width: 42, alignment: .trailing)
            Button { stage.stop() } label: { Label("Panic", systemImage: "stop.circle.fill") }
                .buttonStyle(MacButtonStyle(colors, .danger))
                .keyboardShortcut(.escape, modifiers: [])
                .help("Silence all stage audio immediately (Esc)").accessibilityIdentifier("stage.panic")
        }.padding(.horizontal, 16).frame(height: 56).background(colors.sectionBackground)
    }

    private var order: some View {
        VStack(spacing: 0) {
            HStack {
                StudioCaption("Cues", colors)
                Spacer()
                Text("\(stage.index + 1) / \(stage.cues.count)").font(TEFonts.mono(12, weight: .semibold))
            }.frame(height: 44).padding(.horizontal, 14)
            Divider()
            ScrollViewReader { scroll in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 4) {
                        ForEach(stage.cues) { cue in
                            if cue.id.cue == 0 {
                                HStack(spacing: 8) {
                                    Text(String(format: "%02d", cue.songIndex + 1))
                                        .font(TEFonts.mono(12, weight: .semibold)).foregroundStyle(colors.secondaryText)
                                    Text(cue.title).panelFont(.headline).lineLimit(2).help(cue.title)
                                }.padding(.horizontal, 7).padding(.top, 10).padding(.bottom, 4)
                            }
                            let selected = stage.current?.id == cue.id
                            Button { stage.select(cue) } label: {
                                HStack(spacing: 9) {
                                    Image(systemName: selected ? "arrowtriangle.right.fill" : "circle")
                                        .font(.system(size: selected ? 10 : 6)).frame(width: 13)
                                    Text(cue.name).panelFont(.system(size: 14, weight: selected ? .bold : .medium))
                                        .lineLimit(1).help(cue.name)
                                    Spacer(minLength: 0)
                                    Text(String(cue.audible.count)).font(TEFonts.mono(12, weight: .medium))
                                }.padding(.horizontal, 10).frame(height: 35)
                                    .foregroundStyle(selected ? colors.accentText : colors.primaryText)
                                    .background(selected ? colors.accent : Color.clear, in: .rect(cornerRadius: ThemeStyle.radius(6)))
                                    .contentShape(Rectangle())
                            }.buttonStyle(.plain)
                                .accessibilityLabel("\(cue.title), \(cue.name), \(cue.audible.count) layers")
                                .accessibilityAddTraits(selected ? .isSelected : [])
                                .id(cue.id)
                        }
                    }.padding(.horizontal, 9).padding(.bottom, 16)
                }
                .onChange(of: stage.current?.id, initial: true) { _, id in
                    if let id { scroll.scrollTo(id) }
                }
            }
        }
    }

    private func heading(_ cue: StudioScore.Cue) -> some View {
        VStack(alignment: .leading, spacing: 11) {
            HStack(alignment: .center, spacing: 24) {
                VStack(alignment: .leading, spacing: 3) {
                    Text(cue.title).panelFont(.system(size: 18, weight: .semibold)).lineLimit(1)
                        .foregroundStyle(colors.secondaryText).help(cue.title)
                    Text(cue.name).panelFont(.system(size: 36, weight: .bold)).lineLimit(1)
                        .minimumScaleFactor(0.7).help(cue.name)
                }
                Spacer(minLength: 0)
                metric("Key", cue.key?.name ?? "—")
                metric(cue.inheritedTempo ? "BPM · held" : "BPM", "\(cue.bpm)")
                metric("Meter", cue.meter)
                metric("Bars", "\(cue.bars)")
            }
            HStack {
                if stage.live.active {
                    if stage.live.inputs.guitar {
                        Image(systemName: "guitars").foregroundStyle(colors.accentInk)
                        Text(stage.live.reading?.chord ?? "Listening for guitar")
                            .font(TEFonts.mono(16, weight: .semibold)).frame(minWidth: 70, alignment: .leading)
                    }
                    if !cue.chords.isEmpty {
                        Text(cue.chordLabel).lineLimit(1).help(cue.chordLabel)
                    } else if !stage.live.inputs.guitar {
                        Label(cue.keyboardOffset == 0 ? "Concert pitch" : "Keyboard \(String(format: "%+d", cue.keyboardOffset)) st",
                              systemImage: "pianokeys")
                    }
                } else {
                    Image(systemName: "music.note.list").foregroundStyle(colors.accentInk)
                    Text(stage.chordLabel).font(TEFonts.mono(16, weight: .semibold)).lineLimit(1)
                        .help(stage.chordLabel).accessibilityLabel("Audition chords, " + stage.chordLabel)
                }
                Spacer()
                if cue.fade > 0 {
                    Label("\(cue.fade.formatted()) s fade", systemImage: "chart.line.uptrend.xyaxis")
                        .foregroundStyle(colors.secondaryText)
                }
            }
        }.padding(.horizontal, 22).padding(.vertical, 17)
    }

    private func metric(_ title: String, _ text: String) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            StudioCaption(title, colors)
            Text(text).font(TEFonts.mono(23, weight: .semibold)).lineLimit(1)
        }.fixedSize(horizontal: true, vertical: false)
    }

    private func parts(_ cue: StudioScore.Cue) -> some View {
        VStack(spacing: 0) {
            HStack(spacing: 12) {
                StudioCaption("Cue levels", colors)
                Text("\(cue.audible.count) of \(cue.layers.count) on").foregroundStyle(colors.secondaryText)
                Spacer()
                if stage.live.active {
                    Label("Local instruments", systemImage: "desktopcomputer").foregroundStyle(colors.secondaryText)
                } else {
                    Button { stage.stop(); prepare = true } label: { Label("Prepare set…", systemImage: "arrow.down.to.line") }
                        .buttonStyle(MacButtonStyle(colors, .plain))
                        .help("Check each part and save the rendered audio on this Mac for offline rehearsal")
                        .accessibilityIdentifier("stage.prepare")
                }
            }.padding(.horizontal, 12).frame(height: 44)
            Divider()
            if cue.layers.isEmpty {
                Text("Add a layer in Studio to hear this cue.").foregroundStyle(colors.secondaryText).padding(24)
            }
            ForEach(cue.layers) { layer in
                let route = stage.live.active
                    ? StageRoute(layer: layer, choice: StageChoice(local: stage.choice(layer, in: cue).local),
                                 device: studio.device, installed: stage.installed)
                    : stage.route(layer, in: cue)
                HStack(spacing: 13) {
                    let solo = stage.solo == layer.id
                    if stage.live.active {
                        Image(systemName: layer.slot == nil ? "pianokeys" : "guitars")
                            .frame(width: 36).accessibilityHidden(true)
                    } else {
                        StudioIcon("headphones", solo ? "Hear cue mix" : "Solo " + layer.id,
                                   colors, solo ? .selected : .standard) { stage.toggleSolo(layer.id) }
                            .accessibilityIdentifier("stage.solo." + layer.id)
                    }
                    VStack(alignment: .leading, spacing: 3) {
                        Text(layer.id).panelFont(.system(size: 15, weight: .semibold)).lineLimit(1).help(layer.id)
                        Text(layer.element.bloomPart.map { "Bloom · " + $0.rawValue.capitalized } ?? "Keyboard")
                            .panelFont(.caption).foregroundStyle(colors.secondaryText)
                    }.frame(minWidth: 98, maxWidth: .infinity, alignment: .leading)
                    Button { studio.sheet = .macSound(layer.id) } label: {
                        HStack {
                            Image(systemName: route.onPad ? "ipad" : "desktopcomputer")
                            VStack(alignment: .leading, spacing: 3) {
                                Text(route.detail).panelFont(.headline).lineLimit(1).help(route.detail)
                                Text(route.label + (route.onPad && stage.cached(layer, in: cue) ? " · cached" : ""))
                                    .panelFont(.caption).lineLimit(1)
                                    .foregroundStyle(route.problem == nil ? colors.secondaryText : colors.warning)
                            }
                            Spacer(minLength: 0)
                            if !stage.live.active { Image(systemName: "chevron.down").font(.caption2) }
                        }.frame(minWidth: 158, maxWidth: 240, alignment: .leading).padding(.horizontal, 8)
                            .frame(height: 43).background(stage.live.active ? Color.clear : colors.field,
                                                        in: .rect(cornerRadius: ThemeStyle.radius(5)))
                            .contentShape(Rectangle())
                    }.buttonStyle(.plain).accessibilityLabel("Sound for \(layer.id), \(route.detail), \(route.label)")
                        .accessibilityIdentifier("stage.mapping." + layer.id)
                        .disabled(stage.live.active)
                    GeometryReader { geo in
                        HStack(spacing: 3) {
                            ForEach(0..<24, id: \.self) { i in
                                Rectangle().fill(Double(i) < layer.level * 24 ? colors.accentInk : colors.border)
                            }
                        }.frame(width: geo.size.width)
                    }.frame(minWidth: 132, idealWidth: 165, maxWidth: 220, maxHeight: 12)
                        .accessibilityHidden(true)
                    Text(layer.level > 0 ? layer.level.formatted(.percent.precision(.fractionLength(0))) : "Off")
                        .font(TEFonts.mono(14, weight: .semibold))
                        .frame(width: 49, alignment: .trailing)
                }
                .foregroundStyle(layer.level == 0 && stage.solo != layer.id ? colors.secondaryText : colors.primaryText)
                .padding(.horizontal, 14).frame(height: 64)
                .background(stage.solo == layer.id ? colors.rowHighlight : Color.clear)
                if layer.id != cue.layers.last?.id { Divider() }
            }
        }.macPanel(colors, inset: 0)
    }

    private var transport: some View {
        HStack(spacing: 12) {
            if stage.live.active {
                Label("Manual cues", systemImage: "arrow.left.and.right")
                    .foregroundStyle(colors.secondaryText)
            } else {
                Button { stage.togglePlayback() } label: {
                    Label(stage.listening ? "Stop" : "Listen", systemImage: stage.listening ? "stop.fill" : "play.fill")
                        .frame(width: 76, height: 34)
                }.buttonStyle(MacButtonStyle(colors, stage.listening ? .selected : .primary))
                    .keyboardShortcut(.space, modifiers: []).help("Start or stop the cue (Space)")
                    .accessibilityIdentifier("stage.play")
                Toggle("Play through", isOn: Binding(get: { stage.autoAdvance }, set: stage.setAdvance))
                    .help("Advance after the written bars. Turn off to loop this phrase.")
            }
            Spacer()
            if let next = stage.next {
                VStack(alignment: .trailing, spacing: 3) {
                    StudioCaption("Up next", colors)
                    Text(next.songIndex == stage.current?.songIndex ? next.name : next.title + " · " + next.name)
                        .panelFont(.headline).lineLimit(1)
                }
            }
            Button { if let cue = stage.previous { stage.select(cue) } } label: {
                Image(systemName: "chevron.left").frame(width: 19, height: 34)
            }.buttonStyle(MacButtonStyle(colors)).disabled(stage.previous == nil || stage.live.status != nil)
                .keyboardShortcut(.leftArrow, modifiers: []).accessibilityLabel("Previous cue")
            Button { if let cue = stage.next { stage.select(cue) } } label: {
                Label("Next cue", systemImage: "chevron.right").frame(height: 34)
            }.buttonStyle(MacButtonStyle(colors, .selected)).disabled(stage.next == nil || stage.live.status != nil)
                .keyboardShortcut(.rightArrow, modifiers: []).accessibilityIdentifier("stage.next")
        }.padding(.horizontal, 17).frame(height: 64).background(colors.sectionBackground)
    }
}

struct RehearsalOutputButton: View {
    let stage: StudioStage
    let colors: ThemeColors
    @State private var showing = false

    var body: some View {
        let name = stage.rehearsalOutput?.name ?? "Mac default"
        StudioIcon(stage.level == 0 ? "speaker.slash" : "speaker.wave.2", "Rehearsal output · \(name)", colors,
                   stage.rehearsalOutput == nil ? .plain : .selected) { showing = true }
            .accessibilityIdentifier("stage.output")
            .popover(isPresented: $showing) { RehearsalOutputList(stage: stage, colors: colors).macAppearance(colors) }
    }
}

struct RehearsalOutputList: View {
    let stage: StudioStage
    let colors: ThemeColors
    var available: @Sendable () -> [RehearsalOutput] = { RehearsalOutput.available() }
    @Environment(\.dismiss) private var dismiss
    @State private var ports: [RehearsalOutput] = []
    @State private var scanning = true
    @State private var problem: String?
    @State private var refresh = 0

    var body: some View {
        VStack(alignment: .leading, spacing: 9) {
            HStack {
                StudioCaption("Rehearsal output", colors)
                Spacer()
                if scanning { ProgressView().controlSize(.small) }
                StudioIcon("arrow.clockwise", "Refresh outputs", colors) { refresh += 1 }.disabled(scanning)
            }
            row(nil)
            Divider()
            ScrollView {
                VStack(alignment: .leading, spacing: 3) {
                    if let problem {
                        Text(problem).foregroundStyle(colors.warning).fixedSize(horizontal: false, vertical: true)
                    } else if !scanning {
                        if let saved = stage.rehearsalOutput, !ports.contains(where: { $0.id == saved.id }) {
                            Text("\(saved.name) · disconnected").foregroundStyle(colors.warning).lineLimit(2)
                        }
                        ForEach(ports) { port in row(port) }
                    }
                }.frame(maxWidth: .infinity, alignment: .leading)
            }.frame(height: 140)
            Text("Changes stop playback. Press Listen to resume. Live uses the devices in Mac Sound settings.")
                .foregroundStyle(colors.secondaryText).fixedSize(horizontal: false, vertical: true)
        }
        .padding(14).frame(width: 315).background(colors.windowBackground)
        .task(id: refresh) {
            scanning = true
            problem = nil
            do {
                let scan = available
                ports = try await StageOpening<[RehearsalOutput]>().wait(seconds: 5, problem: "Output scan timed out. Check your devices and refresh.") { done in
                    DispatchQueue.global(qos: .userInitiated).async { done.finish(.success(scan())) }
                }
                if ports.isEmpty { problem = "No outputs found. Connect a device and refresh." }
            } catch {
                if Task.isCancelled { return }
                problem = error.localizedDescription
            }
            scanning = false
        }
    }

    private func row(_ port: RehearsalOutput?) -> some View {
        let name = port?.name ?? "Mac default"
        let picked = stage.rehearsalOutput?.id == port?.id
        return Button {
            stage.selectOutput(port)
            dismiss()
        } label: {
            HStack {
                Text(name).lineLimit(1).truncationMode(.middle)
                Spacer()
                if picked { Image(systemName: "checkmark") }
            }.frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
        }.buttonStyle(MacButtonStyle(colors, picked ? .selected : .plain))
            .help(name).accessibilityAddTraits(picked ? .isSelected : [])
    }
}
