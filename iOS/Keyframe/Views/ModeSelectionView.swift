import SwiftUI

/// Play stays first, even when a new setlist arrives. Nothing replaces the open session on its own.
struct ModeSelectionView: View {
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.dynamicTypeSize) private var typeSize
    @State private var hasPlayed = false
    @State private var showingRemoteMode = false
    @State private var showingLocalMode = false
    @State private var showingMacSync = false
    @State private var showingAppearance = false
    @State private var opensPlayAfterSheet = false
    @State private var sessionStore = SessionStore.shared
    @State private var sync = MacSync.shared

    var body: some View {
        GeometryReader { proxy in
            if let fold = StageDivision(proxy) {
                // Play and both setup buttons stay together on the lower or trailing display.
                let layout = fold.stacked ? AnyLayout(VStackLayout(spacing: fold.gap)) : AnyLayout(HStackLayout(spacing: fold.gap))
                layout {
                    ScrollView {
                        branding(wide: false, short: fold.stacked && fold.start < 240)
                            .padding(16)
                            .frame(maxWidth: .infinity, minHeight: fold.stacked ? fold.start : proxy.size.height)
                    }
                    .frame(width: fold.stacked ? nil : fold.start, height: fold.stacked ? fold.start : nil)
                    ScrollView {
                        let height = fold.stacked ? fold.end : proxy.size.height
                        modes(short: height < 374)
                            .padding(16)
                            .frame(maxWidth: .infinity, minHeight: height)
                    }
                }
                .scrollBounceBehavior(.basedOnSize)
            } else {
                let wide = proxy.size.width >= 850 && proxy.size.height > 440 && !typeSize.isAccessibilitySize
                let short = proxy.size.height < 470
                ScrollView {
                    let layout = wide ? AnyLayout(HStackLayout(spacing: 56)) : AnyLayout(VStackLayout(spacing: short ? 16 : 36))
                    layout {
                        branding(wide: wide, short: short)
                        modes(short: short)
                    }
                    .padding(.horizontal, wide ? 40 : 20)
                    .padding(.vertical, short ? 12 : 32)
                    .frame(maxWidth: 960)
                    .frame(maxWidth: .infinity, minHeight: proxy.size.height)
                }
                .scrollBounceBehavior(.basedOnSize)
            }
        }
        .background(ThemeColors.stage.windowBackground.ignoresSafeArea())
        .preferredColorScheme(ThemeColors.stage.scheme)
        .onChange(of: scenePhase) { _, phase in
            // After returning from Edit, backgrounding must still save live plugin changes.
            guard hasPlayed, !showingLocalMode else { return }
            if phase == .background { PerformanceCoordinator.shared.saveForBackground() }
            if phase == .active { AudioEngine.shared.recoverIfNeeded() }
        }
        .fullScreenCover(isPresented: $showingLocalMode) {
            PlayerEntry { hasPlayed = true }
        }
        .fullScreenCover(isPresented: $showingRemoteMode) {
            RemoteModeView()
        }
        .sheet(isPresented: $showingAppearance) { AppearanceSheet() }
        .sheet(isPresented: $showingMacSync, onDismiss: {
            guard opensPlayAfterSheet else { return }
            opensPlayAfterSheet = false
            showingLocalMode = true
        }) {
            MacSyncSheet { session in
                let coordinator = PerformanceCoordinator.shared
                if coordinator.isReady {
                    coordinator.loadSession(session)
                } else {
                    coordinator.prepareSession(session)
                }
                showingMacSync = false
                opensPlayAfterSheet = true
            }
        }
    }

    private func branding(wide: Bool, short: Bool) -> some View {
        VStack(alignment: wide ? .leading : .center, spacing: 12) {
            if short || typeSize.isAccessibilitySize {
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 18) {
                        KeyframeWordmark()
                        appearanceButton
                    }
                    VStack(spacing: 10) {
                        KeyframeWordmark()
                        appearanceButton
                    }
                }
            } else {
                KeyframeWordmark()
                Text("Version \(Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "1.1")")
                    .panelFont(.footnote.monospacedDigit())
                    .foregroundStyle(ThemeColors.stage.secondaryText)
                appearanceButton
            }
        }
        .frame(maxWidth: wide ? 260 : .infinity, alignment: wide ? .leading : .center)
    }

    private func modes(short: Bool) -> some View {
        VStack(spacing: short ? 8 : 12) {
            ModeButton(icon: "play.fill", title: "Play", subtitle: sessionStore.currentSession.name,
                       primary: true, compact: short) {
                showingLocalMode = true
            }
            .accessibilityIdentifier("home.play")
            ModeButton(icon: "laptopcomputer.and.ipad", title: "Mac setlists", subtitle: macSyncSubtitle,
                       compact: short) {
                showingMacSync = true
            }
            .accessibilityIdentifier("home.sync")
            ModeButton(icon: "slider.vertical.3", title: "Remote control",
                       subtitle: "Control Keyframe on another device", compact: short) {
                showingRemoteMode = true
            }
            .accessibilityIdentifier("home.remote")
        }
        .frame(maxWidth: typeSize.isAccessibilitySize ? 760 : 480)
    }

    private var appearanceButton: some View {
        Button { showingAppearance = true } label: {
            HStack(spacing: 8) {
                Image(systemName: "paintpalette")
                    .foregroundStyle(ThemeColors.stage.accentInk)
                    .dynamicTypeSize(...DynamicTypeSize.xxxLarge)
                Text(ThemeLibrary.shared.selected.name)
                    .lineLimit(1)
                    .minimumScaleFactor(0.85)
                Image(systemName: "chevron.down").panelFont(.caption2.weight(.bold))
                    .dynamicTypeSize(...DynamicTypeSize.xxxLarge)
            }
            .panelFont(.subheadline.weight(.semibold))
            .foregroundStyle(ThemeColors.stage.primaryText)
            .padding(.horizontal, 12)
            .frame(minHeight: 44)
            .stagePanel(radius: 9)
            .contentShape(Rectangle())
        }
        .buttonStyle(PressFeedback())
        .accessibilityLabel("Appearance")
        .accessibilityValue(ThemeLibrary.shared.selected.name + ", " + ThemeLibrary.shared.mode.rawValue)
        .accessibilityIdentifier("home.appearance")
    }

    private var macSyncSubtitle: String {
        if let name = sync.receiver.arrivals.last {
            return sync.receiver.arrivals.count > 1 ? "\(sync.receiver.arrivals.count) new setlists" : "New setlist · \(name)"
        }
        guard let date = sync.receiver.lastSync else {
            return sync.pairedMacs.isEmpty ? "Pair a Mac to receive setlists" : "Paired · Waiting for a setlist"
        }
        return "Last sync \(date.formatted(.relative(presentation: .named)))"
    }
}

