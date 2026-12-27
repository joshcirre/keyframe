import AVFoundation
import KeyframeKit
import Observation

@MainActor @Observable
final class StudioStage {
    typealias Cue = StudioScore.Cue
    typealias Layer = StudioScore.Layer
    typealias Renderer = @Sendable (StageStem, StudioStorage) async throws -> Data

    @ObservationIgnored weak var workspace: StudioWorkspace?
    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private let output: StageOutput
    @ObservationIgnored private let render: Renderer
    @ObservationIgnored private var cache = StageCache()
    @ObservationIgnored private var scan: Task<Void, Never>?
    @ObservationIgnored private var pending: Task<Void, Never>?
    @ObservationIgnored private var follow: Task<Void, Never>?
    @ObservationIgnored private var preload: Task<Void, Never>?
    @ObservationIgnored private var invalidated = false
    @ObservationIgnored private var revision = UUID()
    @ObservationIgnored private var active: StageMix?
    @ObservationIgnored private var target: StageMix?
    @ObservationIgnored private var storedReport: Date?
    @ObservationIgnored private var storedDevice: UUID?
    @ObservationIgnored private static let key = "Keyframe.Studio.MacPrograms.v1"

    let live = StageLive()
    let offline: PreparedSounds
    private(set) var rehearsalOutput: RehearsalOutput?
    private(set) var presented = false
    private(set) var cues: [Cue] = []
    private(set) var index = 0
    private(set) var page = 0
    private(set) var installed: [DeviceInventory.Plugin] = []
    private(set) var scanning = false
    private(set) var scanIssue: String?
    private(set) var discovered = false
    private(set) var choices: [StageBinding: StageChoice] = [:]
    private(set) var listening = false
    private(set) var solo: String?
    private(set) var progress: String?
    private(set) var problems: [String: String] = [:]
    private(set) var message: String?
    private(set) var autoAdvance = false
    private(set) var ready = false
    private(set) var chartProblem: String?
    private(set) var actualTracks = 0
    private(set) var frameCount = 0
    var level = 0.68 {
        didSet {
            if let active { output.adjust(gains(active)) }
            if live.active { live.setMaster(level) }
        }
    }

    init(defaults: UserDefaults, output: StageOutput? = nil, archive: StageArchive = StageArchive(),
         render: @escaping Renderer = { try await $0.render(using: $1) }) {
        self.defaults = defaults
        self.rehearsalOutput = RehearsalOutput.saved(in: defaults)
        self.output = output ?? StageSpeakers()
        offline = PreparedSounds(archive)
        self.render = render
        if let data = defaults.data(forKey: Self.key),
           let saved = try? JSONDecoder().decode([StageBinding: StageChoice].self, from: data) {
            choices = saved
        }
        self.output.onDeviceChange = { [weak self] in
            guard let self, self.listening else { return }
            self.stop()
            self.message = "The Mac audio device changed. Check your output and press Listen to resume."
        }
    }

    var current: Cue? { cues.indices.contains(index) ? cues[index] : nil }

    func selectOutput(_ choice: RehearsalOutput?) {
        guard !live.active, choice != rehearsalOutput else { return }
        workspace?.sounds.stop()
        stop()
        rehearsalOutput = choice
        RehearsalOutput.store(choice, in: defaults)
    }
    var next: Cue? { cues.indices.contains(index + 1) ? cues[index + 1] : nil }
    var previous: Cue? { cues.indices.contains(index - 1) ? cues[index - 1] : nil }
    var pages: Int { current.map { StudioPhrase.pages($0) } ?? 1 }
    var needsDiscovery: Bool {
        !discovered && cues.contains { cue in cue.layers.contains { needsAU($0, in: cue) } }
    }

    private func needsAU(_ layer: Layer, in cue: Cue) -> Bool {
        let saved = choice(layer, in: cue)
        if let program = saved.local { return program.voice == nil }
        return layer.element.channel == nil && layer.channel?.hasNativeSound != true &&
            layer.element.plugin != nil && layer.element.plugin != SoundPatch.samplerID
    }
    var playhead: Double { frameCount > 0 ? min(1, Double(output.playhead) / Double(frameCount)) : 0 }
    var chordLabel: String {
        guard let current else { return "—" }
        if current.chords.isEmpty { return current.chordLabel }
        return current.soundingChords[StudioPhrase.range(current, page: page)].joined(separator: "  ·  ")
    }

    func discover(refresh: Bool = false) async {
        if let scan { await scan.value; return }
        guard !discovered || refresh else { return }
        scanning = true
        scanIssue = nil
        let job = Task { [weak self] in
            guard let self else { return }
            do {
                installed = try await StageOpening<[DeviceInventory.Plugin]>().wait(
                    problem: "Mac instrument scan timed out. Check your audio devices and rescan."
                ) { job in
                    DispatchQueue.global(qos: .utility).async { job.finish(.success(StageProgram.installed())) }
                }
            } catch { scanIssue = error.localizedDescription }
            discovered = true
            scanning = false
            scan = nil
        }
        scan = job
        await job.value
    }

