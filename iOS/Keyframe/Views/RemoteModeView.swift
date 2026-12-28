import SwiftUI

/// Reserve space for the master. When a whole bank fits with a modest
/// change to the split, avoid leaving the last strip behind the master.
enum RemoteMixerLayout {
    static func width(available: CGFloat, channels: Int) -> CGFloat {
        guard channels > 0 else { return min(198, max(88, available * 0.2)) }
        let strips = CGFloat(channels + 1)
        let sideBySide = min(available * 0.49, 8 + strips * 208)
        let minimum = 8 + strips * 86
        // Up to six channels fit across a landscape iPad at stage size.
        // Leave room for three columns of pads where the window allows.
        guard channels <= 6, minimum <= available * 0.60 else { return sideBySide }
        let limit = max(minimum, min(available * 0.60, available - 516))
        return max(sideBySide, min(limit, 8 + strips * 104))
    }

    static func stripWidth(bankWidth: CGFloat, channels: Int) -> CGFloat {
        guard channels > 0 else { return max(64, bankWidth - 16) }
        // In a short, narrow iPad window, keep a whole channel beside the master.
        if bankWidth < 216 { return max(78, (bankWidth - 24) / 2) }
        return MixerStripLayout(available: bankWidth, count: channels + 1,
                                minimum: channels <= 6 ? 78 : 96, maximum: 200).width
    }
}

