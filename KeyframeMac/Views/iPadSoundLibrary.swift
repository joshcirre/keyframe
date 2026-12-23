import AppKit
import AVFoundation
import KeyframeKit
import Observation

/// A read-only view of the iPad's published inventory. The user grants this
/// sandbox access to Keyframe's folder once. No iPad plug-ins run on the Mac.
@MainActor @Observable
final class IPadSoundLibrary {
    private(set) var devices: [DeviceInventory] = []
    private(set) var folder: URL?
    private(set) var reading = false
    private(set) var message: String?
    private(set) var playing: UUID?

    @ObservationIgnored private var request = UUID()
    @ObservationIgnored private var player: AVAudioPlayer?
    @ObservationIgnored private var playback: Task<Void, Never>?
    @ObservationIgnored private let defaults: UserDefaults
    private static let key = "KeyframeSoundsFolder"

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    func reopen() async {
        if let folder { await read(folder); return }
        guard let bookmark = defaults.data(forKey: Self.key) else { return }
        do {
            var stale = false
            let folder = try URL(resolvingBookmarkData: bookmark, options: [.withSecurityScope, .withoutUI],
                                 relativeTo: nil, bookmarkDataIsStale: &stale)
            await read(folder, remember: stale)
        } catch { message = "Choose your Keyframe folder again to reconnect." }
    }

    func chooseFolder() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.message = "In iCloud Drive, select the Keyframe folder that contains Devices and Sounds."
        panel.prompt = "Use Keyframe folder"
        panel.begin { [weak self] result in
            guard result == .OK, let folder = panel.url else { return }
            Task { await self?.read(folder, remember: true) }
        }
    }

    private nonisolated static func access<T>(_ folder: URL, _ operation: (CloudFolder) throws -> T) rethrows -> T {
        let granted = folder.startAccessingSecurityScopedResource()
        defer { if granted { folder.stopAccessingSecurityScopedResource() } }
        return try operation(CloudFolder(directory: folder))
    }

    func read(_ url: URL, remember: Bool = false) async {
        stop()
        reading = true
        message = nil
        let token = UUID()
        request = token
        defer { if request == token { reading = false } }
        do {
            let result = try await Task.detached(priority: .userInitiated) {
                try Self.access(url) { folder -> (Library.Contents<DeviceInventory>, Data?) in
                    let contents = try folder.devices()
                    let bookmark = remember && !contents.items.isEmpty
                        ? try? url.bookmarkData(options: [.withSecurityScope, .securityScopeAllowOnlyReadAccess],
                                                includingResourceValuesForKeys: nil, relativeTo: nil) : nil
                    return (contents, bookmark)
                }
            }.value
            guard request == token else { return }
            let (contents, bookmark) = result
            guard !contents.items.isEmpty else {
                message = contents.problems.first ?? "No iPad report here. Open Mac setlists on your iPad, then choose Keyframe in iCloud Drive."
                return
            }
            if remember {
                defaults.set(bookmark, forKey: Self.key)
                if bookmark == nil { message = "This folder is available until you close the app." }
            }
            folder = url
            devices = contents.items.sorted { $0.publishedAt > $1.publishedAt }
            if let issue = contents.problems.first { message = issue }
        } catch {
            if request == token { message = error.localizedDescription }
        }
    }

    func forget() {
        request = UUID()
        stop()
        reading = false
        devices = []
        folder = nil
        message = nil
        defaults.removeObject(forKey: Self.key)
    }

    func details(_ report: PluginSounds, device: UUID) async throws -> PluginSounds {
        guard report.separate == true, let folder else { return report }
        return try await Task.detached(priority: .userInitiated) {
            try Self.access(folder) { try $0.loadSounds(report, device: device) }
        }.value
    }

    func stop() {
        playback?.cancel()
        playback = nil
        player?.stop()
        player = nil
        playing = nil
    }

    func audio(_ clip: UUID, unit: String, device: DeviceInventory) async throws -> Data {
        guard let folder else { throw LibraryError("Connect the Keyframe folder first.") }
        return try await Task.detached(priority: .userInitiated) {
            try Self.access(folder) { cloud in
                let file = try cloud.audition(clip, plugin: unit, device: device)
                return try Data(contentsOf: file)
            }
        }.value
    }

    func listen(_ clip: UUID, unit: String, device: DeviceInventory) {
        let pause = playing == clip
        stop()
        guard !pause else { return }
        message = nil
        playing = clip
        playback = Task {
            defer { if !Task.isCancelled { stop() } }
            do {
                let data = try await audio(clip, unit: unit, device: device)
                try Task.checkCancellation()
                let player = try AVAudioPlayer(data: data)
                player.volume = 0.5
                self.player = player
                guard player.play() else { throw LibraryError("This preview couldn't play. Check the Mac audio output.") }
                try await Task.sleep(for: .seconds(player.duration))
            } catch {
                if !Task.isCancelled { message = error.localizedDescription }
            }
        }
    }
}

struct IPadPatchDraft {
    var voice: SoundPatch.Voice?
    var preset: PluginSounds.Preset?
    var edits: [String: Double] = [:]

    var isEmpty: Bool { voice == nil && preset == nil && edits.isEmpty }

    /// No preview IDs, raw AU states or sandbox URLs belong in a song.
    func patch(for plugin: DeviceInventory.Plugin, report: PluginSounds?) throws -> SoundPatch {
        guard plugin.kind == .instrument else { throw LibraryError("Choose an instrument.") }
        let controls = edits.keys.sorted().compactMap { path in
            edits[path].map { SoundPatch.Control(path: path, value: $0) }
        }
        let patch = SoundPatch(voice: voice, preset: preset?.name, number: preset?.number,
                               parameters: controls.isEmpty ? nil : controls)
        try patch.validate(plugin: plugin.id)
        if let report {
            guard report.plugin == plugin.id else { throw LibraryError("Choose a sound from this plug-in.") }
            try report.validate(patch)
        } else if voice == nil { throw LibraryError("Scan the plug-in on your iPad first.") }
        return patch
    }

    func element(for plugin: DeviceInventory.Plugin, report: PluginSounds?) throws -> String {
        struct Recipe: Encodable { let name: String; let plugin: String; let patch: SoundPatch }
        let choice = try patch(for: plugin, report: report)
        let recipe = Recipe(name: voice?.name ?? preset?.name ?? plugin.name, plugin: plugin.id, patch: choice)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        return String(decoding: try encoder.encode(recipe), as: UTF8.self)
    }
}
