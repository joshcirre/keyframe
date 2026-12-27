import AVFoundation
import KeyframeKit
import KeyframePlayback
import SwiftUI

struct StageMapping: View {
    let studio: StudioWorkspace
    let colors: ThemeColors
    let cue: StudioScore.Cue
    let layer: StudioScore.Layer
    @Environment(\.dismiss) private var dismiss
    @State private var choice: StageChoice
    @State private var loading = false
    @State private var presets: [SoundPatch] = []
    @State private var error: String?
    @State private var job: Task<Void, Never>?
    @State private var checkingPad: Bool?
    private var stage: StudioStage { studio.stage }
    private var route: StageRoute {
        StageRoute(layer: layer, choice: choice, device: studio.device, installed: stage.installed)
    }

    init(studio: StudioWorkspace, colors: ThemeColors, cue: StudioScore.Cue, layer: StudioScore.Layer) {
        self.studio = studio
        self.colors = colors
        self.cue = cue
        self.layer = layer
        _choice = State(initialValue: studio.stage.choice(layer, in: cue))
    }

    var body: some View {
        VStack(spacing: 0) {
            MacSheetHeader(title: "Sound on this Mac", colors: colors, action: "Apply", canSave: !loading,
                           cancel: { dismiss() }) {
                stage.assign(choice, to: layer, in: cue)
                dismiss()
            }
            VStack(alignment: .leading, spacing: 16) {
                VStack(alignment: .leading, spacing: 5) {
                    StudioCaption(cue.title, colors).lineLimit(1)
                    Text(layer.id).panelFont(.system(size: 22, weight: .bold)).lineLimit(2)
                    Text("Use this sound for every cue in this song. Your iPad keeps its original patch.")
                        .foregroundStyle(colors.secondaryText).fixedSize(horizontal: false, vertical: true)
                }
                VStack(alignment: .leading, spacing: 12) {
                    StudioCaption("Mac stage", colors)
                    Menu {
                        Button("Automatic") { replace(nil) }
                        Divider()
                        Section("Keyframe voices") {
                            ForEach(SoundPatch.Voice.allCases, id: \.self) { voice in
                                Button(voice.name) { replace(StageProgram(voice)) }
                            }
                        }
                        if !stage.installed.isEmpty {
                            Section("Mac instruments") {
                                ForEach(stage.installed) { unit in
                                    Button(unit.name) { replace(StageProgram(unit.id)) }
                                }
                            }
                        }
                    } label: {
                        HStack {
                            Text(localName).lineLimit(1)
                            Spacer()
                        }
                    }.accessibilityLabel("Mac instrument").accessibilityValue(localName)
                    if let program = choice.local, program.voice == nil {
                        HStack(spacing: 10) {
                            if loading { ProgressView().controlSize(.small) }
                            if presets.isEmpty {
                                Text(program.patch?.preset ?? "Default program").lineLimit(1)
                                Spacer()
                                Button("Find presets") { readPresets(program) }
                                    .buttonStyle(MacButtonStyle(colors)).disabled(loading)
                            } else {
                                Menu(program.patch?.preset ?? "Default program") {
                                    Button("Default program") { choice.local?.patch = nil }
                                    ForEach(presets, id: \.self) { preset in
                                        Button((preset.preset ?? "") + " · " + String(preset.number ?? 0)) { choice.local?.patch = preset }
                                    }
                                }.accessibilityLabel("Mac preset")
                            }
                        }
                    }
                    if let error { Text(error).foregroundStyle(colors.error).fixedSize(horizontal: false, vertical: true) }
                    if let issue = stage.scanIssue {
                        HStack {
                            Text(issue).foregroundStyle(colors.warning)
                            Button("Rescan") { Task { await stage.discover(refresh: true) } }
                                .buttonStyle(MacButtonStyle(colors))
                        }
                    } else {
                        HStack(spacing: 7) {
                            if stage.scanning {
                                ProgressView().controlSize(.small)
                                Text("Finding Mac instruments…").foregroundStyle(colors.secondaryText)
                            } else if route.live == nil {
                                Label("Choose a local sound to play this part live.", systemImage: "exclamationmark.triangle")
                                    .foregroundStyle(colors.warning)
                            } else {
                                Label("Available for Live on this Mac", systemImage: "checkmark.circle")
                                    .foregroundStyle(colors.success)
                            }
                        }.frame(height: 20)
                    }
                }.macPanel(colors)
                VStack(alignment: .leading, spacing: 9) {
                    HStack(spacing: 8) {
                        StudioCaption("Rehearsal", colors)
                        Spacer()
                        audition(onPad: false)
                        if route.remote != nil { audition(onPad: true) }
                    }
                    Label("\(route.label)  ·  \(route.detail)", systemImage: route.onPad ? "ipad" : "desktopcomputer")
                        .panelFont(.headline).lineLimit(2)
                    if let problem = route.problem { Text(problem).foregroundStyle(colors.warning) }
                    if route.remote != nil && route.live != nil {
                        Toggle("Use the iPad sound when rehearsing", isOn: $choice.listenOnPad)
                    }
                    if route.remote != nil || layer.element.channel != nil {
                        Text("For new iPad audio, stop playback on the paired iPad. Open Mac setlists → Sounds and allow Mac sound checks.")
                            .foregroundStyle(colors.secondaryText).fixedSize(horizontal: false, vertical: true)
                    }
                    if let issue = studio.sounds.message ?? stage.problems[layer.id] {
                        Text(issue).foregroundStyle(colors.error).fixedSize(horizontal: false, vertical: true)
                    }
                }.macPanel(colors)
            }.padding(20)
        }
        .frame(width: 510)
        .foregroundStyle(colors.primaryText)
        .background(colors.windowBackground)
        .task {
            stage.setAdvance(false)
            await stage.discover()
        }
        .onChange(of: choice) {
            if checkingPad != nil { studio.sounds.stop(); checkingPad = nil }
            studio.sounds.clearMessage()
        }
        .onDisappear {
            job?.cancel()
            if checkingPad != nil { studio.sounds.stop(); studio.sounds.clearMessage() }
        }
    }

