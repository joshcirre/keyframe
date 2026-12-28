import AVFoundation
import KeyframeKit
import KeyframePlayback
import Observation

/// User-initiated scans only. The normal inventory reads the saved reports
/// without instantiating plug-ins or touching the performance graph.
@MainActor @Observable
final class SoundLibrary {
    typealias Plugin = DeviceInventory.Plugin
    private(set) var reports: [String: PluginSounds] = [:]
    private(set) var progress: String?
    private(set) var status: String?
    private(set) var playing: UUID?
    private(set) var checksAllowed = false
    private(set) var checking: String?
    @ObservationIgnored private var checkSession = UUID()
    @ObservationIgnored private var rendering: Task<Data, Error>?

    @ObservationIgnored private let directory: URL
    @ObservationIgnored private let device: UUID
    @ObservationIgnored private var loading: Task<Void, Never>?
    @ObservationIgnored private var worker: Task<Void, Never>?
    @ObservationIgnored private var listening: Task<Void, Never>?
    @ObservationIgnored private var player: AVAudioPlayer?
    @ObservationIgnored private var sizes: [String: Int] = [:]
    @ObservationIgnored private let queue = DispatchQueue(label: "com.keyframe.sounds", qos: .utility)

    init(directory: URL, device: UUID) {
        self.directory = directory
        self.device = device
    }

    func open() async {
        if let loading { return await loading.value }
        let task = Task { [directory, queue] in
            let results = try? await queue.run {
                let files = try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
                return files.filter { $0.pathExtension == "json" }.compactMap { url -> (PluginSounds, Int)? in
                    guard let data = try? Data(contentsOf: url), let report = try? JSONDecoder().decode(PluginSounds.self, from: data),
                          report.formatVersion == libraryFormatVersion else { return nil }
                    return (report, data.count)
                }
            }
            for (report, size) in results ?? [] {
                reports[report.plugin] = report
                sizes[report.plugin] = size
            }
        }
        loading = task
        await task.value
    }

    func report(_ plugin: Plugin) -> PluginSounds? {
        guard let item = reports[plugin.id], plugin.version == nil || plugin.version == item.version else { return nil }
        return item
    }

    /// Limit the regular inventory to a few MB even with hundreds of AUs.
    /// Full size reports are sent once per scan, never per song or refresh.
    func inventory(_ plugins: [Plugin]) async -> [PluginSounds] {
        await open()
        var remaining = 3 << 20
        return plugins.compactMap { plugin -> PluginSounds? in
            guard let item = report(plugin) else { return nil }
            let size = sizes[plugin.id] ?? 0
            if size > 48 * 1024 || size > remaining { return item.summary }
            remaining -= size
            return item
        }
    }

    private func save(_ item: PluginSounds) async throws {
        let size = try await queue.run { [directory] in
            let data = try JSONEncoder().encode(item)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try data.write(to: directory.appending(path: item.id.uuidString + ".json"), options: .atomic)
            return data.count
        }
        sizes[item.plugin] = size
        reports[item.plugin] = item
    }

    /// The same layout is used locally when iCloud is off. Nearby reads only
    /// the selected saved scan or clip. It never loads an AU or starts audio.
    private var localClips: CloudFolder { CloudFolder(directory: directory.appending(path: "Offline")) }

    func nearbySound(_ request: NearbySoundRequest, installed: [Plugin], cloud: CloudFolder?) async throws -> NearbySoundReply {
        await open()
        guard request.device == device, let unit = installed.first(where: { $0.id == request.plugin }),
              let item = report(unit) else {
            throw LibraryError("Open Mac setlists → Sounds on your iPhone or iPad and scan this plug-in.")
        }
        let local = localClips
        return try await queue.run {
            if let clip = request.clip, FileManager.default.fileExists(atPath: local.previewURL(device: request.device, id: clip).path) {
                return try request.read(item, in: local)
            }
            return try request.read(item, in: cloud)
        }
    }

