import AppKit
import KeyframeKit
import Observation
import SwiftUI

@MainActor @Observable
final class StudioWorkspace {
    static let shared = StudioWorkspace()
    enum Pane: String, CaseIterable { case sounds = "Sounds", layer = "Layer", guitar = "Guitar" }
    enum Bank: String, CaseIterable { case voices = "Keyframe voices", mac = "Mac instruments", units = "iPad plug-ins", channels = "iPad channels" }
    enum Sheet: Identifiable, Equatable {
        case set, newSet, copySet, song, newSong, delivery, library, sound(String, String?), cue(Int), macSound(String)
        case macUnit(String, String?)
        var id: String { String(describing: self) }
    }
    private struct Position {
        var draft: StudioDraft
        var row: UUID?
        var cue: Int
        var layer: String?
    }

    private(set) var storage: StudioStorage
    private(set) var library = StudioLibrary()
    private(set) var libraryChanged = false
    private(set) var reports = StudioStorage.Reports() { didSet { stage.changed() } }
    private(set) var draft: StudioDraft? { didSet { stage.changed() } }
    private var original: StudioDraft?
    private(set) var row: UUID? { didSet { stage.changed() } }
    private(set) var cue = 0 { didSet { stage.changed() } }
    private(set) var layer: String?
    private(set) var pending: String?
    private(set) var started = false
    private(set) var refreshing = false
    @ObservationIgnored private var refreshID = UUID()
    private var history: [Position] = []
    private var future: [Position] = []
    @ObservationIgnored private var mergeKey: String?
    @ObservationIgnored private var lastEdit = Date.distantPast
    @ObservationIgnored private let defaults: UserDefaults
    let sounds: IPadSoundLibrary
    let stage: StudioStage
    var sheet: Sheet?
    var pane: Pane = .sounds
    var inspectorVisible = false
    var bank: Bank = .voices
    var soundSearch = ""
    var soundKind: DeviceInventory.Kind? = .instrument
    private(set) var replacement: String?
    var tablet: UUID? { didSet { stage.changed() } }
    var problem: String?
    var notice: String?
    var deliveryNote: String?
    var deliveryProblem: String?

    init(storage: StudioStorage = .init(), defaults: UserDefaults = .standard, stage: StudioStage? = nil) {
        self.storage = storage
        self.defaults = defaults
        sounds = IPadSoundLibrary(defaults: defaults)
        self.stage = stage ?? StudioStage(defaults: defaults)
        self.stage.workspace = self
        sounds.onWillPlay = { [weak self] in self?.stage.stop() }
    }

    var busy: Bool { pending != nil }
    var canEditSet: Bool { !busy && sheet == nil && !stage.presented }

    func closeInspector() {
        sounds.stop()
        cancelReplacement()
        inspectorVisible = false
    }

    func inspectGuitar() {
        pane = .guitar
        inspectorVisible = true
    }

    func panic() {
        sounds.stop()
        stage.stop()
    }

    var dirty: Bool { draft != original }
    var canUndo: Bool { !history.isEmpty }
    var canRedo: Bool { !future.isEmpty }
    var selectedIndex: Int? { draft?.entries.firstIndex { $0.id == row } }
    var entry: StudioEntry? { selectedIndex.flatMap { draft?.entries[$0] } }
    var device: DeviceInventory? {
        guard let tablet else { return reports.devices.first }
        return reports.devices.first { $0.id == tablet }
    }
    var isGuitar: Bool { draft?.guitar != nil || draft?.entries.contains { $0.song.usesBloom } == true }
    var currentLayer: KeyframeKit.Element? { entry?.song.elements?.first { $0.name == layer } }
    var libraryTitle: String { storage.root?.lastPathComponent ?? "On this Mac" }

