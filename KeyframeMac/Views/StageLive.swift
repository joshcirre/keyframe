import AVFoundation
import CoreMIDI
import KeyframeKit
import KeyframePlayback
import Observation
import QuartzCore

struct StageInputs: Equatable, Sendable {
    struct Keyboard: Identifiable, Sendable {
        let id: MIDIEndpointRef
        let name: String

        static func connected() -> [Keyboard] {
            (0..<MIDIGetNumberOfSources()).compactMap { index in
                let source = MIDIGetSource(index)
                guard source != 0 else { return nil }
                var name: Unmanaged<CFString>?
                MIDIObjectGetStringProperty(source, kMIDIPropertyDisplayName, &name)
                return Keyboard(id: source, name: name.map { $0.takeRetainedValue() as String } ?? "Keyboard \(index + 1)")
            }
        }
    }
    var keyboard: MIDIEndpointRef = 0
    var guitar = false
    var dry = false
}

/// Compile the entire selected set before opening any ports. A part with only
/// an iPad render cannot play live until it has a deliberate Mac assignment.
struct StageBank: Sendable {
    struct Scene: Sendable {
        let cue: StudioScore.Cue
        let routes: [MacStageGraph.Route]
    }
    struct Missing: Identifiable {
        let cue: StudioScore.Cue
        let layer: StudioScore.Layer
        var id: StageBinding { StageBinding(cue, layer) }
    }
    private struct Identity: Hashable {
        let strip: StageStrip
        let program: StageProgram
    }

    var programs: [StageProgram] = []
    var names: [String] = []
    var scenes: [StudioScore.Location: Scene] = [:]
    var missing: [Missing] = []
    var hasKeyboard = false
    var hasBloom = false

    init(_ cues: [StudioScore.Cue], route: (StudioScore.Layer, StudioScore.Cue) -> StageRoute) {
        var indexes = [Identity: Int]()
        var needed = Set<StageBinding>()
        for cue in cues {
            for layer in cue.audible { needed.insert(StageBinding(cue, layer)) }
        }
        var unavailable = Set<StageBinding>()
        for cue in cues {
            var list: [MacStageGraph.Route] = []
            for layer in cue.layers {
                let id = StageBinding(cue, layer)
                guard needed.contains(id) else { continue }
                if layer.slot == nil { hasKeyboard = true } else { hasBloom = true }
                let mapping = route(layer, cue)
                guard let program = mapping.live else {
                    if unavailable.insert(id).inserted { missing.append(.init(cue: cue, layer: layer)) }
                    continue
                }
                let key = Identity(strip: StageStrip(layer, substitute: mapping.substitute ? program : nil), program: program)
                let index = indexes[key] ?? programs.count
                if indexes[key] == nil {
                    indexes[key] = index
                    programs.append(program)
                    names.append(layer.id)
                }
                list.append(.init(index, layer))
            }
            scenes[cue.id] = Scene(cue: cue, routes: list)
        }
    }
}

/// AVAudioEngine construction, route changes, fader ramps and disposal happen
/// on one serial queue. Neither audio callback ever touches SwiftUI.
private final class StageSession: @unchecked Sendable {
    private let queue = DispatchQueue(label: "com.keyframe.stage.live", qos: .userInitiated)
    private let lock = NSLock()
    private var cancelled = false
    private var graph: MacStageGraph?
    private var timer: DispatchSourceTimer?
    private var active: Bool { lock.withLock { !cancelled } }

    func open(_ nodes: [AVAudioUnit], scene: StageBank.Scene, inputs: StageInputs) async throws {
        try await StageOpening<Void>().wait(problem: "Live audio took too long to open. Check your input and output, then start Live again.") { done in
            queue.async { [self] in
                do {
                    guard active, done.pending else { throw CancellationError() }
                    // Live intentionally follows the Mac stage rig. Test its
                    // output before asking the engine to connect any inputs.
                    do { _ = try RehearsalOutput.check(nil, system: RehearsalOutput.systemDevice) }
                    catch { throw LibraryError("Choose a working Live output in Mac Sound settings and try again.") }
                    guard active, done.pending else { throw CancellationError() }
                    let rig = try MacStageGraph(engine: AVAudioEngine(), instruments: nodes, guitar: inputs.guitar)
                    graph = rig
                    try rig.recall(scene.cue, routes: scene.routes, fade: 0, now: CACurrentMediaTime())
                    guard active, done.pending else { throw CancellationError() }
                    try rig.start(keyboard: inputs.keyboard)
                    guard active, done.pending else { throw CancellationError() }
                    let clock = DispatchSource.makeTimerSource(queue: queue)
                    clock.schedule(deadline: .now(), repeating: .milliseconds(12), leeway: .milliseconds(2))
                    clock.setEventHandler { [weak self] in self?.graph?.tick(CACurrentMediaTime()) }
                    timer = clock
                    clock.resume()
                    if !done.finish(.success(())) { shutdown() }
                } catch {
                    shutdown()
                    done.finish(.failure(error))
                }
            }
        }
    }

    func read() async -> MacStageGraph.Reading? {
        await withCheckedContinuation { done in
            queue.async { [self] in done.resume(returning: graph?.read()) }
        }
    }

    func update(_ action: @escaping @Sendable (MacStageGraph) -> Void) {
        queue.async { [self] in
            if active, let graph { action(graph) }
        }
    }

    func close() {
        lock.withLock { cancelled = true }
        queue.async { [self] in shutdown() }
    }

    private func shutdown() {
        timer?.cancel()
        timer = nil
        graph?.stop()
        graph = nil
    }
}