    /// Only summaries need a sidecar. Retry on the next publication when a
    /// scan was made offline, or if iCloud was unavailable during the scan.
    func publishDetails(_ inventory: DeviceInventory, to cloud: CloudFolder) async throws {
        let items = (inventory.sounds ?? []).filter { $0.separate == true }.compactMap { reports[$0.plugin] }
        guard !items.isEmpty else { return }
        try await queue.run { [device] in
            for item in items {
                let file = cloud.directory.appending(path: "Sounds/\(device.uuidString)/\(item.id.uuidString).json")
                if let date = try? file.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate,
                   date >= item.scannedAt { continue }
                try cloud.saveSounds(item, device: device)
            }
        }
    }

    func start(_ plugins: [Plugin], previews: Bool, sync: MacSync) {
        guard worker == nil, checking == nil else { return }
        allowChecks(false)
        stopListening()
        progress = "Preparing…"
        status = nil
        worker = Task {
            defer { worker = nil; progress = nil }
            await open()
            let cloud = await sync.cloudFolder()
            var completed = 0
            var failures = 0
            for (index, plugin) in plugins.enumerated() {
                if Task.isCancelled || AudioEngine.shared.isRunning { break }
                progress = "\(index + 1) / \(plugins.count)   \(plugin.name)"
                do {
                    try await scan(plugin, previews: previews, cloud: cloud) { part in
                        self.progress = "\(index + 1) / \(plugins.count)   \(plugin.name) · \(part)"
                    }
                    completed += 1
                    if report(plugin)?.issue != nil { failures += 1 }
                } catch is CancellationError {
                    break
                } catch {
                    failures += 1
                    var item = report(plugin) ?? PluginSounds(plugin: plugin.id, version: plugin.version ?? "")
                    item.id = reports[plugin.id]?.id ?? item.id
                    item.issue = error.localizedDescription
                    do { try await save(item) } catch {
                        status = "Couldn’t save the scan. \(error.localizedDescription)"
                        return
                    }
                }
            }
            let stopped = Task.isCancelled || AudioEngine.shared.isRunning
            progress = "Saving scan…"
            var result = stopped ? "Stopped. Saved \(completed) of \(plugins.count)." : "Scanned \(completed) of \(plugins.count)."
            if failures > 0 { result += " Check \(failures) with warnings." }
            if let cloud {
                do { try await sync.publish(to: cloud) }
                catch { result += " iCloud sync failed. \(error.localizedDescription)" }
            } else { result += " Saved on this device. Get a report in Studio to browse nearby." }
            status = result
        }
    }

    func cancel() {
        allowChecks(false)
        worker?.cancel()
        if worker != nil { progress = "Stopping after this sound…" }
        stopListening()
    }

