import KeyframeKit
import SwiftUI

struct PrepareStage: View {
    let stage: StudioStage
    let colors: ThemeColors
    @Environment(\.dismiss) private var dismiss
    @State private var includeMuted = true
    @State private var refresh = false
    @State private var confirm = false
    @State private var plan = PreparationPlan()
    private var offline: PreparedSounds { stage.offline }

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text("Prepare set for rehearsal").panelFont(.title3.bold())
                Spacer()
                Button(offline.busy ? "Stop" : "Done") {
                    if offline.busy { offline.cancel() } else { dismiss() }
                }
                .buttonStyle(MacButtonStyle(colors, offline.busy ? .danger : .standard))
                .keyboardShortcut(.cancelAction)
            }.padding(15).background(colors.sectionBackground)
            Divider()
            VStack(alignment: .leading, spacing: 16) {
                summary
                if plan.jobs.contains(where: \.remote) {
                    Text("For new iPad sounds, stop audio on the paired iPad and allow Mac sound checks in Mac setlists → Sounds. Keep that page open until the checks finish.")
                        .foregroundStyle(colors.secondaryText).fixedSize(horizontal: false, vertical: true)
                }
                VStack(alignment: .leading, spacing: 9) {
                    Toggle("Include muted layers for solo playback", isOn: $includeMuted)
                    Toggle("Render again even if already saved", isOn: $refresh)
                }.disabled(offline.busy)
                Text("Audio stays on this Mac. Volume and pan changes reuse it. Changing a patch or phrase needs a new sound check. Live use still needs local instruments.")
                    .foregroundStyle(colors.secondaryText).fixedSize(horizontal: false, vertical: true)
                if let progress = offline.progress {
                    ProgressView(value: Double(offline.completed), total: Double(max(plan.jobs.count, 1)))
                    Text(progress).monospacedDigit().lineLimit(2)
                } else if let result = offline.result {
                    Label(result, systemImage: offline.issues.isEmpty ? "checkmark.circle" : "exclamationmark.triangle")
                        .foregroundStyle(offline.issues.isEmpty ? colors.success : colors.warning)
                }
                let issues = offline.issues.isEmpty ? plan.issues : offline.issues
                if !issues.isEmpty {
                    ScrollView {
                        VStack(alignment: .leading, spacing: 7) {
                            ForEach(Array(issues.enumerated()), id: \.offset) { _, issue in
                                Text(issue).foregroundStyle(colors.warning).textSelection(.enabled)
                                    .frame(maxWidth: .infinity, alignment: .leading).fixedSize(horizontal: false, vertical: true)
                            }
                        }
                    }.frame(height: min(108, CGFloat(issues.count * 48)))
                }
                HStack {
                    if !offline.saved.isEmpty || !offline.damaged.isEmpty {
                        Button("Remove audio…") { confirm = true }
                            .buttonStyle(MacButtonStyle(colors, .danger)).disabled(offline.busy)
                    }
                    Spacer()
                    Button("Prepare set") { stage.prepare(plan, refresh: refresh) }
                        .buttonStyle(MacButtonStyle(colors, .primary)).keyboardShortcut(.defaultAction)
                        .accessibilityIdentifier("stage.saveAudio")
                        .disabled(offline.busy || stage.needsDiscovery || plan.jobs.isEmpty)
                }
            }.padding(19)
        }
        .frame(width: 514)
        .foregroundStyle(colors.primaryText).background(colors.windowBackground)
        .onChange(of: includeMuted, initial: true) { _, _ in rebuild() }
        .onChange(of: stage.discovered) { rebuild() }
        .onDisappear { if offline.busy { offline.cancel() } }
        .interactiveDismissDisabled(offline.busy)
        .alert("Remove this set’s saved audio?", isPresented: $confirm) {
            Button("Cancel", role: .cancel) {}
            Button("Remove audio", role: .destructive) { Task { await stage.clearRenders() } }
        } message: {
            Text("Only the sound checks saved for this set on this Mac will be removed. The library and iPad are unchanged.")
        }
    }

    private func rebuild() {
        plan = PreparationPlan(cues: stage.cues, includeMuted: includeMuted, route: stage.route)
    }

    private var summary: some View {
        let pending = plan.jobs.filter { refresh || !offline.saved.contains($0.key) }
        let requests = pending.filter(\.remote).count
        return VStack(alignment: .leading, spacing: 8) {
            StudioCaption(stage.workspace?.draft?.name ?? "Rehearsal", colors).lineLimit(1)
            HStack {
                Text("\(stage.cues.count) cues · \(plan.jobs.count) sounds").panelFont(.title2.bold())
                Spacer()
                Text(ByteCountFormatter.string(fromByteCount: plan.bytes, countStyle: .file)).font(TEFonts.mono(13, weight: .semibold))
            }
            if stage.needsDiscovery {
                Text("Finding Mac Audio Units…")
            } else if pending.isEmpty && !plan.jobs.isEmpty {
                Label("All required renders are saved", systemImage: "checkmark.circle").foregroundStyle(colors.success)
            } else {
                Text("\(plan.jobs.count - pending.count) saved · \(pending.count - requests) from Mac · \(requests) from iPad")
                    .foregroundStyle(colors.secondaryText)
            }
            if pending.contains(where: { offline.damaged.contains($0.key) }) {
                Label("Some saved audio is damaged. Prepare the set to replace it.", systemImage: "exclamationmark.triangle")
                    .foregroundStyle(colors.warning).fixedSize(horizontal: false, vertical: true)
            }
        }.macPanel(colors)
    }
}
