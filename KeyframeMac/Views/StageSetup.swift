import CoreMIDI
import KeyframeKit
import SwiftUI

struct StageSetup: View {
    let studio: StudioWorkspace
    let colors: ThemeColors
    @Environment(\.dismiss) private var dismiss
    @State private var inputs: StageInputs
    @State private var keyboards: [StageInputs.Keyboard] = []
    @State private var loading = true
    @State private var assignment: StageBank.Missing?
    @State private var refresh = 0
    private var stage: StudioStage { studio.stage }

    init(studio: StudioWorkspace, colors: ThemeColors) {
        self.studio = studio
        self.colors = colors
        _inputs = State(initialValue: StageInputs(guitar: studio.stage.cues.contains { $0.guitar != nil }))
    }

    var body: some View {
        let bank = stage.liveBank()
        let canStart = bank.missing.isEmpty && !bank.programs.isEmpty && (!bank.hasBloom || inputs.guitar)
            && (!bank.hasKeyboard || inputs.keyboard != 0 || !loading)
        VStack(spacing: 0) {
            MacSheetHeader(title: "Play live on this Mac", colors: colors, action: "Start Live", canSave: canStart,
                           cancel: { dismiss() }) {
                stage.goLive(inputs)
                dismiss()
            }
            VStack(alignment: .leading, spacing: 16) {
                HStack(alignment: .firstTextBaseline) {
                    Text(studio.draft?.name ?? "").panelFont(.title2.bold()).lineLimit(1)
                    Spacer()
                    Text("\(bank.scenes.count) cues").font(TEFonts.mono(13, weight: .medium))
                }
                if bank.missing.isEmpty {
                    Label(bank.programs.isEmpty ? "No audible instruments in this set." :
                        "\(bank.programs.count) local instrument\(bank.programs.count == 1 ? "" : "s") to load before the first cue.",
                          systemImage: bank.programs.isEmpty ? "exclamationmark.triangle" : "checkmark.circle.fill")
                        .foregroundStyle(bank.programs.isEmpty ? colors.warning : colors.success)
                } else {
                    VStack(alignment: .leading, spacing: 10) {
                        Label(stage.scanning ? "Looking for Mac instruments…" : "Assign sounds for live use",
                              systemImage: "exclamationmark.triangle").foregroundStyle(colors.warning)
                        ScrollView {
                            VStack(spacing: 6) {
                                ForEach(bank.missing) { item in
                                    HStack {
                                        Text(item.cue.title + " · " + item.layer.id).lineLimit(1)
                                        Spacer()
                                        Button("Choose…") { assignment = item }.buttonStyle(MacButtonStyle(colors))
                                    }
                                }
                            }
                        }.frame(height: min(118, CGFloat(bank.missing.count * 36)))
                    }
                }
                if bank.hasKeyboard {
                    VStack(alignment: .leading, spacing: 8) {
                        StudioCaption("MIDI input", colors)
                        HStack {
                            Picker("Keyboard", selection: $inputs.keyboard) {
                                Text("On-screen note check only").tag(MIDIEndpointRef(0))
                                ForEach(keyboards) { port in Text(port.name).tag(port.id) }
                            }.labelsHidden()
                            StudioIcon("arrow.clockwise", "Refresh MIDI inputs", colors) { refresh += 1 }
                        }
                        if loading { Text("Checking connected keyboards…").foregroundStyle(colors.secondaryText) }
                    }.macPanel(colors)
                }
                if bank.hasBloom || studio.draft?.guitar != nil {
                    VStack(alignment: .leading, spacing: 10) {
                        StudioCaption("Guitar input", colors)
                        Toggle("Use the Mac audio input with Bloom", isOn: $inputs.guitar)
                            .accessibilityIdentifier("stage.guitar")
                        if inputs.guitar {
                            Toggle("Monitor dry guitar in Keyframe", isOn: $inputs.dry)
                            Text("Select the guitar interface in Mac Sound settings. Use headphones or a stage output. Leave dry monitoring off if the interface already sends guitar to the mix.")
                                .foregroundStyle(colors.secondaryText).fixedSize(horizontal: false, vertical: true)
                        } else if bank.hasBloom {
                            Text("This set has Bloom parts. Enable the guitar input to drive them.")
                                .foregroundStyle(colors.warning).fixedSize(horizontal: false, vertical: true)
                        }
                    }.macPanel(colors)
                }
                Text("Start Live opens the selected inputs. The Mac can play the whole set offline. Use the arrow keys for cues and Esc to silence everything.")
                    .foregroundStyle(colors.secondaryText).fixedSize(horizontal: false, vertical: true)
            }.padding(20)
        }
        .frame(width: 530)
        .foregroundStyle(colors.primaryText).background(colors.windowBackground)
        .sheet(item: $assignment) { item in
            StageMapping(studio: studio, colors: colors, cue: item.cue, layer: item.layer).macAppearance(colors)
        }
        .task(id: refresh) {
            if !bank.hasKeyboard { loading = false; return }
            loading = true
            let ports = await Task.detached(priority: .userInitiated) { StageInputs.Keyboard.connected() }.value
            guard !Task.isCancelled else { return }
            keyboards = ports
            if !ports.contains(where: { $0.id == inputs.keyboard }) { inputs.keyboard = 0 }
            loading = false
        }
    }
}

