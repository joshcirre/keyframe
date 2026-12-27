import AVFoundation
import KeyframeKit
import KeyframePlayback

/// A local program is fully specified by the component and the patch. Keep
/// these separate from the iPad recipe, including when saving a Studio draft.
struct StageProgram: Hashable, Codable, Sendable {
    let plugin: String
    var patch: SoundPatch?

    init(_ plugin: String, patch: SoundPatch? = nil) {
        self.plugin = plugin
        self.patch = patch
    }

    init(_ voice: SoundPatch.Voice) {
        self.init(SoundPatch.samplerID, patch: SoundPatch(voice: voice))
    }

    var voice: SoundPatch.Voice? { plugin == SoundPatch.samplerID ? patch?.voice : nil }

    func load() async throws -> AVAudioUnit {
        try Task.checkCancellation()
        if voice != nil, let patch { return try await InstrumentPatch.sampler(patch) }
        guard let codes = DeviceInventory.Plugin.Codes(id: plugin),
              codes.type == kAudioUnitType_MusicDevice, plugin != SoundPatch.samplerID else {
            throw LibraryError("Choose a Mac instrument or a Keyframe voice.")
        }
        let desc = AudioComponentDescription(componentType: codes.type, componentSubType: codes.subtype,
            componentManufacturer: codes.manufacturer, componentFlags: 0, componentFlagsMask: 0)
        let node = try await StageOpening<AVAudioUnit>().wait(
            problem: "This Mac instrument took too long to open. Check its license or choose a substitute."
        ) { request in
            DispatchQueue.global(qos: .userInitiated).async {
                guard request.pending else { return }
                AVAudioUnit.instantiate(with: desc, options: []) { node, error in
                    if let node { request.finish(.success(node)) }
                    else { request.finish(.failure(error ?? LibraryError("The Mac couldn’t open this instrument."))) }
                }
            }
        }
        try Task.checkCancellation()
        guard node.auAudioUnit.scheduleMIDIEventBlock != nil, node.auAudioUnit.outputBusses.count > 0 else {
            throw LibraryError("This Audio Unit needs a MIDI input and an audio output to play on Mac.")
        }
        if let patch { try InstrumentPatch.apply(patch, to: node.auAudioUnit) }
        return node
    }

    static func installed() -> [DeviceInventory.Plugin] {
        let desc = AudioComponentDescription(componentType: kAudioUnitType_MusicDevice, componentSubType: 0,
            componentManufacturer: 0, componentFlags: 0, componentFlagsMask: 0)
        var seen = Set<String>([SoundPatch.samplerID])
        return AVAudioUnitComponentManager.shared().components(matching: desc).compactMap { unit -> DeviceInventory.Plugin? in
            let d = unit.audioComponentDescription
            let id = DeviceInventory.Plugin.Codes(type: d.componentType, subtype: d.componentSubType,
                                                   manufacturer: d.componentManufacturer).id
            guard seen.insert(id).inserted else { return nil }
            let version = UInt32(truncatingIfNeeded: unit.version)
            var plugin = DeviceInventory.Plugin(id: id, name: unit.name, manufacturer: unit.manufacturerName, kind: .instrument)
            plugin.version = InstrumentCatalog.version(version)
            return plugin
        }.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }
}

/// Stable across reopening the set and repeated occurrences of a song.
/// Replacing the instrument, channel or patch requires a fresh choice.
struct StageBinding: Codable, Hashable, Sendable {
    let set: UUID
    var song: UUID
    let layer: String
    let channel: String?
    let plugin: String?
    let patch: SoundPatch?

    init(_ cue: StudioScore.Cue, _ layer: StudioScore.Layer) {
        set = cue.setID
        song = cue.songID
        self.layer = layer.id
        channel = layer.element.channel
        plugin = layer.element.plugin
        patch = layer.element.patch
    }
}

struct StageChoice: Codable, Equatable, Sendable {
    var local: StageProgram?
    var listenOnPad = false
}

/// Live use always requires a local instrument. A nearby render can also be
/// selected for A/B comparisons while keeping the local Mac stage mapping.
struct StageRoute: Equatable, Sendable {
    enum Source: Hashable, Sendable, Codable {
        case mac(StageProgram)
        case iPad(UUID, StudioProbe.Source)
    }

    let source: Source?
    let live: StageProgram?
    let remote: StudioProbe.Source?
    let label: String
    let detail: String
    let substitute: Bool
    let problem: String?
    private(set) var version: String?

    var onPad: Bool {
        if case .iPad = source { return true }
        return false
    }