@MainActor @Observable
final class StageLive {
    @ObservationIgnored private var session: StageSession?
    @ObservationIgnored private var job: Task<Void, Never>?
    @ObservationIgnored private var bank: StageBank?
    @ObservationIgnored private var testNote: Task<Void, Never>?
    @ObservationIgnored private var checkingController = 0
    @ObservationIgnored private var currentSong: UUID?
    @ObservationIgnored private var masterLevel: Double = 0
    @ObservationIgnored var reserve: () -> Bool = { true }
    @ObservationIgnored var release: () -> Void = {}
    private(set) var inputs = StageInputs()
    private(set) var status: String?
    private(set) var running = false
    private(set) var held = false
    private(set) var reading: MacStageGraph.Reading?
    private(set) var failure: String?
    private(set) var dryLevel: Double = 0.7
    private(set) var hasKeys = false
    var active: Bool { running || status != nil }

    func start(_ sounds: StageBank, at cue: StudioScore.Cue, inputs: StageInputs, master: Double) {
        guard !active else { return }
        failure = nil
        guard sounds.missing.isEmpty, let initial = sounds.scenes[cue.id] else {
            failure = "Assign a local sound to each active part before going live."
            return
        }
        guard !sounds.programs.isEmpty, inputs.guitar || sounds.hasKeyboard else {
            failure = "Connect a guitar for Bloom or add a keyboard layer in Studio."
            return
        }
        guard reserve() else {
            failure = "Stop audio in the Mac mixer before opening the stage."
            return
        }
        self.inputs = inputs
        masterLevel = master
        dryLevel = cue.guitar?.level ?? 0.7
        let session = StageSession()
        self.session = session
        bank = sounds
        hasKeys = sounds.hasKeyboard
        currentSong = cue.id.row
        status = "Preparing instruments…"
        job = Task { [weak self] in
            guard let self else { return }
            do {
                if inputs.guitar {
                    status = "Waiting for audio input access…"
                    guard await AVCaptureDevice.requestAccess(for: .audio) else {
                        throw LibraryError("Allow Keyframe microphone access in System Settings to use the guitar input.")
                    }
                }
                var nodes: [AVAudioUnit] = []
                for (i, program) in sounds.programs.enumerated() {
                    try Task.checkCancellation()
                    status = "Opening \(i + 1)/\(sounds.programs.count) · \(sounds.names[i])"
                    do { nodes.append(try await program.load()) }
                    catch { throw LibraryError("\(sounds.names[i]) · \(error.localizedDescription)") }
                }
                try Task.checkCancellation()
                status = "Opening audio…"
                try await session.open(nodes, scene: initial, inputs: inputs)
                try Task.checkCancellation()
                // A late device callback must never unmute a canceled session.
                let dry = inputs.guitar && inputs.dry ? dryLevel : 0
                let level = masterLevel
                session.update {
                    $0.setDry(dry)
                    $0.setLevel(level)
                }
                status = nil
                running = true
                while true {
                    try await Task.sleep(for: .milliseconds(100))
                    let sample = await session.read()
                    try Task.checkCancellation()
                    guard let sample, sample.running else {
                        throw LibraryError("The audio device changed. Check your output and start Live again.")
                    }
                    reading = sample
                    if inputs.keyboard != 0 {
                        checkingController = (checkingController + 1) % 5
                        if checkingController == 0 {
                            let connected = await Task.detached(priority: .utility) {
                                (0..<MIDIGetNumberOfSources()).contains { MIDIGetSource($0) == inputs.keyboard }
                            }.value
                            try Task.checkCancellation()
                            if !connected {
                                session.update { $0.releaseKeys() }
                                failure = "MIDI keyboard disconnected. Notes released. Restart Live to choose an input."
                            } else { failure = nil }
                        }
                    }
                }
            } catch {
                guard !Task.isCancelled, self.session === session else { return }
                stop()
                failure = error.localizedDescription
            }
        }
    }

    func recall(_ cue: StudioScore.Cue) {
        guard running, let scene = bank?.scenes[cue.id] else { return }
        let newSong = currentSong != cue.id.row
        currentSong = cue.id.row
        if newSong { held = false }
        session?.update { graph in
            if newSong { graph.setHold(false) }
            // Indexes are fixed and checked when the bank is built.
            do { try graph.recall(scene.cue, routes: scene.routes, fade: scene.cue.fade, now: CACurrentMediaTime()) }
            catch { graph.stop() }
        }
    }

    func setMaster(_ value: Double) {
        masterLevel = value
        if running { session?.update { $0.setLevel(value) } }
    }

    func monitor(_ on: Bool) {
        guard running, inputs.guitar else { return }
        inputs.dry = on
        setDry(dryLevel)
    }

    func setDry(_ value: Double) {
        dryLevel = value
        let gain = inputs.guitar && inputs.dry ? value : 0
        session?.update { $0.setDry(gain) }
    }

    func toggleHold() {
        guard running, inputs.guitar else { return }
        held.toggle()
        let value = held
        session?.update { $0.setHold(value) }
    }

    /// One brief input note for checking the keyboard routing without a
    /// controller. Note-off travels through the same transpose path.
    func strike(_ note: UInt8) {
        guard running else { return }
        testNote?.cancel()
        session?.update { graph in
            graph.releaseKeys()
            graph.keyboard(0x90, note, 76)
        }
        testNote = Task { [weak self] in
            do { try await Task.sleep(for: .milliseconds(720)) } catch { return }
            self?.session?.update { $0.keyboard(0x80, note, 0) }
        }
    }

    func stop() {
        job?.cancel()
        job = nil
        testNote?.cancel()
        testNote = nil
        session?.close()
        if session != nil { release() }
        session = nil
        bank = nil
        status = nil
        failure = nil
        reading = nil
        running = false
        held = false
        hasKeys = false
        inputs = StageInputs()
        currentSong = nil
    }
}