/// A remote uses the same pad, mute and fader language as the host. The master stays in
/// reach while the channel bank scrolls, including on older hosts that only send a master.
struct RemoteModeView: View {
    @StateObject private var remote = KeyframeRemote.shared
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(spacing: 0) {
            header
            if case .connected = remote.connectionState {
                performance
                #if DEBUG && targetEnvironment(simulator)
                if Walkthrough.scenario == "probe" { Walkthrough.OutputProbe(stereo: true) }
                #endif
            } else {
                connection
            }
        }
        .foregroundStyle(ThemeColors.stage.primaryText)
        .background(ThemeColors.stage.windowBackground.ignoresSafeArea())
        .preferredColorScheme(ThemeColors.stage.scheme)
        .onAppear {
            #if DEBUG && targetEnvironment(simulator)
            if Walkthrough.enabled {
                Walkthrough.populateRemote(remote)
                return
            }
            #endif
            remote.startSearching()
        }
        .onDisappear {
            remote.disconnect()
            #if DEBUG && targetEnvironment(simulator)
            if Walkthrough.scenario == "probe" { KeyframeRemoteHost.shared.stopAdvertising() }
            #endif
        }
    }

    private var header: some View {
        HStack(spacing: 12) {
            if case .connected(let name) = remote.connectionState {
                Image(systemName: "antenna.radiowaves.left.and.right")
                    .foregroundStyle(ThemeColors.stage.success)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 2) {
                    Text("Controlling \(name)")
                        .panelFont(.footnote.weight(.medium))
                        .foregroundStyle(ThemeColors.stage.secondaryText)
                    if let preset = activePreset {
                        Text([preset.songName, preset.name].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " · "))
                            .panelFont(.headline)
                    } else {
                        Text("Remote control").panelFont(.headline)
                    }
                }
                .accessibilityElement(children: .combine)
            } else {
                KeyframeMark()
                Text("Remote control").panelFont(.headline)
            }
            Spacer(minLength: 0)
            Button("Exit") { dismiss() }
                .buttonStyle(PanelButtonStyle(.live))
                .accessibilityLabel("Exit remote control")
                .accessibilityIdentifier("remote.exit")
                .fixedSize(horizontal: true, vertical: false)
        }
        .dynamicTypeSize(...DynamicTypeSize.xxLarge)
        .lineLimit(1)
        .avoidingWindowControls()
        .padding(.horizontal, 16)
        .padding(.vertical, 8)
        .background(ThemeColors.stage.sectionBackground)
        .overlay(alignment: .bottom) { ThemeColors.stage.border.frame(height: 1) }
    }

    private var connection: some View {
        GeometryReader { proxy in
            ScrollView {
                VStack(spacing: 18) {
                    switch remote.connectionState {
                    case .disconnected:
                        connectMessage("No device connected", icon: "personalhotspot.slash")
                        searchButton("Find a device")
                    case .searching, .found:
                        if remote.discoveredHosts.isEmpty {
                            ProgressView().tint(ThemeColors.stage.accentInk)
                            connectMessage("Looking for Keyframe")
                        } else {
                            Text("Choose a device").panelFont(.title2.bold())
                            ForEach(remote.discoveredHosts) { host in
                                Button {
                                    remote.connect(to: host)
                                } label: {
                                    HStack(spacing: 14) {
                                        Image(systemName: "hifispeaker.2").foregroundStyle(ThemeColors.stage.secondaryText)
                                        Text(host.name).panelFont(.headline).multilineTextAlignment(.leading)
                                        Spacer(minLength: 0)
                                        Label("Connect", systemImage: "arrow.right")
                                            .panelFont(.subheadline.bold())
                                            .foregroundStyle(ThemeColors.stage.accentInk)
                                            .fixedSize()
                                    }
                                    .padding(18)
                                    .stagePanel()
                                }
                                .buttonStyle(PressFeedback())
                                .accessibilityLabel("Connect to \(host.name)")
                                .accessibilityIdentifier("remote.host.\(host.id)")
                            }
                        }
                    case .connecting(let name):
                        ProgressView().tint(ThemeColors.stage.accentInk)
                        Text("Connecting to \(name)…").panelFont(.title2.bold())
                    case .error(let message):
                        connectMessage(message, icon: "wifi.exclamationmark")
                        searchButton("Search again")
                    case .connected: EmptyView()
                    }
                }
                .multilineTextAlignment(.center)
                .padding(24)
                .frame(maxWidth: 510)
                .frame(maxWidth: .infinity, minHeight: proxy.size.height)
            }
            .scrollBounceBehavior(.basedOnSize)
        }
    }

    @ViewBuilder
    private func connectMessage(_ title: String, icon: String? = nil) -> some View {
        if let icon {
            Image(systemName: icon).panelFont(.largeTitle).foregroundStyle(ThemeColors.stage.accentInk)
        }
        Text(title).panelFont(.title2.bold())
        Text("Open Keyframe on the other device and join the same Wi-Fi network. On an iPhone or iPad, choose Play to make it visible here.")
            .panelFont(.body)
            .foregroundStyle(ThemeColors.stage.secondaryText)
            .fixedSize(horizontal: false, vertical: true)
    }

    private func searchButton(_ title: String) -> some View {
        Button(title) {
            remote.disconnect()
            remote.startSearching()
        }
        .buttonStyle(PanelButtonStyle(.lit))
        .accessibilityIdentifier("remote.search")
    }

    private var activePreset: RemotePreset? {
        remote.activePresetIndex.flatMap { remote.presets[safe: $0] }
    }

    private var performance: some View {
        GeometryReader { proxy in
            let size = proxy.size
            let stacked = !remote.channels.isEmpty && size.height > size.width && size.width < 1_100
            if stacked {
                VStack(spacing: 0) {
                    presets
                    mixer
                        .frame(height: min(size.height * 0.55, max(270, size.height * 0.39)))
                }
            } else {
                HStack(spacing: 0) {
                    presets
                    mixer
                        .frame(width: RemoteMixerLayout.width(available: size.width, channels: remote.channels.count))
                }
            }
        }
    }

    @ViewBuilder
    private var presets: some View {
        if remote.presets.isEmpty {
            ContentUnavailableView("No presets", systemImage: "square.grid.2x2",
                                   description: Text("Open presets on the other device. On Mac, add sections in Songs."))
        } else {
            let titles = PresetTitles(remote.presets.lazy.map(\.songName))
            PerformanceGrid(items: remote.presets, active: activePreset?.id) { index, preset in
                let key = preset.musicalKey
                let selected = remote.activePresetIndex == index
                Button {
                    UIImpactFeedbackGenerator(style: .medium).impactOccurred()
                    remote.selectPreset(at: index)
                } label: {
                    PresetPad(number: index + 1, title: titles.heading(preset.name, in: preset.songName),
                              key: key, bpm: preset.bpm, isActive: selected)
                }
                .buttonStyle(PressFeedback())
                .accessibilityLabel([preset.songName, preset.name, preset.spokenKey, preset.bpm.map { "\($0) BPM" }]
                    .compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: ", "))
                .accessibilityAddTraits(selected ? .isSelected : [])
                .accessibilityIdentifier("remote.preset.\(index + 1)")
            }
        }
    }

    private var mixer: some View {
        GeometryReader { proxy in
            let compact = proxy.size.height < 340
            let width = RemoteMixerLayout.stripWidth(bankWidth: proxy.size.width, channels: remote.channels.count)
            HStack(spacing: 8) {
                if !remote.channels.isEmpty {
                    ScrollView(.horizontal) {
                        HStack(spacing: 8) {
                            ForEach(Array(remote.channels.enumerated()), id: \.element.id) { index, channel in
                                RemoteLayerStrip(
                                    channel: channel, number: index + 1, compact: compact,
                                    volume: Binding(
                                        get: { current(channel).volume },
                                        set: { remote.setChannelVolume($0, channelID: channel.id) }
                                    ),
                                    pan: Binding(
                                        get: { current(channel).pan },
                                        set: { remote.setChannelPan($0, channelID: channel.id) }
                                    ),
                                    onToggleMute: {
                                        remote.setChannelMuted(!current(channel).isMuted, channelID: channel.id)
                                    }
                                )
                                .frame(width: width)
                            }
                        }
                        .scrollTargetLayout()
                        .background(LiveScrollTouches())
                    }
                    .scrollTargetBehavior(.viewAligned(limitBehavior: .never))
                    .scrollBounceBehavior(.basedOnSize)
                    .scrollIndicatorsFlash(onAppear: true)
                }
                VStack(spacing: 10) {
                    Text("Master")
                        .panelFont(.headline)
                        .lineLimit(1)
                        .minimumScaleFactor(0.75)
                    VerticalFader(value: Binding(get: { remote.masterVolume }, set: remote.setMasterVolume),
                                  label: "Master volume", accent: ThemeColors.stage.signalFill)
                        .accessibilityIdentifier("remote.master")
                    Text("\(Int((remote.masterVolume * 100).rounded()))%")
                        .font(TEFonts.mono(16, weight: .bold))
                        .accessibilityHidden(true)
                }
                .padding(10)
                .frame(width: width)
                .stagePanel(ThemeColors.stage.controlBackground)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .dynamicTypeSize(...DynamicTypeSize.xxLarge)
            .padding(.horizontal, 8)
            .padding(.vertical, compact ? 6 : 14)
        }
    }

    private func current(_ channel: RemoteChannel) -> RemoteChannel {
        remote.channels.first { $0.id == channel.id } ?? channel
    }
}