    private func audition(onPad: Bool) -> some View {
        let stem = stage.comparison(choice, layer: layer, cue: cue, onPad: onPad)
        let active = checkingPad == onPad && studio.sounds.checking
        let source = onPad ? "iPad" : "Mac"
        return Button {
            if active { studio.sounds.stop(); return }
            guard let stem else { return }
            checkingPad = onPad
            let id = cue.setID
            studio.sounds.check { [stage] in try await stage.audition(stem, in: id) }
        } label: {
            Label(active ? "Stop" : "Hear \(source)", systemImage: active ? "stop.fill" : "play.fill")
                .frame(width: 82)
        }
        .buttonStyle(MacButtonStyle(colors, active ? .selected : .standard))
        .disabled(stem == nil || loading)
        .help("Check the \(source) sound with this cue’s chords and tempo before applying changes")
        .accessibilityIdentifier(onPad ? "stage.compare.pad" : "stage.compare.mac")
    }

    private var localName: String {
        guard let local = choice.local else { return "Automatic" }
        return local.voice?.name ?? stage.installed.first(where: { $0.id == local.plugin })?.name ?? local.plugin
    }

    private func replace(_ program: StageProgram?) {
        job?.cancel()
        loading = false
        error = nil
        presets = []
        choice = StageChoice(local: program)
    }

    private func readPresets(_ program: StageProgram) {
        loading = true
        error = nil
        job = Task {
            do {
                let node = try await StageProgram(program.plugin).load()
                try Task.checkCancellation()
                let bank = InstrumentPatch.presets(node.auAudioUnit)
                presets = bank.map { SoundPatch(preset: $0.name, number: $0.number) }
                if bank.isEmpty { error = "This instrument doesn’t expose presets to the host." }
            } catch {
                guard !Task.isCancelled else { return }
                self.error = error.localizedDescription
            }
            loading = false
        }
    }
}
