import SwiftUI
import UniformTypeIdentifiers

struct BackingTrackView: View {
    @Binding var backingTrack: BackingTrack?
    @EnvironmentObject private var audioEngine: MacAudioEngine
    @ObservedObject private var theme = ThemeProvider.shared
    @State private var showingFilePicker = false
    @State private var isExpanded = true
    @State private var removing = false
    @State private var error: String?
    private var colors: ThemeColors { theme.colors }
    private var isLoaded: Bool {
        backingTrack != nil && audioEngine.currentBackingTrack?.id == backingTrack?.id
    }

    var body: some View {
        DisclosureGroup(isExpanded: $isExpanded) {
            if let track = backingTrack {
                editor(Binding(get: { backingTrack ?? track }, set: { value in
                    if backingTrack?.id == value.id { backingTrack = value }
                }))
            } else {
                HStack {
                    Text("No audio file selected").foregroundStyle(colors.secondaryText)
                    Spacer()
                    Button("Add track…", systemImage: "plus") { showingFilePicker = true }
                        .buttonStyle(MacButtonStyle(colors))
                }.padding(.top, 10)
            }
        } label: {
            Label("Backing track", systemImage: "waveform").panelFont(.headline)
        }
        .foregroundStyle(colors.primaryText)
        .macPanel(colors)
        .macAppearance(colors)
        .fileImporter(isPresented: $showingFilePicker, allowedContentTypes: [.audio], allowsMultipleSelection: false,
                      onCompletion: handleFileSelection)
        .alert("Remove track?", isPresented: $removing) {
            Button("Cancel", role: .cancel) {}
            Button("Remove", role: .destructive) {
                if isLoaded { audioEngine.unloadBackingTrack() }
                backingTrack = nil
            }
        } message: { Text("The original audio file will stay on your Mac.") }
        .alert("Couldn’t open the track", isPresented: Binding(get: { error != nil }, set: { if !$0 { error = nil } })) {
            Button("OK", role: .cancel) {}
        } message: { Text(error ?? "") }
    }

    private func editor(_ track: Binding<BackingTrack>) -> some View {
        VStack(alignment: .leading, spacing: 13) {
            HStack(spacing: 8) {
                Text(track.wrappedValue.name).fontWeight(.semibold).lineLimit(1).truncationMode(.middle)
                    .help(track.wrappedValue.name)
                Spacer()
                Button("Replace…") { showingFilePicker = true }.buttonStyle(MacButtonStyle(colors))
                Button { removing = true } label: { Image(systemName: "trash") }
                    .buttonStyle(MacButtonStyle(colors, .danger)).accessibilityLabel("Remove track")
            }
            if isLoaded {
                playback
                if !audioEngine.isRunning {
                    Text("Start the audio engine to play this track.").foregroundStyle(colors.warning)
                }
            } else {
                Label("Track unavailable. Choose Replace to locate the file.", systemImage: "exclamationmark.triangle")
                    .foregroundStyle(colors.warning)
            }
            level("Volume", track.volume)
            Divider()
            Toggle("Play when the preset starts", isOn: track.autoStart)
            Toggle("Loop playback", isOn: track.loopEnabled)
            Toggle("Stereo split", isOn: track.isStereoSplit)
            if track.wrappedValue.isStereoSplit {
                level("Click · left", track.clickVolume)
                level("Music · right", track.musicVolume)
            }
        }
        .toggleStyle(.checkbox)
        .padding(.top, 12)
    }

    private var playback: some View {
        HStack(spacing: 10) {
            Button { audioEngine.toggleBackingTrackPlayback() } label: {
                Image(systemName: audioEngine.isBackingTrackPlaying ? "pause.fill" : "play.fill")
            }
            .accessibilityLabel(audioEngine.isBackingTrackPlaying ? "Pause" : "Play")
            .disabled(!audioEngine.isRunning)
            Button { audioEngine.stopBackingTrack() } label: { Image(systemName: "stop.fill") }
                .accessibilityLabel("Stop")
            Slider(value: Binding(
                get: { audioEngine.backingTrackPosition },
                set: { audioEngine.seekBackingTrack(to: $0) }
            ), in: 0...max(audioEngine.backingTrackDuration, 1)) { Text("Playback position") }.labelsHidden()
            Text("\(formatTime(audioEngine.backingTrackPosition)) / \(formatTime(audioEngine.backingTrackDuration))")
                .monospacedDigit()
        }.buttonStyle(MacButtonStyle(colors))
    }

    private func level(_ title: String, _ value: Binding<Float>) -> some View {
        HStack {
            Text(title).frame(width: 88, alignment: .leading)
            Slider(value: value, in: 0...1) { Text(title) }.labelsHidden()
            Text("\(Int((value.wrappedValue * 100).rounded()))%")
                .monospacedDigit().frame(width: 40, alignment: .trailing)
        }
    }

    private func handleFileSelection(_ result: Result<[URL], Error>) {
        do {
            guard let url = try result.get().first else { return }
            let scoped = url.startAccessingSecurityScopedResource()
            defer { if scoped { url.stopAccessingSecurityScopedResource() } }
            let bookmark = try url.bookmarkData(options: .withSecurityScope,
                includingResourceValuesForKeys: nil, relativeTo: nil)
            let track = BackingTrack(name: url.lastPathComponent, fileBookmark: bookmark, filePath: url.path)
            guard audioEngine.loadBackingTrack(track) else {
                error = "Check that this is a readable audio file and try again."
                return
            }
            backingTrack = track
        } catch CocoaError.userCancelled {
            return
        } catch {
            self.error = error.localizedDescription
        }
    }

    private func formatTime(_ seconds: Double) -> String {
        let time = Int(seconds)
        return String(format: "%d:%02d", time / 60, time % 60)
    }
}

struct WaveformView: View {
    @Environment(\.colorScheme) private var scheme
    let samples: [Float]

    var body: some View {
        let trace = ThemeColors(isDarkMode: scheme == .dark).accentInk
        Canvas { context, size in
            guard size.width >= 1, !samples.isEmpty else { return }
            let step = max(1, samples.count / Int(size.width))
            let middle = size.height / 2
            var path = Path()
            path.move(to: CGPoint(x: 0, y: middle))
            for i in stride(from: 0, to: samples.count, by: step) {
                let x = CGFloat(i) * size.width / CGFloat(max(samples.count - 1, 1))
                path.addLine(to: CGPoint(x: x, y: middle - CGFloat(samples[i]) * middle))
            }
            context.stroke(path, with: .color(trace), lineWidth: 1)
        }.accessibilityLabel("Audio waveform")
    }
}