private struct RemoteLayerStrip: View {
    let channel: RemoteChannel
    let number: Int
    let compact: Bool
    @Binding var volume: Float
    @Binding var pan: Float
    let onToggleMute: () -> Void

    private var accent: Color { channel.kind == .audioInput ? ThemeColors.stage.input : ThemeColors.stage.accentInk }
    private func panLabel(compact: Bool = false) -> String {
        let percent = Int((abs(pan) * 100).rounded())
        if percent == 0 { return compact ? "C" : "Center" }
        let direction = pan < 0 ? "L" : "R"
        return compact ? "\(direction)\(percent)" : "\(direction) \(percent)"
    }

    var body: some View {
        VStack(spacing: compact ? 2 : 8) {
            if !compact {
                Label(String(format: "%02d", number), systemImage: channel.kind == .audioInput ? "waveform" : "pianokeys")
                    .font(TEFonts.mono(12, weight: .semibold))
                    .foregroundStyle(accent)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            Text(channel.name)
                .panelFont((compact ? Font.footnote : .subheadline).weight(.semibold))
                .lineLimit(2, reservesSpace: true)
                .minimumScaleFactor(0.85)
                .frame(maxWidth: .infinity, alignment: .leading)
            VerticalFader(value: $volume, label: "\(channel.name) volume",
                          accent: channel.kind == .audioInput ? ThemeColors.stage.inputFill : ThemeColors.stage.railFill)
                .accessibilityIdentifier("remote.layer.\(number).level")
            Text("\(Int((volume * 100).rounded()))%")
                .font(TEFonts.mono(compact ? 13 : 16, weight: .bold))
                .accessibilityHidden(true)
            if !compact {
                ViewThatFits(in: .horizontal) {
                    Text("Pan · \(panLabel())")
                    Text("Pan \(panLabel(compact: true))")
                        .minimumScaleFactor(0.85)
                }
                .panelFont(.caption.monospacedDigit())
                .foregroundStyle(ThemeColors.stage.secondaryText)
                .lineLimit(1)
                .accessibilityHidden(true)
            }
            Slider(value: $pan, in: -1...1)
                .tint(accent)
                .frame(minHeight: 44)
                .accessibilityLabel("\(channel.name) pan")
                .accessibilityValue(panLabel())
                .accessibilityIdentifier("remote.layer.\(number).pan")
            MuteButton(name: channel.name, isMuted: channel.isMuted, action: onToggleMute)
                .accessibilityIdentifier("remote.layer.\(number).mute")
        }
        .padding(8)
        .stagePanel()
    }
}

#Preview { RemoteModeView() }
