import KeyframeKit
import SwiftUI

/// Shown at launch and in Settings. Receiving a setlist must never switch the live session.
struct MacSyncSection: View {
    let onOpen: (Session) -> Void

    @State private var sync = MacSync.shared
    @State private var sessionStore = SessionStore.shared
    @State private var sessionToOpen: Session?
    @State private var macToForget: Pairing?
    @State private var copiedCode: String?
    @State private var showingSounds = false

    var body: some View {
        VStack(alignment: .leading, spacing: 22) {
            if !sync.receiver.received.isEmpty { setlists }
            Button { showingSounds = true } label: {
                HStack(spacing: 12) {
                    Image(systemName: "waveform.badge.magnifyingglass")
                    VStack(alignment: .leading, spacing: 3) {
                        Text("Sounds").panelFont(.headline)
                        EditorHelp("Share AUv3 presets, controls and previews with your Mac.")
                    }
                    Spacer(minLength: 0)
                    Image(systemName: "chevron.right").panelFont(.footnote.bold())
                }
            }
            .buttonStyle(PanelButtonStyle(.secondary))
            .accessibilityIdentifier("sync.sounds")
            pairing
            status
        }
        .sheet(isPresented: $showingSounds) { SoundsView() }
        .onAppear {
            sync.refresh()
            sync.receiver.arrivals = []
        }
        .onChange(of: sync.receiver.arrivals) { sync.receiver.arrivals = [] }
        .onChange(of: sync.offer) { copiedCode = nil }
        .onDisappear { sync.cancelPairing() }
        .alert("Open setlist?", isPresented: .init(
            get: { sessionToOpen != nil },
            set: { if !$0 { sessionToOpen = nil } }
        ), presenting: sessionToOpen) { session in
            Button("Cancel", role: .cancel) {}
            Button("Open setlist", role: .destructive) { onOpen(session) }
        } message: { session in
            Text("Open “\(session.name)” and discard unsaved changes to “\(sessionStore.currentSession.name)”?")
        }
        .alert("Forget this Mac?", isPresented: .init(
            get: { macToForget != nil }, set: { if !$0 { macToForget = nil } }
        ), presenting: macToForget) { mac in
            Button("Cancel", role: .cancel) {}
            Button("Forget", role: .destructive) { sync.forget(mac) }
        } message: { mac in
            Text("You’ll need to pair “\(mac.name)” again for nearby sync.")
        }
    }

    private var status: some View {
        VStack(alignment: .leading, spacing: 12) {
            PanelTitle("Sync status")
            LabeledContent("Last sync", value: lastSyncText)
                .multilineTextAlignment(.trailing)
            Divider()
            LabeledContent("iCloud Drive") {
                Label(sync.isCloudOn.map { $0 ? "On" : "Off" } ?? "Checking…",
                      systemImage: sync.isCloudOn == true ? "checkmark.icloud" : "icloud")
            }
            if sync.isCloudOn == false {
                Text("Nearby sync still works when your Mac and this device are on the same network.")
                    .panelFont(.footnote)
                    .foregroundStyle(ThemeColors.setup.secondaryText)
            }
            if let problem = sync.problem { issue(problem) }
        }
        .panelFont(.subheadline)
        .foregroundStyle(ThemeColors.setup.primaryText, ThemeColors.setup.detailText)
        .editorPanel()
    }

    private var lastSyncText: String {
        guard let date = sync.receiver.lastSync else { return "No setlists received" }
        let time = date.formatted(.dateTime.month(.abbreviated).day().hour().minute())
        guard let route = sync.receiver.lastRoute else { return time }
        return time + " · " + (route == .cloud ? "iCloud" : "Nearby")
    }