    /// Preserve completed clips across interruptions. Only reuse a clip from
    /// the same plug-in version, program name and preset number.
    func scan(_ plugin: Plugin, previews: Bool, cloud: CloudFolder?, onProgress: (String) -> Void) async throws {
        let unit = try await SoundInspector.load(plugin)
        try Task.checkCancellation()
        let old = report(plugin)
        var item = try await queue.run { SoundInspector.report(unit.auAudioUnit, plugin: plugin) }
        item.id = reports[plugin.id]?.id ?? item.id
        if let old, old.version == item.version {
            let previous = Dictionary(grouping: old.presets, by: \.number)
            for index in item.presets.indices {
                let preset = item.presets[index]
                let matching = previous[preset.number]?.filter { $0.name == preset.name }
                if matching?.count == 1 { item.presets[index].preview = matching?.first?.preview }
            }
            item.defaultPreview = old.defaultPreview
            item.voicePreviews = old.voicePreviews
        }
        try await save(item)
        guard previews, plugin.kind != .midi else { return }
        let cloud = cloud ?? localClips
        let source: AVAudioUnitSampler?
        if plugin.kind == .effect {
            source = try await PatchLoader.sampler(SoundPatch(voice: .felt))
        } else {
            source = nil
        }

        func missing(_ preview: PluginSounds.Preview?) -> Bool {
            guard let preview else { return true }
            return !FileManager.default.fileExists(atPath: cloud.previewURL(device: device, id: preview.id).path)
        }
        func check() throws {
            try Task.checkCancellation()
            if AudioEngine.shared.isRunning { throw CancellationError() }
        }
        var skipped = 0
        if plugin.id == SoundPatch.samplerID {
            for voice in SoundPatch.Voice.allCases where missing(item.voicePreviews?[voice.rawValue]) {
                try check()
                onProgress(voice.name)
                let sampler = try await PatchLoader.sampler(SoundPatch(voice: voice))
                let preview = try await render(sampler, cloud: cloud)
                item.voicePreviews = (item.voicePreviews ?? [:]).merging([voice.rawValue: preview]) { _, new in new }
                try await save(item)
            }
        } else if item.presets.isEmpty && missing(item.defaultPreview) {
            try check()
            onProgress("Default")
            item.defaultPreview = try await render(unit, source: source, cloud: cloud)
        }
        for i in item.presets.indices where missing(item.presets[i].preview) {
            do {
                try check()
                let preset = item.presets[i]
                onProgress("\(i + 1) of \(item.presets.count) · \(preset.name)")
                let patch = SoundPatch(preset: preset.name, number: preset.number)
                try await queue.run { try PatchLoader.apply(patch, to: unit.auAudioUnit) }
                // Let sample-based instruments finish loading before the test.
                try await Task.sleep(for: .milliseconds(160))
                try check()
                item.presets[i].preview = try await render(unit, source: source, cloud: cloud)
                item.presets[i].issue = nil
            } catch is CancellationError {
                try await save(item)
                throw CancellationError()
            } catch {
                item.presets[i].issue = error.localizedDescription
                skipped += 1
            }
            if (i + 1).isMultiple(of: 10) { try await save(item) }
        }
        if skipped > 0 { item.issue = "Couldn’t preview \(skipped) of \(item.presets.count) presets." }
        try await save(item)
    }

    private func render(_ unit: AVAudioUnit, source: AVAudioUnitSampler? = nil, cloud: CloudFolder) async throws -> PluginSounds.Preview {
        try await queue.run { [device] in
            let id = UUID()
            let file = URL.temporaryDirectory.appending(path: "\(id.uuidString).m4a")
            defer { try? FileManager.default.removeItem(at: file) }
            let result = try SoundInspector.render(unit, source: source, to: file, id: id)
            try cloud.savePreview(Data(contentsOf: file), device: device, id: id)
            return result
        }
    }

    func stopListening() {
        listening?.cancel()
        listening = nil
        player?.stop()
        player = nil
        playing = nil
    }

    func listen(_ clip: PluginSounds.Preview) {
        let pause = playing == clip.id
        stopListening()
        guard !pause, worker == nil, checking == nil, !AudioEngine.shared.isRunning else { return }
        allowChecks(false)
        playing = clip.id
        listening = Task {
            defer { if !Task.isCancelled { stopListening() } }
            do {
                let local = localClips.previewURL(device: device, id: clip.id)
                let remote = await MacSync.shared.cloudFolder()?.previewURL(device: device, id: clip.id)
                let data = try await queue.run {
                    if FileManager.default.fileExists(atPath: local.path) { return try Data(contentsOf: local) }
                    guard let remote else { throw LibraryError("Make this preview on your iPhone or iPad or reconnect iCloud Drive.") }
                    return try Data(contentsOf: remote)
                }
                guard !Task.isCancelled, !AudioEngine.shared.isRunning else { return }
                let audio = try AVAudioPlayer(data: data)
                player = audio
                audio.volume = 0.75
                guard audio.play() else { throw LibraryError("Couldn’t play this preview.") }
                try await Task.sleep(for: .seconds(audio.duration))
            } catch {
                if !Task.isCancelled { status = "Preview unavailable. \(error.localizedDescription)" }
            }
        }
    }
}