    func choice(_ layer: Layer, in cue: Cue) -> StageChoice {
        choices[StageBinding(cue, layer)] ?? StageChoice()
    }

    func route(_ layer: Layer, in cue: Cue) -> StageRoute {
        StageRoute(layer: layer, choice: choice(layer, in: cue), device: workspace?.device, installed: installed)
    }

    func assign(_ change: StageChoice, to layer: Layer, in cue: Cue) {
        guard !live.active else { return }
        let id = StageBinding(cue, layer)
        choices[id] = change == StageChoice() ? nil : change
        if let encoded = try? JSONEncoder().encode(choices) { defaults.set(encoded, forKey: Self.key) }
        problems[layer.id] = nil
        message = nil
        if listening { startMix() }
    }

    /// A save can give a shared song a new ID. Carry the current assignments
    /// to that occurrence without changing the original song's other uses.
    func preserveChoices(from draft: StudioDraft, to saved: StudioDraft) {
        guard draft.id == saved.id else { return }
        let prior = choices
        for (before, after) in zip(draft.entries, saved.entries) where before.song.id != after.song.id {
            for (binding, value) in prior where binding.set == draft.id && binding.song == before.song.id {
                var updated = binding
                updated.song = after.song.id
                choices[updated] = value
            }
        }
        if prior != choices, let encoded = try? JSONEncoder().encode(choices) { defaults.set(encoded, forKey: Self.key) }
    }

    func prepare(_ plan: PreparationPlan, refresh: Bool) {
        guard let workspace, !live.active, !offline.busy else { return }
        stop()
        cache = StageCache()
        offline.start(plan, refresh: refresh, paired: Set(workspace.reports.paired.map(\.id)),
                      storage: workspace.storage, render: render)
    }

    func clearRenders() async {
        guard !live.active else { return }
        stop()
        cache = StageCache()
        await offline.forget()
    }

    func cached(_ layer: Layer, in cue: Cue) -> Bool {
        guard let stem = route(layer, in: cue).stem(cue, layer: layer, page: page) else { return false }
        return cache.contains(stem) || offline.saved.contains(stem.fileKey)
    }

    /// A/B checks use the same musical phrase and actual audio as cue
    /// playback. Never use the automatic fallback for an explicit comparison.
    func comparison(_ choice: StageChoice, layer: Layer, cue: Cue, onPad: Bool) -> StageStem? {
        let route = StageRoute(layer: layer, choice: StageChoice(local: choice.local, listenOnPad: onPad),
                               device: workspace?.device, installed: installed)
        guard route.onPad == onPad else { return nil }
        return route.stem(cue, layer: layer, page: page)
    }

    func audition(_ stem: StageStem, in set: UUID) async throws -> Data {
        guard let workspace, workspace.draft?.id == set, !live.active else { throw CancellationError() }
        var requests = StageRequests(paired: Set(workspace.reports.paired.map(\.id)))
        return try await samples(stem, in: set, storage: workspace.storage, requests: &requests)
    }

    private func samples(_ stem: StageStem, in set: UUID, storage: StudioStorage,
                         requests: inout StageRequests, onRender: () -> Void = {}) async throws -> Data {
        try Task.checkCancellation()
        if let saved = cache.read(stem) { return saved }
        let data: Data
        if let stored = await offline.read(stem, set: set) {
            data = stored
        } else {
            try Task.checkCancellation()
            onRender()
            data = try await requests.render(stem, using: storage, renderer: render)
        }
        try Task.checkCancellation()
        guard workspace?.draft?.id == set else { throw CancellationError() }
        guard data.count == 4 * stem.phrase.frames else {
            throw LibraryError("The sound check was incomplete. Try again.")
        }
        cache.save(data, for: stem)
        return data
    }

    func enter() {
        workspace?.sounds.stop()
        rebuild()
        guard current != nil else { return }
        presented = true
    }

    func liveBank() -> StageBank { StageBank(cues, route: route) }

    func goLive(_ inputs: StageInputs) {
        stop()
        rebuild()
        guard let current else { return }
        live.start(liveBank(), at: current, inputs: inputs, master: level)
    }

    func leave() {
        stop()
        presented = false
    }

    func close() {
        leave()
        cache = StageCache()
        page = 0
    }

    /// Several edits (duplicate, undo, move) change selection and the draft
    /// together. Build one score after the mutation is complete.
    func changed() {
        guard !invalidated else { return }
        invalidated = true
        Task { [weak self] in
            guard let self, invalidated else { return }
            rebuild()
        }
    }