    /// Keep a hidden Studio window's draft alive. A close never sends edits,
    /// and switching libraries, replacing the draft or quitting asks first.
    func canLeave(_ reason: String) -> Bool {
        guard !busy else { NSSound.beep(); return false }
        guard dirty else { return true }
        let alert = NSAlert()
        alert.messageText = "Discard changes to “\(draft?.name ?? "Studio")”?"
        alert.informativeText = "Save your setlist in Studio before you \(reason) to keep these edits."
        alert.addButton(withTitle: "Keep editing")
        alert.addButton(withTitle: "Discard changes")
        alert.buttons.last?.hasDestructiveAction = true
        return alert.runModal() == .alertSecondButtonReturn
    }

    func start() async {
        guard !started, !busy else { return }
        started = true
        let prefs = defaults
        let initial = storage
        pending = "Opening library…"
        var restored = initial
        for cloud in [false, true] {
            do {
                let current = restored
                if let grant = try await Task.detached(priority: .userInitiated, operation: {
                    try current.restored(prefs, isCloud: cloud)
                }).value {
                    restored = grant.location
                    StudioStorage.remember(grant.bookmark, isCloud: cloud, in: prefs)
                }
            } catch {
                problem = cloud ? "Reconnect Keyframe in iCloud Drive." : "The saved library is unavailable. Choose its folder again. Showing the local library."
            }
        }
        storage = restored
        pending = nil
        await reload(clearProblem: false)
    }

    func reload(clearProblem: Bool = true) async {
        guard !busy else { return }
        if clearProblem { problem = nil }
        let files = storage
        pending = "Opening library…"
        do {
            let view = try await Task.detached(priority: .userInitiated) { try files.read() }.value
            try display(view, preferred: draft?.id)
        } catch { problem = error.localizedDescription }
        pending = nil
        await refresh()
    }

    private func display(_ view: StudioLibrary, preferred: UUID?) throws {
        let set = view.setlists.first { $0.id == preferred } ?? view.setlists.first
        let open = try set.map { try view.open($0.id) }
        library = view
        libraryChanged = false
        load(open, saved: true)
    }

    /// Another app (including the CLI) may have saved while Studio was in
    /// the background. Show a reload action without replacing any open draft.
    func checkLibrary() async {
        guard started, !busy else { return }
        let files = storage, previous = library
        do {
            let latest = try await Task.detached(priority: .utility) { try files.read() }.value
            guard !busy, storage.root == files.root, library == previous else { return }
            libraryChanged = latest != previous
        } catch {
            guard !busy, storage.root == files.root else { return }
            problem = error.localizedDescription
        }
    }

    func open(_ id: UUID) {
        guard draft?.id != id, canLeave("open another setlist") else { return }
        do { load(try library.open(id), saved: true) }
        catch { problem = error.localizedDescription }
    }

    func load(_ next: StudioDraft?, saved: Bool = false) {
        sounds.stop()
        stage.close()
        inspectorVisible = false
        original = saved ? next : nil
        draft = next
        row = next?.entries.first?.id
        cue = 0
        layer = nil
        pane = .sounds
        replacement = nil
        notice = nil
        deliveryNote = nil
        deliveryProblem = nil
        history.removeAll()
        future.removeAll()
        mergeKey = nil
    }

    func create() {
        guard canLeave("start a new setlist") else { return }
        sheet = .newSet
    }