/// A slow audio driver must not trap the performer between Home and Play.
private struct PlayerEntry: View {
    let onEnter: () -> Void
    @State private var audio = AudioEngine.shared
    @State private var waiting = false
    @State private var leaving = false
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        if audio.isPreparedForPlay && !leaving {
            PerformanceView().onAppear(perform: onEnter)
        } else {
            ZStack {
                ThemeColors.stage.windowBackground.ignoresSafeArea()
                if waiting {
                    VStack(spacing: 20) {
                        ProgressView("Starting audio…")
                            .tint(ThemeColors.stage.accentInk)
                        Button("Back") {
                            leaving = true
                            audio.cancelPreparingForPlay()
                            dismiss()
                        }
                        .buttonStyle(PanelButtonStyle(.live))
                        .accessibilityIdentifier("startup.back")
                    }
                }
            }
            .preferredColorScheme(ThemeColors.stage.scheme)
            .task {
                audio.prepareForPlay()
                // A normal startup finishes during the presentation animation.
                do { try await Task.sleep(for: .milliseconds(300)) } catch { return }
                waiting = true
            }
        }
    }
}

private struct MacSyncSheet: View {
    let onOpen: (Session) -> Void
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(spacing: 0) {
            EditorHeader(title: "Mac setlists") { dismiss() }
            ScrollView {
                MacSyncSection(onOpen: onOpen)
                    .padding(20)
            }
        }
        .background(ThemeColors.setup.windowBackground)
        .preferredColorScheme(ThemeColors.setup.scheme)
    }
}

private struct ModeButton: View {
    @Environment(\.dynamicTypeSize) private var typeSize
    let icon: String
    let title: String
    let subtitle: String
    var primary = false
    var compact = false
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 16) {
                if !typeSize.isAccessibilitySize {
                    Image(systemName: icon)
                        .panelFont(.system(size: compact ? 21 : 25, weight: .medium))
                        .frame(width: 36)
                        .accessibilityHidden(true)
                }
                VStack(alignment: .leading, spacing: 4) {
                    Text(title)
                        .panelFont((compact ? Font.headline : .title2).weight(.bold))
                    Text(subtitle)
                        .panelFont(compact ? .footnote : .subheadline)
                        .foregroundStyle(primary ? ThemeColors.stage.accentText : ThemeColors.stage.secondaryText)
                        .lineLimit(typeSize.isAccessibilitySize ? 4 : 2)
                }
                Spacer(minLength: 0)
                if !typeSize.isAccessibilitySize {
                    Image(systemName: "chevron.right")
                        .panelFont(.subheadline.bold())
                        .accessibilityHidden(true)
                }
            }
            .foregroundStyle(primary ? ThemeColors.stage.accentText : ThemeColors.stage.primaryText)
            .padding(.horizontal, typeSize.isAccessibilitySize ? 14 : 20)
            .padding(.vertical, compact ? 10 : 22)
            .frame(maxWidth: .infinity, minHeight: compact ? 60 : 102)
            .stagePanel(primary ? ThemeColors.stage.accent : ThemeColors.stage.sectionBackground, radius: 16)
        }
        .buttonStyle(PressFeedback())
    }
}

#Preview { ModeSelectionView() }