extension SoundLibrary {
    /// Permission is scoped to this visit to Sounds. Revoking it invalidates
    /// even a late callback from an AU which is still loading.
    func allowChecks(_ enabled: Bool) {
        if enabled {
            guard worker == nil, checking == nil else { return }
            stopListening()
        } else {
            rendering?.cancel()
        }
        checkSession = UUID()
        checksAllowed = enabled
    }

    func soundCheck(_ request: StudioProbe, installed lookup: () async -> [Plugin], channels: [ChannelConfiguration],
                    canRender: () -> Bool) async throws -> StudioProbe.Reply {
        try request.validate()
        let session = checkSession
        func permitted() throws {
            try Task.checkCancellation()
            guard checksAllowed, request.device == device, checkSession == session, canRender() else {
                throw StudioProbe.Unavailable("On the paired device, stop audio and allow Mac sound checks in Mac setlists → Sounds.")
            }
        }
        try permitted()
        guard worker == nil, checking == nil, playing == nil else {
            throw StudioProbe.Unavailable("The paired device is finishing another sound. Try again in a moment.")
        }
        checking = "Preparing sound…"
        defer { rendering = nil; checking = nil }
        // A closed or busy device must not even start a component scan. Take
        // the permission snapshot before the first suspension, then recheck
        // it if the player closes and reopens Sounds while scanning.
        let installed = await lookup()
        try permitted()

        func load(_ id: String, kind: DeviceInventory.Kind, version: String? = nil,
                  patch: SoundPatch?, state: Data? = nil) async throws -> AVAudioUnit {
            try permitted()
            guard let plugin = installed.first(where: { $0.id == id && $0.kind == kind }),
                  version == nil || version == plugin.version else {
                throw LibraryError("This sound has changed. Refresh the device report on your Mac.")
            }
            checking = plugin.name
            if let patch, patch.voice != nil, kind == .instrument, id == SoundPatch.samplerID {
                return try await PatchLoader.sampler(patch)
            }
            let unit = try await SoundInspector.load(plugin)
            try permitted()
            if let state {
                guard let dictionary = try? PropertyListSerialization.propertyList(from: state, format: nil) as? [String: Any] else {
                    throw LibraryError("The paired device couldn’t reopen the saved state for \(plugin.name).")
                }
                unit.auAudioUnit.fullState = dictionary
            } else if let patch {
                try PatchLoader.apply(patch, to: unit.auAudioUnit)
            }
            return unit
        }

        let instrument: AVAudioUnit
        var effects: [AVAudioUnit] = []
        switch request.source {
        case let .instrument(plugin, version, patch):
            instrument = try await load(plugin, kind: .instrument, version: version, patch: patch)
        case let .channel(id, revision):
            guard let channel = channels.first(where: { $0.id == id && $0.kind == .instrument }),
                  let source = channel.instrument, !source.isBypassed else {
                throw LibraryError("Choose an active instrument channel. Audio inputs cannot be previewed.")
            }
            let report = try await queue.run { channel.studioReport }
            guard report.soundRevision == revision else {
                throw LibraryError("This channel has changed. Refresh the device report on your Mac.")
            }
            instrument = try await load(source.inventoryID, kind: .instrument, patch: source.patch, state: source.presetData)
            for effect in channel.effects where !effect.isBypassed {
                effects.append(try await load(effect.inventoryID, kind: .effect, patch: effect.patch, state: effect.presetData))
            }
            checking = channel.name
        }
        try permitted()
        let job = Task.detached(priority: .userInitiated) { [effects] in
            try SoundCheck.render(request.phrase, instrument: instrument, effects: effects)
        }
        rendering = job
        let bytes = try await withTaskCancellationHandler(operation: { try await job.value }, onCancel: { job.cancel() })
        try permitted()
        return StudioProbe.Reply(id: request.id, audio: bytes)
    }
}