    func rebuild() {
        invalidated = false
        offline.open(workspace?.draft?.id)
        let before = current
        let previousCues = live.active ? cues : []
        let device = workspace?.device
        let changedReport = storedDevice != device?.id || storedReport != device?.publishedAt
        if changedReport {
            storedDevice = device?.id
            storedReport = device?.publishedAt
            cache = StageCache()
        }
        chartProblem = nil
        do {
            if let draft = workspace?.draft { cues = try StudioScore(draft, device: device).cues }
            else { cues = [] }
        } catch {
            cues = []
            chartProblem = error.localizedDescription
        }
        guard let row = workspace?.row, let cue = workspace?.cue,
              let location = cues.firstIndex(where: { $0.id == .init(row: row, cue: cue) }) else {
            index = 0
            if listening || live.active { stop() }
            return
        }
        index = location
        let moved = current?.id != before?.id
        if live.active {
            if previousCues != cues {
                stop()
                message = "The set changed. Prepare Live again to reload your instruments."
            } else if moved, let current { live.recall(current) }
        }
        if moved {
            page = 0
            if current?.id.row != before?.id.row { solo = nil }
            message = nil
            problems.removeAll()
        }
        page = min(page, pages - 1)
        if let solo, current?.layers.contains(where: { $0.id == solo }) != true { self.solo = nil }
        if listening && (current != before || changedReport) {
            if changedReport { silence() }
            startMix(debounce: !moved && !changedReport)
        }
    }

    func select(_ destination: Cue) {
        guard let workspace, live.status == nil else { return }
        workspace.select(destination.id.row)
        workspace.selectCue(destination.id.cue)
        rebuild()
    }

    func turnPage(_ number: Int) {
        guard number >= 0, number < pages, number != page else { return }
        page = number
        if listening { startMix() }
    }

    func togglePlayback() {
        if listening { stop() }
        else { listen() }
    }

    func listen(only name: String? = nil) {
        guard !live.active else { return }
        live.stop()
        workspace?.sounds.stop()
        rebuild()
        guard let current else { message = chartProblem ?? "Choose a song first."; return }
        guard name == nil || current.layers.contains(where: { $0.id == name }) else { return }
        solo = name
        if name != nil { autoAdvance = false }
        listening = true
        startMix()
    }

    func toggleSolo(_ name: String) {
        listen(only: solo == name && listening ? nil : name)
    }

    func setAdvance(_ value: Bool) {
        autoAdvance = value
        follow?.cancel()
        if value {
            if !listening || solo != nil { listen() }
            else if ready { scheduleAdvance() }
        }
    }

    func stop() {
        live.stop()
        if offline.busy { offline.cancel() }
        listening = false
        solo = nil
        autoAdvance = false
        message = nil
        problems = [:]
        silence()
        output.stop()
    }

    private func silence() {
        revision = UUID()
        pending?.cancel()
        pending = nil
        preload?.cancel()
        preload = nil
        follow?.cancel()
        follow = nil
        progress = nil
        active = nil
        target = nil
        ready = false
        actualTracks = 0
        frameCount = 0
        output.silence()
    }

    private func mix(_ cue: Cue, page: Int, solo: String?) -> StageMix {
        StageMix(cue: cue, page: page, solo: solo) { route($0, in: cue) }
    }

    private func gains(_ mix: StageMix) -> [Double] { mix.tracks.map { $0.gain * level } }
}