struct LiveControls: View {
    let stage: StudioStage
    let colors: ThemeColors
    private var live: StageLive { stage.live }

    var body: some View {
        HStack(spacing: 14) {
            if let status = live.status {
                ProgressView().controlSize(.small)
                Text(status).lineLimit(1)
                Spacer()
            } else if let failure = live.failure {
                Label(failure, systemImage: "exclamationmark.triangle").foregroundStyle(colors.warning).lineLimit(2)
                Spacer()
                if !live.running { StudioIcon("xmark", "Dismiss", colors) { live.stop() } }
            } else {
                Label("Live", systemImage: "waveform").panelFont(.headline).foregroundStyle(colors.success)
                if live.inputs.guitar {
                    Divider().frame(height: 19)
                    Text(live.reading?.level.map { "\(Int(min(0, max(-99, $0)).rounded())) dB" } ?? "— dB")
                        .font(TEFonts.mono(12, weight: .semibold)).frame(width: 51)
                        .foregroundStyle(live.reading?.clipping == true ? colors.error : colors.primaryText)
                        .accessibilityLabel("Guitar input level")
                    Button(live.held ? "Release" : "Hold") { live.toggleHold() }
                        .buttonStyle(MacButtonStyle(colors, live.held ? .selected : .standard))
                        .help("Hold the current Bloom chord")
                    Toggle("Dry", isOn: Binding(get: { live.inputs.dry }, set: live.monitor))
                        .help("Monitor dry guitar in the Mac output")
                    Slider(value: Binding(get: { live.dryLevel }, set: live.setDry), in: 0...1)
                        .frame(width: 95).disabled(!live.inputs.dry).accessibilityLabel("Dry guitar volume")
                }
                Spacer()
                if live.hasKeys {
                    if live.inputs.keyboard == 0 {
                        StudioCaption("Check", colors)
                        HStack(spacing: 4) {
                            ForEach(Array(["C", "D", "E", "F", "G", "A", "B"].enumerated()), id: \.offset) { i, note in
                                Button(note) { live.strike([60, 62, 64, 65, 67, 69, 71][i]) }
                                    .buttonStyle(MacButtonStyle(colors, .plain)).accessibilityLabel("Play " + note)
                            }
                        }
                    } else {
                        Label("MIDI", systemImage: "pianokeys").foregroundStyle(colors.secondaryText)
                    }
                }
            }
        }.padding(.horizontal, 16).frame(minHeight: 52).background(colors.sectionBackground)
    }
}