    /// A first-run working copy with real sampler patches. No device names,
    /// external presets, preselected input or changes to the dry guitar level.
    func tryAcousticSet() {
        guard !busy, draft == nil else { return }
        do {
            var show = StudioDraft(name: "Acoustic rehearsal".uniqueStudioName(among: library.setlists.map(\.name)))
            show.guitar = GuitarSetup()
            // Short chord exercises make the first Listen demonstrate changes,
            // slash bass and a moving part with no microphone or song files.
            let songs: [(title: String, key: String, bpm: Double, charts: [String])] = [
                ("Morning light", "G", 86, ["G C/G", "G Am C G", "C G/B Am G", "C G"]),
                ("Open water", "A", 110, ["A D", "F#m D A", "D E F#m A", "D A"]),
                ("Home", "D", 76, ["D G/D", "Bm G D", "G D/F# Em D", "G D"])
            ]
            let cues = ["Intro", "Verse", "Chorus", "Ending"]
            for (index, tune) in songs.enumerated() {
                var entry = StudioEntry(title: tune.title)
                entry.song.key = try MusicalKey(tune.key)
                entry.song.bpm = tune.bpm
                entry.song.timeSignature = "4/4"
                for (i, chart) in tune.charts.enumerated() {
                    entry.song.addSection(cues[i])
                    entry.song.sections?[i].chords = try chart.split(separator: " ").map { try KeyframeKit.Chord(String($0)) }
                }
                let parts: [(SoundPatch.Voice, [Double?])] = [
                    (.halo, [0.26, 0.32, 0.44, 0.22]),
                    (.bass, [nil, 0.32, 0.46, nil]),
                    (index == 2 ? .strings : .pulse, [nil, nil, 0.31, nil]),
                    (.steel, [nil, nil, 0.24, 0.21])
                ]
                for (voice, levels) in parts {
                    guard var layer = StudioSound(.voice(voice)).makeLayer(on: nil, guitar: true) else { continue }
                    if index == 0, voice == .pulse { layer.bloomStyle = .eighths }
                    if voice == .strings { layer.bloomStyle = .movingLine }
                    let name = try entry.song.addLayer(layer, in: 0)
                    for (cue, gain) in levels.enumerated() { entry.song.setLevel(gain, for: name, in: cue) }
                }
                entry.song.sections?[2].fadeSeconds = 1.5
                entry.song.sections?[3].fadeSeconds = 3
                entry.notes = "Let the pad follow the guitar. Bring the other parts in with the chorus."
                show.entries.append(entry)
            }
            try show.validate()
            load(show)
            selectCue(2)
        } catch { problem = error.localizedDescription }
    }

    func duplicate() {
        sheet = .copySet
    }

    func save() async {
        guard !busy, dirty, let draft else { return }
        problem = nil
        notice = nil
        pending = "Saving…"
        defer { pending = nil }
        let index = selectedIndex, position = cue, current = layer, inspector = pane
        let files = storage, base = library
        do {
            let saved = try await Task.detached(priority: .userInitiated) { try files.save(draft, baseline: base) }.value
            try display(saved, preferred: draft.id)
            if let current = self.draft { stage.preserveChoices(from: draft, to: current) }
            if let index, let entries = self.draft?.entries, entries.indices.contains(index) {
                select(entries[index].id)
                cue = position
                layer = current
                pane = inspector
            }
            notice = "Saved on Mac"
        } catch { problem = error.localizedDescription }
    }

    func chooseFolder(cloud: Bool) {
        guard !busy, cloud || canLeave("open another library") else { return }
        let picker = NSOpenPanel()
        picker.canChooseFiles = false
        picker.canChooseDirectories = true
        picker.canCreateDirectories = !cloud
        picker.prompt = cloud ? "Connect iCloud folder" : "Use library"
        picker.message = cloud
            ? "In iCloud Drive, choose Keyframe. Studio reads iPad reports here and writes setlists only when you send."
            : "For the CLI and MCP library, press ⇧⌘G and enter ~/Library/Application Support/Keyframe. Or choose an empty local folder."
        guard picker.runModal() == .OK, let url = picker.url else { return }
        Task { await connect(url, cloud: cloud) }
    }

    func connect(_ url: URL?, cloud: Bool, remember: Bool = true) async {
        guard !busy else { return }
        pending = "Connecting…"
        problem = nil
        deliveryProblem = nil
        let before = storage
        do {
            let grant = try await Task.detached(priority: .userInitiated) {
                if let url { return try before.open(url, isCloud: cloud, remember: remember) }
                var target = before
                if cloud { target.cloud = nil } else { target.root = nil }
                return StudioStorage.Grant(location: target, bookmark: nil)
            }.value
            if !cloud {
                let view = try await Task.detached(priority: .userInitiated) { try grant.location.read() }.value
                try display(view, preferred: nil)
            }
            storage = grant.location
            tablet = nil
            reports = .init()
            deliveryNote = nil
            if remember {
                StudioStorage.remember(grant.bookmark, isCloud: cloud, in: defaults)
                if url != nil && grant.bookmark == nil { notice = "This folder is available until you close Keyframe." }
            }
            sounds.stop()
            pending = nil
            await refresh(replacingPending: true)
        } catch {
            pending = nil
            if cloud { deliveryProblem = error.localizedDescription } else { problem = error.localizedDescription }
        }
    }