    private var pairing: some View {
        VStack(alignment: .leading, spacing: 14) {
            if let offer = sync.offer {
                codePanel(offer)
            } else {
                PanelTitle(sync.pairedMacs.isEmpty ? "Connect a Mac" : "Paired Macs")
                if sync.pairedMacs.isEmpty {
                    Text("Pair once to send setlists from your Mac and see which plugins are installed here.")
                        .panelFont(.body)
                        .foregroundStyle(ThemeColors.setup.detailText)
                }
                ForEach(sync.pairedMacs, id: \.deviceID) { mac in
                    HStack(spacing: 10) {
                        Image(systemName: "laptopcomputer")
                            .foregroundStyle(ThemeColors.setup.success)
                        Text(mac.name).panelFont(.body).foregroundStyle(ThemeColors.setup.primaryText)
                        Spacer(minLength: 0)
                        Button("Forget") { macToForget = mac }
                            .buttonStyle(PanelButtonStyle(.destructive))
                            .accessibilityLabel("Forget \(mac.name)")
                    }
                }
                Button { sync.beginPairing() } label: {
                    Label(sync.pairedMacs.isEmpty ? "Pair a Mac" : "Pair another Mac", systemImage: "plus")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(PanelButtonStyle(sync.pairedMacs.isEmpty ? .primary : .secondary))
                .accessibilityIdentifier("sync.pair")
            }
        }
        .editorPanel()
    }

    private func codePanel(_ offer: MacSync.PairingOffer) -> some View {
        VStack(spacing: 16) {
            PanelTitle("Pair a Mac")
            if offer.isReplacement { issue("That attempt didn’t work. Try the new code below.") }
            Text("Enter this code on your Mac. Keep this screen open until pairing finishes.")
                .panelFont(.subheadline)
                .foregroundStyle(ThemeColors.setup.detailText)
                .multilineTextAlignment(.center)
            VStack(spacing: 8) {
                Text(offer.code)
                    .font(TEFonts.mono(52, weight: .bold))
                    .tracking(5)
                    .foregroundStyle(ThemeColors.stage.accentInk)
                    .lineLimit(1)
                    .minimumScaleFactor(0.6)
                    .accessibilityLabel(offer.code.map(String.init).joined(separator: " "))
                    .accessibilityIdentifier("sync.code")
                HStack(spacing: 4) {
                    Text("Expires in")
                    Text(timerInterval: Date()...max(Date(), offer.expires))
                        .monospacedDigit()
                        .fixedSize()
                }
                .panelFont(.footnote)
                .foregroundStyle(ThemeColors.stage.secondaryText)
            }
            .padding(.vertical, 18)
            .frame(maxWidth: .infinity)
            .stagePanel()

            HStack(spacing: 8) {
                Button("Cancel") { sync.cancelPairing() }
                    .buttonStyle(PanelButtonStyle(.secondary))
                    .accessibilityIdentifier("sync.cancel")
                Button {
                    copyCode(offer.code)
                    copiedCode = offer.code
                } label: {
                    let copied = copiedCode == offer.code
                    Label(copied ? "Copied" : "Copy code", systemImage: copied ? "checkmark" : "doc.on.doc")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(PanelButtonStyle(.primary))
                .accessibilityIdentifier("sync.copy")
                .task(id: copiedCode) {
                    guard copiedCode != nil else { return }
                    try? await Task.sleep(for: .seconds(1.5))
                    if !Task.isCancelled { copiedCode = nil }
                }
            }
        }
    }

    private func copyCode(_ code: String) {
        #if DEBUG && targetEnvironment(simulator)
        if Walkthrough.enabled {
            Walkthrough.clipboard.string = code
            return
        }
        #endif
        UIPasteboard.general.string = code
    }

    private var setlists: some View {
        VStack(alignment: .leading, spacing: 12) {
            PanelTitle("Recent setlists")
            ForEach(sync.receiver.received.prefix(8)) { received in
                if let session = sessionStore.savedSessions.first(where: { $0.id == received.sessionID }) {
                    let problems = received.problems + (sync.receiver.sessionProblems[received.sessionID] ?? [])
                    VStack(alignment: .leading, spacing: 10) {
                        HStack(spacing: 12) {
                            VStack(alignment: .leading, spacing: 4) {
                                Text(session.name).panelFont(.headline)
                                Text(session.contentsSummary)
                                    .panelFont(.subheadline).foregroundStyle(ThemeColors.setup.secondaryText)
                            }
                            Spacer(minLength: 0)
                            if session.id == sessionStore.currentSession.id {
                                Label("Open", systemImage: "checkmark")
                                    .panelFont(.footnote.weight(.semibold))
                                    .foregroundStyle(ThemeColors.setup.success)
                                    .accessibilityLabel("Already open")
                            } else {
                                Button("Open") { sessionToOpen = session }
                                    .buttonStyle(PanelButtonStyle(.primary))
                                    .accessibilityLabel("Open \(session.name)")
                                    .accessibilityIdentifier("sync.open.\(session.id)")
                            }
                        }
                        ForEach(Array(problems.enumerated()), id: \.offset) { _, problem in issue(problem) }
                    }
                    .foregroundStyle(ThemeColors.setup.primaryText)
                    .editorPanel()
                }
            }
            if sync.receiver.received.count > 8 {
                Text("Find older setlists in saved sessions.").panelFont(.footnote).foregroundStyle(ThemeColors.setup.secondaryText)
            }
        }
    }

    private func issue(_ text: String) -> some View {
        Label(text, systemImage: "exclamationmark.triangle.fill")
            .panelFont(.subheadline)
            .foregroundStyle(ThemeColors.setup.error)
            .fixedSize(horizontal: false, vertical: true)
    }
}

/// A passive notice must never cover the performance controls.
struct SetlistNotice: View {
    @State private var receiver = MacSync.shared.receiver

    var body: some View {
        // Measure the same footer before, during and after sync. A new name must not
        // change the row count, even with large type or very little room on a phone.
        Spacer(minLength: 78)
            .frame(height: 14)
            .overlay(alignment: .trailing) {
                if let name = receiver.arrivals.last {
                    let count = receiver.arrivals.count
                    let detail = count > 1 ? "\(count) new setlists" : "Received \(name)"
                    ViewThatFits(in: .horizontal) {
                        Text(detail).accessibilityIdentifier("sync.arrival")
                        Text(count > 1 ? "\(count) setlists" : "New setlist")
                            .accessibilityLabel(detail)
                            .accessibilityIdentifier("sync.arrival")
                    }
                    .foregroundStyle(ThemeColors.stage.input)
                    .lineLimit(1)
                }
            }
    }
}
