import KeyframeKit
import SwiftUI

/// Settings for getting setlists from a Mac.
struct MacSyncSection: View {
    let onOpen: (Session) -> Void

    @State private var sync = MacSync.shared
    @State private var sessionStore = SessionStore.shared
    @State private var sessionToOpen: Session?
    @State private var copiedCode: String?

    var body: some View {
        TESettingsSection(title: "MAC SYNC") {
            VStack(spacing: 16) {
                status
                divider
                pairing
                if !sync.receiver.received.isEmpty {
                    divider
                    setlists
                }
            }
        }
        .onAppear {
            sync.refresh()
            sync.receiver.arrivals = []
        }
        .onChange(of: sync.receiver.arrivals) { sync.receiver.arrivals = [] }
        // A code that is no longer on screen should not work either
        .onDisappear { sync.cancelPairing() }
        .confirmationDialog("OPEN SETLIST", isPresented: .init(
            get: { sessionToOpen != nil },
            set: { if !$0 { sessionToOpen = nil } }
        ), titleVisibility: .visible, presenting: sessionToOpen) { session in
            Button("Open", role: .destructive) { onOpen(session) }
        } message: { session in
            Text("'\(session.name)' replaces what is playing now. Changes you have not saved to '\(sessionStore.currentSession.name)' are lost.")
        }
    }

    private var divider: some View {
        Rectangle()
            .fill(TEColors.lightGray)
            .frame(height: 1)
    }

    // MARK: - Status

    private var status: some View {
        VStack(spacing: 16) {
            TESettingsRow(label: "LAST SYNC") {
                Text(lastSyncText)
                    .font(TEFonts.mono(12, weight: .bold))
                    .foregroundStyle(TEColors.black)
            }

            TESettingsRow(label: "ICLOUD") {
                HStack(spacing: 6) {
                    Rectangle()
                        .fill(sync.isCloudOn == true ? TEColors.green : TEColors.lightGray)
                        .frame(width: 8, height: 8)
                    Text(sync.isCloudOn.map { $0 ? "ON" : "OFF" } ?? "CHECKING")
                        .font(TEFonts.mono(12, weight: .bold))
                        .foregroundStyle(TEColors.black)
                }
            }

            if let problem = sync.problem {
                note(problem, color: TEColors.red)
            }
        }
    }

    private var lastSyncText: String {
        guard let date = sync.receiver.lastSync else { return "NEVER" }
        let time = date.formatted(.dateTime.month(.abbreviated).day().hour().minute()).uppercased()
        return [time, sync.receiver.lastRoute?.rawValue].compactMap { $0 }.joined(separator: " · ")
    }

    private func note(_ text: String, color: Color = TEColors.midGray) -> some View {
        Text(text)
            .font(TEFonts.mono(9, weight: .medium))
            .foregroundStyle(color)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
    }

    // MARK: - Pairing

    @ViewBuilder
    private var pairing: some View {
        if let offer = sync.offer {
            VStack(spacing: 12) {
                if offer.isReplacement {
                    note("That did not work. Use this new code.", color: TEColors.red)
                } else {
                    note("Give this code to Keyframe on your Mac, or to your agent there. Keep it on screen until the Mac is paired.")
                }

                Text(offer.code)
                    .font(TEFonts.mono(56, weight: .black))
                    .foregroundStyle(TEColors.orange)
                    .tracking(8)
                    .accessibilityLabel(offer.code.map(String.init).joined(separator: " "))

                HStack(spacing: 0) {
                    Text("EXPIRES IN ")
                    Text(timerInterval: Date()...max(Date(), offer.expires))
                }
                .font(TEFonts.mono(10, weight: .medium))
                .foregroundStyle(TEColors.midGray)

                HStack(spacing: 8) {
                    button(copiedCode == offer.code ? "COPIED" : "COPY CODE") {
                        UIPasteboard.general.string = offer.code
                        copiedCode = offer.code
                    }
                    button("CANCEL") { sync.cancelPairing() }
                }
            }
            .padding(12)
            .background(Rectangle().fill(TEColors.cream))
        } else {
            button("PAIR A MAC") { sync.beginPairing() }
        }

        ForEach(sync.pairedMacs, id: \.deviceID) { mac in
            HStack(spacing: 8) {
                Rectangle()
                    .fill(TEColors.green)
                    .frame(width: 6, height: 6)
                Text(mac.name.uppercased())
                    .font(TEFonts.mono(10, weight: .medium))
                    .foregroundStyle(TEColors.darkGray)
                    .lineLimit(1)
                Spacer()
                Button {
                    sync.forget(mac)
                } label: {
                    Text("FORGET")
                        .font(TEFonts.mono(9, weight: .bold))
                        .foregroundStyle(TEColors.red)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 4)
                        .overlay(Rectangle().strokeBorder(TEColors.red, lineWidth: 1))
                }
                .accessibilityLabel("Forget \(mac.name)")
            }
        }
    }

    private func button(_ title: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(TEFonts.mono(11, weight: .bold))
                .foregroundStyle(TEColors.black)
                .frame(maxWidth: .infinity)
                .frame(height: 40)
                .background(Rectangle().strokeBorder(TEColors.black, lineWidth: 2))
        }
    }

    // MARK: - Setlists

    private var setlists: some View {
        VStack(spacing: 16) {
            // Older ones are still in the list of saved sessions
            ForEach(sync.receiver.received.prefix(8)) { received in
                if let session = sessionStore.savedSessions.first(where: { $0.id == received.sessionID }) {
                    VStack(alignment: .leading, spacing: 8) {
                        HStack {
                            VStack(alignment: .leading, spacing: 4) {
                                Text(session.name.uppercased())
                                    .font(TEFonts.mono(12, weight: .bold))
                                    .foregroundStyle(TEColors.black)
                                Text("\(session.channels.count) CH · \(session.songs.count) PRESETS")
                                    .font(TEFonts.mono(10, weight: .medium))
                                    .foregroundStyle(TEColors.midGray)
                            }

                            Spacer()

                            if session.id == sessionStore.currentSession.id {
                                Text("IS OPEN")
                                    .font(TEFonts.mono(10, weight: .bold))
                                    .foregroundStyle(TEColors.midGray)
                            } else {
                                Button {
                                    sessionToOpen = session
                                } label: {
                                    Text("OPEN")
                                        .font(TEFonts.mono(10, weight: .bold))
                                        .foregroundStyle(.white)
                                        .padding(.horizontal, 16)
                                        .padding(.vertical, 8)
                                        .background(TEColors.orange)
                                }
                                .accessibilityLabel("Open \(session.name)")
                            }
                        }

                        ForEach(received.problems + (sync.receiver.sessionProblems[received.sessionID] ?? []), id: \.self) { note($0, color: TEColors.red) }
                    }
                }
            }
        }
    }
}

// MARK: - Notice

/// Says in a status bar that a setlist arrived, where it cannot cover anything.
struct SetlistNotice: View {
    @State private var receiver = MacSync.shared.receiver

    var body: some View {
        if let name = receiver.arrivals.last {
            Text(receiver.arrivals.count > 1 ? "\(receiver.arrivals.count) NEW SETLISTS" : "NEW: \(name.uppercased())")
                .font(TEFonts.mono(9, weight: .bold))
                .foregroundStyle(TEColors.blue)
                .lineLimit(1)
                .layoutPriority(-1)
        }
    }
}