    func refresh(replacingPending: Bool = false) async {
        guard (!refreshing || replacingPending), !busy else { return }
        let operation = UUID()
        refreshID = operation
        refreshing = true
        defer { if refreshID == operation { refreshing = false } }
        let files = storage
        do {
            let updated = try await Task.detached(priority: .utility) { try files.reports() }.value
            guard refreshID == operation, storage.root == files.root, storage.cloud == files.cloud else { return }
            reports = updated
            if !updated.devices.contains(where: { $0.id == tablet }) && !updated.paired.contains(where: { $0.id == tablet }) {
                tablet = updated.devices.first?.id ?? updated.paired.first?.id
            }
            sounds.attach(files.cloud, devices: updated.devices, paired: Set(updated.paired.map(\.id))) { request in
                try await files.requestSound(request)
            }
        } catch { if refreshID == operation { deliveryProblem = error.localizedDescription } }
    }

    func pair(_ code: String) async {
        guard !busy else { return }
        pending = "Pairing…"
        deliveryProblem = nil
        deliveryNote = nil
        let files = storage
        do {
            let name = try await files.pair(code)
            let old = Set(reports.paired.map(\.id))
            pending = nil
            await refresh(replacingPending: true)
            let matches = reports.paired.filter { $0.name == name }
            tablet = matches.first { !old.contains($0.id) }?.id ?? (matches.count == 1 ? matches[0].id : nil)
            deliveryNote = tablet == nil ? "Paired with \(name). Choose the iPad above." : "Paired with \(name). Get a report to browse its plug-ins."
        } catch {
            pending = nil
            deliveryProblem = error.localizedDescription
        }
    }

    func requestReport() async {
        guard !busy, let tablet, reports.paired.contains(where: { $0.id == tablet }) else { return }
        pending = "Requesting iPad report…"
        deliveryProblem = nil
        deliveryNote = nil
        do {
            try await storage.requestReport(from: tablet)
            deliveryNote = "Report updated. No setlists sent."
        } catch { deliveryProblem = error.localizedDescription }
        pending = nil
        await refresh(replacingPending: true)
    }

    enum Destination: Equatable {
        case nearby(UUID)
        case iCloud(URL)
    }

    /// Use the destination reviewed in the confirmation dialog, even if an
    /// inventory refresh finished while it was visible. Never retarget a send.
    func send(to destination: Destination) async {
        guard !busy, !dirty, let draft, !draft.entries.isEmpty else { return }
        guard !draft.setlist.isPastForImport() else {
            deliveryProblem = "Choose a new date or duplicate this setlist for rehearsal."
            return
        }
        let base = library, files = storage
        deliveryProblem = nil
        deliveryNote = nil
        do {
            switch destination {
            case .nearby(let target):
                guard target == tablet, reports.paired.contains(where: { $0.id == target }) else {
                    throw LibraryError("The selected iPad changed. Check the destination and send again.")
                }
                pending = "Finding iPad…"
                try await files.send(base, to: target)
                deliveryNote = "Library sent nearby. Check the iPad report below."
            case .iCloud(let folder):
                guard folder == files.cloud else {
                    throw LibraryError("The iCloud folder changed. Check the destination and send again.")
                }
                pending = "Writing to iCloud…"
                try await Task.detached(priority: .userInitiated) { try files.publish(base) }.value
                deliveryNote = "Library written to iCloud. Open Mac setlists on the iPad and check its receipt below."
            }
        } catch { deliveryProblem = error.localizedDescription }
        pending = nil
        await refresh(replacingPending: true)
    }

