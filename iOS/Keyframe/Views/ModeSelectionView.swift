import SwiftUI

/// The first screen: play here, get setlists from a Mac, or control another device.
struct ModeSelectionView: View {
    @State private var showingRemoteMode = false
    @State private var showingLocalMode = false
    @State private var logoScale: CGFloat = 0.8
    @State private var showingMacSync = false
    @State private var opensPlayAfterSheet = false
    @State private var sessionStore = SessionStore.shared
    @State private var sync = MacSync.shared

    var body: some View {
        ZStack {
            TEColors.black.ignoresSafeArea()

            VStack(spacing: 40) {
                Spacer()

                // Logo
                VStack(spacing: 12) {
                    Text("KEYFRAME")
                        .font(TEFonts.display(36, weight: .black))
                        .foregroundStyle(TEColors.cream)
                        .tracking(6)
                        .scaleEffect(logoScale)

                    Rectangle()
                        .fill(TEColors.orange)
                        .frame(width: 140, height: 4)
                }

                Spacer()

                // Mode buttons
                VStack(spacing: 20) {
                    ModeButton(
                        icon: "pianokeys",
                        title: "PLAY",
                        subtitle: sessionStore.currentSession.name,
                        color: TEColors.orange
                    ) {
                        showingLocalMode = true
                    }

                    ModeButton(
                        icon: "arrow.down.circle",
                        title: "MAC SETLISTS",
                        subtitle: macSyncSubtitle,
                        color: TEColors.cream
                    ) {
                        showingMacSync = true
                    }

                    ModeButton(
                        icon: "slider.horizontal.3",
                        title: "REMOTE CONTROL",
                        subtitle: "Control Keyframe on another device",
                        color: TEColors.cream
                    ) {
                        showingRemoteMode = true
                    }
                }
                .frame(maxWidth: 560)
                .padding(.horizontal, 24)

                Spacer()

                // Version
                Text("v\(Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "")")
                    .font(TEFonts.mono(10, weight: .regular))
                    .foregroundStyle(TEColors.midGray)
                    .padding(.bottom, 20)
            }
        }
        .preferredColorScheme(.dark)
        .onAppear {
            withAnimation(.easeOut(duration: 0.5)) {
                logoScale = 1.0
            }
        }
        .fullScreenCover(isPresented: $showingLocalMode) {
            PerformanceView()
        }
        .fullScreenCover(isPresented: $showingRemoteMode) {
            RemoteModeView()
        }
        .sheet(isPresented: $showingMacSync, onDismiss: {
            guard opensPlayAfterSheet else { return }
            opensPlayAfterSheet = false
            showingLocalMode = true
        }) {
            MacSyncSheet { session in
                // Nothing plays yet, so the performance screen loads it when it opens
                PerformanceCoordinator.shared.prepareSession(session)
                showingMacSync = false
                opensPlayAfterSheet = true
            }
        }
    }

    private var macSyncSubtitle: String {
        if let name = sync.receiver.arrivals.last {
            return sync.receiver.arrivals.count > 1 ? "\(sync.receiver.arrivals.count) new setlists" : "New: \(name)"
        }
        guard let date = sync.receiver.lastSync else {
            return sync.pairedMacs.isEmpty ? "Pair your Mac to get started" : "Nothing received yet"
        }
        return "Last sync \(date.formatted(.relative(presentation: .named)))"
    }
}

/// The Mac sync settings on their own.
private struct MacSyncSheet: View {
    let onOpen: (Session) -> Void

    @Environment(\.dismiss) private var dismiss

    var body: some View {
        ScrollView {
            VStack(alignment: .trailing, spacing: 16) {
                Button("DONE") { dismiss() }
                    .font(TEFonts.mono(12, weight: .bold))
                    .foregroundStyle(TEColors.black)
                    .frame(minWidth: 44, minHeight: 44)
                MacSyncSection(onOpen: onOpen)
            }
            .padding(20)
        }
        .background(TEColors.cream)
        .preferredColorScheme(.light)
    }
}

// MARK: - Mode Button

struct ModeButton: View {
    let icon: String
    let title: String
    let subtitle: String
    let color: Color
    let action: () -> Void

    @State private var isPressed = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 20) {
                // Icon
                Image(systemName: icon)
                    .font(.system(size: 28, weight: .medium))
                    .foregroundStyle(color)
                    .frame(width: 50)

                // Text
                VStack(alignment: .leading, spacing: 4) {
                    Text(title)
                        .font(TEFonts.mono(16, weight: .bold))
                        .foregroundStyle(TEColors.cream)

                    Text(subtitle)
                        .font(TEFonts.mono(11, weight: .regular))
                        .foregroundStyle(TEColors.midGray)
                        .lineLimit(2)
                }

                Spacer()

                // Arrow
                Image(systemName: "chevron.right")
                    .font(.system(size: 14, weight: .bold))
                    .foregroundStyle(TEColors.midGray)
            }
            .padding(.horizontal, 24)
            .padding(.vertical, 20)
            .background(TEColors.darkGray.opacity(0.3))
            .overlay(
                Rectangle()
                    .strokeBorder(color.opacity(0.5), lineWidth: 2)
            )
            .scaleEffect(isPressed ? 0.98 : 1.0)
        }
        .buttonStyle(.plain)
        .simultaneousGesture(
            DragGesture(minimumDistance: 0)
                .onChanged { _ in isPressed = true }
                .onEnded { _ in isPressed = false }
        )
    }
}

// MARK: - Preview

#Preview {
    ModeSelectionView()
}
