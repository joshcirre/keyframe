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
    private(set) var playingVoice: SoundPatch?
    private(set) var checking = false

    @ObservationIgnored private var request = UUID()
    @ObservationIgnored var onWillPlay: (() -> Void)?
    @ObservationIgnored private let output = StudioPreviewOutput()
    @ObservationIgnored private var playback: Task<Void, Never>?
    typealias SoundLookup = @Sendable (NearbySoundRequest) async throws -> NearbySoundReply
    @ObservationIgnored private var nearby: SoundLookup?
    @ObservationIgnored private var paired = Set<UUID>()
    @ObservationIgnored private let defaults: UserDefaults
    private static let key = "KeyframeSoundsFolder"

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    /// Studio owns its folder grant and may also have newer nearby inventories.
    /// Keep the standalone sound browser's read-only bookmark independent.
    func attach(_ url: URL?, devices: [DeviceInventory], paired: Set<UUID> = [], nearby: SoundLookup? = nil) {
        if folder != url { stop() }
        folder = url
        self.devices = devices
        self.paired = paired
        self.nearby = nearby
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
        paired = []
        nearby = nil
        folder = nil
        message = nil
        defaults.removeObject(forKey: Self.key)
    }

    func details(_ report: PluginSounds, device: UUID) async throws -> PluginSounds {
        guard report.separate == true else { return report }
        let request = NearbySoundRequest(report, device: device)
        if let folder {
            do {
                return try await Task.detached(priority: .userInitiated) {
                    try Self.access(folder) { try $0.loadSounds(report, device: device) }
                }.value
            } catch { if !paired.contains(device) { throw error } }
        }
        try Task.checkCancellation()
        guard paired.contains(device), let nearby, case .catalog(let detail) = try await nearby(request) else {
            throw LibraryError("Connect the Keyframe folder in iCloud Drive or pair with this iPad to open the full sound catalog.")
        }
        return detail
    }

    func stop() {
        playback?.cancel()
        playback = nil
        playing = nil
        playingVoice = nil
        checking = false
    }

    func clearMessage() { message = nil }

    func audio(_ clip: UUID, unit: String, device: DeviceInventory) async throws -> Data {
        if let folder {
            do {
                return try await Task.detached(priority: .userInitiated) {
                    try Self.access(folder) { cloud in
                        let file = try cloud.audition(clip, plugin: unit, device: device)
                        return try Data(contentsOf: file)
                    }
                }.value
            } catch { if !paired.contains(device.id) { throw error } }
        }
        try Task.checkCancellation()
        guard let report = device.sounds?.first(where: { $0.plugin == unit }),
              paired.contains(device.id), let nearby,
              case .audio(let bytes) = try await nearby(.init(report, device: device.id, clip: clip)) else {
            throw LibraryError("Connect iCloud Drive or pair with the iPad that made this preview.")
        }
        return bytes
    }

    func listen(_ clip: UUID, unit: String, device: DeviceInventory) {
        let pause = playing == clip
        stop()
        guard !pause else { return }
        playing = clip
        play { try await self.audio(clip, unit: unit, device: device) }
    }

    func listen(_ patch: SoundPatch) {
        let pause = playingVoice == patch
        stop()
        guard !pause else { return }
        playingVoice = patch
        play {
            let work = Task.detached(priority: .userInitiated) { try VoiceAudition.render(patch) }
            return try await withTaskCancellationHandler { try await work.value } onCancel: { work.cancel() }
        }
    }

    func check(_ source: @escaping @MainActor () async throws -> Data) {
        stop()
        checking = true
        play { try await VoiceAudition.wave(source()) }
    }

    private func play(_ source: @escaping @MainActor () async throws -> Data) {
        onWillPlay?()
        message = nil
        playback = Task {
            defer { if !Task.isCancelled { stop() } }
            do {
                let data = try await source()
                try await output.play(data, through: RehearsalOutput.saved(in: defaults)?.id)
            } catch {
                if !Task.isCancelled { message = error.localizedDescription }
            }
        }
    }
}

protocol StudioClipPlayer: AnyObject {
    var volume: Float { get set }
    var duration: TimeInterval { get }
    func prepareToPlay() -> Bool
    func play() -> Bool
    func stop()
}

extension AVAudioPlayer: StudioClipPlayer {}

/// Core Audio can wait for a disconnected device while preparing a player.
/// Keep it off the editor's main actor. A delayed clip must never start after
/// the user has stopped it, changed sounds or closed the window.
actor StudioPreviewOutput {
    private let makePlayer: @Sendable (Data, String?) throws -> StudioClipPlayer
    private let timeout: Double
    private var active: StudioClipPlayer?
    private var generation = UUID()

    init(timeout: Double = 8, makePlayer: @escaping @Sendable (Data, String?) throws -> StudioClipPlayer = { data, uid in
        let selected = try RehearsalOutput.check(uid, system: uid == nil ? RehearsalOutput.systemDevice : 0)
        let player = try AVAudioPlayer(data: data)
        player.currentDevice = selected
        guard player.currentDevice == selected else {
            throw LibraryError("Choose a connected rehearsal output with the speaker button.")
        }
        return player
    }) {
        self.timeout = timeout
        self.makePlayer = makePlayer
    }

    func play(_ data: Data, through uid: String? = nil) async throws {
        try Task.checkCancellation()
        let ticket = UUID()
        generation = ticket
        active?.stop()
        active = nil
        let make = makePlayer
        let player = try await StageOpening<StudioClipPlayer>().wait(seconds: timeout,
            problem: "Mac audio couldn’t open. Use the speaker button to choose a rehearsal output.") { done in
            DispatchQueue.global(qos: .userInitiated).async {
                do {
                    guard done.pending else { return }
                    let candidate = try make(data, uid)
                    candidate.volume = 0.5
                    guard done.pending, candidate.prepareToPlay() else {
                        candidate.stop()
                        throw LibraryError("This preview couldn't play. Check the Mac audio output.")
                    }
                    if !done.finish(.success(candidate)) { candidate.stop() }
                } catch { done.finish(.failure(error)) }
            }
        }
        guard ticket == generation else { player.stop(); throw CancellationError() }
        active = player
        defer {
            if active === player {
                player.stop()
                active = nil
            }
        }
        try Task.checkCancellation()
        guard player.play() else { throw LibraryError("This preview couldn't play. Check the Mac audio output.") }
        try await Task.sleep(for: .seconds(player.duration))
    }
}

struct IPadPatchDraft {
    var voice: SoundPatch.Voice?
    var preset: PluginSounds.Preset?
    var edits: [String: Double] = [:]
    var order: [String] = []

    var isEmpty: Bool { voice == nil && preset == nil && edits.isEmpty }

    /// No preview IDs, raw AU states or sandbox URLs belong in a song.
    func patch(for plugin: DeviceInventory.Plugin, report: PluginSounds?) throws -> SoundPatch {
        guard plugin.kind == .instrument else { throw LibraryError("Choose an instrument.") }
        let controls = (order + edits.keys.filter { !order.contains($0) }.sorted()).compactMap { path in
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