extension StudioStage {
    private func startMix(debounce: Bool = false) {
        guard let cue = current, listening, let workspace else { return }
        let desired = mix(cue, page: page, solo: solo)
        // A fader gesture, including one made while a unit is loading, is
        // never a reason to reopen a plug-in or restart the phrase.
        if let target, target.sameAudio(as: desired), pending != nil {
            self.target = desired
            return
        }
        if let active, active.sameAudio(as: desired), pending == nil, problems.isEmpty {
            self.active = desired
            output.adjust(gains(desired))
            return
        }
        pending?.cancel()
        follow?.cancel()
        preload?.cancel()
        revision = UUID()
        let ticket = revision
        let storage = workspace.storage
        let align = active?.location == cue.id && active?.page == page
        let needsScan = !discovered && cue.layers.contains { needsAU($0, in: cue) && !choice($0, in: cue).listenOnPad }
        let missing = desired.tracks.contains { !cache.contains($0.stem) && !offline.saved.contains($0.stem.fileKey) }
        // A cold solo can need a new render, even in the current cue. Don't
        // let the player mistake the previous mix for the selected layer.
        if (!align || solo != nil) && (missing || needsScan) {
            output.silence()
            active = nil
            actualTracks = 0
            frameCount = 0
        }
        ready = false
        message = nil
        target = desired
        problems = [:]
        progress = needsScan ? "Finding Mac instruments…" : "Preparing \(cue.name)…"
        pending = Task { [weak self] in
            guard let self else { return }
            do {
                if debounce && missing { try await Task.sleep(for: .milliseconds(140)) }
                if needsScan {
                    await discover()
                    guard revision == ticket, let current else { return }
                    target = mix(current, page: page, solo: solo)
                }
                guard let start = target else { return }
                var played = start
                played.tracks = []
                var buffers: [Data] = []
                var requests = StageRequests(paired: Set(workspace.reports.paired.map(\.id)))
                for (i, track) in start.tracks.enumerated() {
                    try Task.checkCancellation()
                    do {
                        let data = try await samples(track.stem, in: cue.setID, storage: storage, requests: &requests) {
                            let origin: String
                            if case .iPad = track.stem.source { origin = "Asking iPad" }
                            else { origin = "Rendering" }
                            self.progress = "\(origin) · \(i + 1)/\(start.tracks.count) · \(track.name)"
                        }
                        try Task.checkCancellation()
                        played.tracks.append(track)
                        buffers.append(data)
                    } catch {
                        try Task.checkCancellation()
                        played.issues[track.name] = error.localizedDescription
                    }
                }
                guard revision == ticket else { return }
                if !buffers.isEmpty {
                    progress = "Opening Mac audio…"
                    try await output.prepare(through: rehearsalOutput?.id)
                    try Task.checkCancellation()
                    guard revision == ticket else { return }
                    // The player may have adjusted faders during preparation.
                    let latest = target ?? start
                    for i in played.tracks.indices {
                        if let track = latest.tracks.first(where: { $0.sameAudio(as: played.tracks[i]) }) {
                            played.tracks[i].gain = track.gain
                        }
                    }
                    let crossfade = active == nil ? 0 : align ? 0.025 : cue.fade
                    try output.play(buffers, gains: gains(played), pans: played.tracks.map(\.pan),
                                    fade: crossfade, align: align)
                } else {
                    output.silence()
                }
                active = played
                target = nil
                actualTracks = buffers.count
                frameCount = played.tracks.first?.stem.phrase.frames ?? 0
                problems = played.issues
                pending = nil
                progress = nil
                ready = true
                if !problems.isEmpty {
                    let sorted = problems.keys.sorted()
                    let name = sorted[0]
                    let prefix = buffers.isEmpty ? "" : "Partial mix · "
                    message = prefix + name + " · " + (problems[name] ?? "Choose a sound.")
                    autoAdvance = false
                    if buffers.isEmpty { listening = false; ready = false; output.stop() }
                } else if buffers.isEmpty {
                    message = cue.layers.isEmpty ? "No layers on this cue." : "All layers are off in this cue."
                }
                if listening {
                    scheduleAdvance()
                    prepareNext(storage)
                }
            } catch {
                guard ticket == revision, !Task.isCancelled else { return }
                stop()
                message = error.localizedDescription
            }
        }
    }

    private func following() -> (Cue, Int)? {
        if page + 1 < pages, let current { return (current, page + 1) }
        if let next { return (next, 0) }
        return nil
    }

    private func prepareNext(_ storage: StudioStorage) {
        guard solo == nil, let (cue, page) = following() else { return }
        let mix = mix(cue, page: page, solo: nil)
        let render = render
        preload = Task(priority: .utility) { [weak self] in
            for track in mix.tracks {
                guard !Task.isCancelled else { return }
                guard self?.cache.contains(track.stem) == false else { continue }
                if let saved = await self?.offline.read(track.stem, set: cue.setID), !Task.isCancelled {
                    self?.cache.save(saved, for: track.stem)
                    continue
                }
                // Never initiate an iPad request just because a cue is next.
                guard case .mac = track.stem.source, !Task.isCancelled else { continue }
                if let data = try? await render(track.stem, storage), !Task.isCancelled,
                   data.count == track.stem.phrase.frames * 4 {
                    self?.cache.save(data, for: track.stem)
                }
            }
        }
    }

    private func scheduleAdvance() {
        follow?.cancel()
        guard autoAdvance, listening, let current else { return }
        let chunk = StudioPhrase.range(current, page: page)
        let duration = current.chords.isEmpty ? current.duration
            : current.duration * Double(chunk.count) / Double(current.chords.count)
        let ticket = revision
        follow = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(min(86_400, max(0.5, duration)))) }
            catch { return }
            guard let self, revision == ticket, autoAdvance else { return }
            guard let (cue, page) = following() else {
                stop()
                message = "End of set"
                return
            }
            if page != 0 { turnPage(page) }
            else { select(cue) }
        }
    }
}