    init(layer: StudioScore.Layer, choice: StageChoice, device: DeviceInventory?, installed: [DeviceInventory.Plugin]) {
        let part = layer.element
        let channel = layer.channel
        let plugin = part.plugin.flatMap { id in device?.plugins.first(where: { $0.id == id && $0.kind == .instrument }) }
        let named = part.channel != nil
        let native = named || channel?.hasNativeSound == true
        let input = channel?.kind == .audioInput
        if native, let channel, let revision = channel.soundRevision, channel.kind == .instrument {
            remote = .channel(id: channel.id, revision: revision)
        } else if !native, let plugin {
            remote = .instrument(plugin: plugin.id, version: plugin.version, patch: part.patch)
        } else {
            remote = nil
        }
        let auto = native ? nil : part.plugin.map { StageProgram($0, patch: part.patch) }
        let preferred = choice.local ?? auto
        let match = preferred.flatMap { program in installed.first(where: { $0.id == program.plugin }) }
        let available = preferred?.voice != nil || match != nil
        live = available ? preferred : nil
        substitute = choice.local != nil
        // Never silently fall back when the player asked for a particular
        // substitute, an iPad-only patch, or an existing channel's full sound.
        if choice.listenOnPad || (preferred == nil && remote != nil) || (!available && !substitute && remote != nil) {
            label = "iPad"
            detail = channel?.name ?? part.patch?.preset ?? plugin?.name ?? part.name
            if let remote, let device {
                source = .iPad(device.id, remote)
                if let channel {
                    version = channel.plugins.map { id in device.plugins.first { $0.id == id }?.version ?? "?" }.joined(separator: "/")
                }
                problem = nil
            } else {
                source = nil
                problem = "Refresh the iPad report or choose a sound for this Mac."
            }
        } else if let live {
            source = .mac(live)
            version = match?.version
            problem = nil
            detail = live.voice?.name ?? live.patch?.preset ?? match?.name ?? live.plugin
            if substitute { label = "Mac substitute" }
            else if live.voice != nil { label = "Keyframe" }
            else if let version = plugin?.version, version != match?.version { label = "Mac AU · different version" }
            else { label = "Mac AU" }
        } else {
            source = nil
            label = input ? "Audio input" : "Needs sound"
            detail = channel?.name ?? part.channel ?? plugin?.name ?? part.plugin ?? part.name
            if input { problem = "Audio inputs cannot be sampled. Use the live guitar input on stage." }
            else if substitute { problem = "The selected Mac substitute is unavailable. Choose another sound." }
            else if named { problem = "Get a fresh channel report from the iPad or assign a sound for this Mac." }
            else { problem = "Assign a Mac instrument or refresh the iPad report for this layer." }
        }
    }

    func stem(_ cue: StudioScore.Cue, layer: StudioScore.Layer, page: Int) -> StageStem? {
        source.map { StageStem(source: $0, phrase: StudioPhrase(cue: cue, layer: layer, page: page), version: version) }
    }
}

struct StageStem: Hashable, Sendable, Codable {
    let source: StageRoute.Source
    let phrase: StudioPhrase
    var version: String? = nil

    func render(using storage: StudioStorage) async throws -> Data {
        switch source {
        case .mac(let program):
            let unit = try await program.load()
            try Task.checkCancellation()
            return try SoundCheck.render(phrase, instrument: unit)
        case let .iPad(id, source):
            return try await storage.requestProbe(StudioProbe(device: id, source: source, phrase: phrase))
        }
    }
}

/// Scope connection failures to a single click. Previously saved sounds and
/// local instruments remain usable, and pressing Listen again always retries.
struct StageRequests {
    let paired: Set<UUID>
    private var blocked: [UUID: String] = [:]

    init(paired: Set<UUID>) { self.paired = paired }

    mutating func render(_ stem: StageStem, using storage: StudioStorage,
                         renderer: StudioStage.Renderer) async throws -> Data {
        guard case let .iPad(id, _) = stem.source else { return try await renderer(stem, storage) }
        guard paired.contains(id) else { throw LibraryError("Pair this iPad for sound checks, or choose a Mac substitute.") }
        if let reason = blocked[id] { throw StudioProbe.Unavailable(reason) }
        do { return try await renderer(stem, storage) }
        catch {
            try Task.checkCancellation()
            if !(error is LibraryError) { blocked[id] = error.localizedDescription }
            throw error
        }
    }
}

extension StudioWorkspace {
    /// Try a candidate against the current chart and routing without modifying
    /// the working copy, history, stage overrides or delivery.
    func previewStem(_ part: KeyframeKit.Element, replacing name: String?, local: Bool) throws -> StageStem {
        guard var copy = draft, let selectedIndex else { throw LibraryError("Choose a song first.") }
        var song = copy.entries[selectedIndex].song
        let candidate: String
        if let name {
            guard let index = song.elements?.firstIndex(where: { $0.name == name }) else {
                throw LibraryError("Choose the layer again.")
            }
            song.elements?[index].plugin = part.plugin
            song.elements?[index].channel = part.channel
            song.elements?[index].patch = part.patch
            candidate = name
        } else {
            candidate = try song.addLayer(part, in: cue)
        }
        copy.entries[selectedIndex].song = song
        let score = try StudioScore(copy, device: device)
        guard let scene = score.cues.first(where: { $0.id == .init(row: copy.entries[selectedIndex].id, cue: cue) }),
              let layer = scene.layers.first(where: { $0.id == candidate }) else {
            throw LibraryError("Choose a cue first.")
        }
        // A candidate selected in the Mac browser is explicitly local, even
        // when the iPad reports a channel using this recipe with extra inserts.
        let useMac = local || part.patch?.voice != nil
        let program = useMac ? part.plugin.map { StageProgram($0, patch: part.patch) } : nil
        let mapping = StageRoute(layer: layer, choice: StageChoice(local: program, listenOnPad: !useMac),
                                 device: device, installed: stage.installed)
        guard let stem = mapping.stem(scene, layer: layer, page: stage.page) else {
            throw LibraryError(mapping.problem ?? "Choose an instrument for the Mac.")
        }
        return stem
    }

    func preview(_ part: KeyframeKit.Element, replacing name: String?, local: Bool) throws {
        let stem = try previewStem(part, replacing: name, local: local)
        guard let id = draft?.id else { return }
        sounds.check { [stage] in try await stage.audition(stem, in: id) }
    }
}