    func select(_ id: UUID) {
        guard id != row, draft?.entries.contains(where: { $0.id == id }) == true else { return }
        row = id
        cue = 0
        layer = nil
        replacement = nil
        if pane == .layer { pane = .sounds }
        mergeKey = nil
    }

    func selectCue(_ index: Int) {
        guard entry?.song.sections?.indices.contains(index) == true else { return }
        cue = index
        mergeKey = nil
    }

    func inspect(_ name: String) {
        inspectorVisible = true
        replacement = nil
        layer = name
        pane = .layer
        mergeKey = nil
    }

    /// Coalesce one gesture or burst of typing. Reordering is always one undo.
    func edit(_ key: String? = nil, _ change: (inout StudioDraft) throws -> Void) {
        guard !busy, var next = draft, let previous = draft else { return }
        do { try change(&next) } catch { problem = error.localizedDescription; return }
        guard next != previous else { return }
        future.removeAll()
        if key == nil || key != mergeKey || Date().timeIntervalSince(lastEdit) > 0.7 {
            history.append(Position(draft: previous, row: row, cue: cue, layer: layer))
            if history.count > 60 { history.removeFirst() }
        }
        lastEdit = .now
        mergeKey = key
        notice = nil
        deliveryNote = nil
        draft = next
    }

    func update(_ key: String? = nil, _ change: (inout StudioEntry) throws -> Void) {
        guard let index = selectedIndex else { return }
        edit(key) { try change(&$0.entries[index]) }
    }

    func undo() {
        guard !busy, let draft, let saved = history.popLast() else { return }
        future.append(Position(draft: draft, row: row, cue: cue, layer: layer))
        restore(saved)
    }

    func redo() {
        guard !busy, let draft, let saved = future.popLast() else { return }
        history.append(Position(draft: draft, row: row, cue: cue, layer: layer))
        restore(saved)
    }

    private func restore(_ saved: Position) {
        replacement = nil
        problem = nil
        notice = nil
        deliveryNote = nil
        draft = saved.draft
        row = saved.row
        cue = saved.cue
        layer = saved.layer
        if layer == nil && pane == .layer { pane = .sounds }
        mergeKey = nil
    }

    func add(_ song: StudioEntry) {
        edit { $0.entries.append(song) }
        select(song.id)
    }

    func removeSong() {
        guard let index = selectedIndex else { return }
        edit { $0.entries.remove(at: index) }
        if let entries = draft?.entries, !entries.isEmpty {
            select(entries[min(index, entries.count - 1)].id)
        } else {
            row = nil
            cue = 0
            layer = nil
            pane = .sounds
        }
    }

    func move(_ from: IndexSet, to destination: Int) {
        guard let entries = draft?.entries, (0...entries.count).contains(destination),
              from.allSatisfy({ entries.indices.contains($0) }) else { return }
        edit { $0.entries.move(fromOffsets: from, toOffset: destination) }
    }

    func browse(replacing name: String? = nil) {
        inspectorVisible = true
        replacement = name
        pane = .sounds
    }

    func cancelReplacement() { replacement = nil }

    /// Preserve the part, slot, cue memberships, gains and the performer's
    /// layer label when swapping out a missing or unwanted instrument.
    func install(_ element: KeyframeKit.Element, in index: Int, replacing name: String? = nil) throws {
        guard !busy, var song = entry?.song else { throw LibraryError("Choose a song first.") }
        let selected: String
        if let name {
            guard let i = song.elements?.firstIndex(where: { $0.name == name }) else {
                throw LibraryError("Select the layer to replace again.")
            }
            try element.patch?.validate(plugin: element.plugin)
            song.elements?[i].plugin = element.plugin
            song.elements?[i].channel = element.channel
            song.elements?[i].patch = element.patch
            selected = name
        } else {
            selected = try song.addLayer(element, in: index)
        }
        update { $0.song = song }
        cue = index
        inspect(selected)
    }

    func removeLayer(_ name: String) {
        replacement = nil
        update { $0.song.removeLayer(name) }
        layer = nil
        pane = .sounds
    }
}
