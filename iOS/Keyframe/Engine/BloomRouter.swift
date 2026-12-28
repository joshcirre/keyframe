import AVFoundation
import KeyframeKit
import Synchronization

/// One immutable set of destinations per audio graph. A slot changes its
/// destination by a single atomic store. The render block never touches a
/// channel strip, SwiftUI, locks, dictionaries or the main queue.
final class BloomOutput: @unchecked Sendable {
    struct Destination {
        let id: UUID
        let send: AUScheduleMIDIEventBlock
    }

    private final class Port {
        let selected = Atomic<Int>(-1)
        let low = Atomic<UInt64>(0)
        let high = Atomic<UInt64>(0)

        func record(_ note: UInt8, on: Bool) {
            let bit = UInt64(1) << (note & 63)
            if note < 64 {
                if on { low.bitwiseOr(bit, ordering: .relaxed) }
                else { low.bitwiseAnd(~bit, ordering: .relaxed) }
            } else {
                if on { high.bitwiseOr(bit, ordering: .relaxed) }
                else { high.bitwiseAnd(~bit, ordering: .relaxed) }
            }
        }
    }

    private let targets: [Destination]
    private let ports = (0..<6).map { _ in Port() }
    private let sent = Atomic<UInt64>(0)
    var eventCount: UInt64 { sent.load(ordering: .relaxed) }

    init(_ targets: [Destination]) { self.targets = targets }

    func block() -> AUMIDIOutputEventBlock {
        { [self] _, cable, length, bytes in
            guard cable == 0, length == 3, bytes[1] < 128, bytes[2] < 128 else { return noErr }
            let slot = Int(bytes[0] & 15)
            let status = bytes[0] & 0xF0
            guard slot < 6, status == 0x80 || status == 0x90 || status == 0xB0 || status == 0xE0 else { return noErr }
            let port = ports[slot]
            let target = port.selected.load(ordering: .acquiring)
            guard target >= 0 else { return noErr }
            let noteOn = status == 0x90 && bytes[2] > 0
            if noteOn || status == 0x80 || status == 0x90 { port.record(bytes[1], on: noteOn) }
            // Each slot plays a separate AU on its first channel. The original
            // notes, dynamics (including CC11) and steel bend bypass keyboard processing.
            // The guitar and instrument nodes can have different sample
            // rates and starting times. Sending the input's absolute time to
            // another node can queue notes past a panic or section change.
            send(target, status, bytes[1], bytes[2])
            if noteOn && port.selected.load(ordering: .acquiring) != target {
                send(target, 0x80, bytes[1], 0)
            }
            sent.wrappingAdd(1, ordering: .relaxed)
            return noErr
        }
    }

    private func send(_ target: Int, _ byte: UInt8, _ a: UInt8, _ b: UInt8) {
        var message = (byte, a, b)
        withUnsafeBytes(of: &message) { raw in
            targets[target].send(AUEventSampleTimeImmediate, 0, 3, raw.baseAddress!.assumingMemoryBound(to: UInt8.self))
        }
    }

    /// Release exactly what the old route held, including a plugin that ignores CC123.
    @MainActor
    func select(_ lanes: [BloomScene.Lane], excluding disconnected: UUID? = nil) {
        for (index, port) in ports.enumerated() {
            let id = lanes.first { $0.slot == index + 1 }?.channelID
            let next = targets.firstIndex { $0.id == id } ?? -1
            if next == port.selected.load(ordering: .acquiring) { continue }
            let old = port.selected.exchange(-1, ordering: .acquiringAndReleasing)
            if old >= 0 {
                let low = port.low.exchange(0, ordering: .relaxed)
                let high = port.high.exchange(0, ordering: .relaxed)
                // The instrument process can disappear with notes held.
                // Release the other destinations without calling the dead AU.
                if targets[old].id == disconnected { continue }
                for note: UInt8 in 0..<128 where (note < 64 ? low : high) & (1 << (note & 63)) != 0 {
                    send(old, 0x80, note, 0)
                }
                send(old, 0xB0, 64, 0)
                send(old, 0xB0, 123, 0)
                send(old, 0xB0, 120, 0)
                send(old, 0xE0, 0, 64)
                send(old, 0xB0, 11, 127)
            }
            port.selected.store(next, ordering: .releasing)
        }
    }
}

/// The dry signal never passes through this router. It stays on the guitar
/// strip, independent of arming, panic and the mix for each section.
@MainActor @Observable
final class BloomRouter {
    private(set) var scene: BloomScene?
    private(set) var isEnabled = false
    private(set) var issue: String?
    private(set) var warning: String?
    private(set) var activeParts = 0
    @ObservationIgnored private(set) var output: BloomOutput?
    @ObservationIgnored private weak var source: AUAudioUnit?
    @ObservationIgnored private var parameters: [String: AUParameter] = [:]
    @ObservationIgnored private var song: PerformanceSong?
    @ObservationIgnored private var targets: [UUID: ObjectIdentifier] = [:]

    private func set(_ id: String, _ value: Float) {
        guard let p = parameters[id], p.value != value else { return }
        p.value = value
    }

    func setEnabled(_ enabled: Bool) {
        guard enabled, let scene, issue == nil, let source, !source.shouldBypassEffect else {
            isEnabled = false
            output?.select([])
            set("hold", 0)
            set("enable", 0)
            return
        }
        output?.select(scene.lanes)
        set("enable", 1)
        isEnabled = true
    }

    /// The extension also disarms on a graph reset or when the player taps
    /// Panic in its own editor. Let the instrument tell the stage what changed.
    func reconcile(canArm: Bool) {
        guard let scene, issue == nil, let source, let armed = parameters["enable"] else { return }
        guard canArm else {
            if isEnabled || armed.value >= 0.5 { setEnabled(false) }
            return
        }
        let current = !source.shouldBypassEffect && armed.value >= 0.5
        guard current != isEnabled else { return }
        output?.select(current ? scene.lanes : [])
        isEnabled = current
    }

    func panic() {
        guard scene != nil else { return }
        setEnabled(false)
        set("panic", 1)
        set("panic", 0)
    }

    func disconnect() {
        setEnabled(false)
        source?.midiOutputEventBlock = nil
        discard()
    }

    /// Keep the current cue for Retry, but never ask a lost extension for
    /// parameters, MIDI events or plug-in state during recovery.
    func unitDisconnected(_ unit: AVAudioUnit, in channelID: UUID) {
        if source === unit.auAudioUnit {
            isEnabled = false
            source = nil
            parameters = [:]
            output?.select([])
            output = nil
            targets = [:]
        } else if targets[channelID] == ObjectIdentifier(unit) {
            output?.select([], excluding: channelID)
            setEnabled(false)
        }
    }

    /// After a media services reset, even asking the old AU to stop is unsafe.
    func discard() {
        isEnabled = false
        source = nil
        parameters = [:]
        output = nil
        targets = [:]
        scene = nil
        song = nil
        issue = nil
        warning = nil
        activeParts = 0
    }

    func graphChanged(_ strips: [ChannelStrip]) {
        if let song { recall(song, strips: strips) }
    }

    func recall(_ preset: PerformanceSong, strips: [ChannelStrip]) {
        guard let next = preset.bloom else {
            if scene != nil { disconnect() }
            return
        }
        let previous = song
        let wasEnabled = isEnabled
        warning = nil
        song = preset
        scene = next
        activeParts = next.lanes.filter { lane in
            preset.channelStates.contains { $0.channelId == lane.channelID && $0.muted != true && ($0.volume ?? 1) > 0 }
        }.count
        guard let guitar = strips.first(where: { $0.id == next.inputID && $0.kind == .audioInput }),
              let effect = guitar.effectSlots.first(where: { $0.id == next.effectID }),
              !effect.isBypassed, let au = effect.audioUnit?.auAudioUnit,
              !au.midiOutputNames.isEmpty else {
            setEnabled(false)
            issue = "Check the Bloom insert on the guitar input."
            return
        }
        let available = strips.filter { $0.bloomSlot != nil && $0.instrument != nil }
        let identities = Dictionary(uniqueKeysWithValues: available.compactMap { strip in
            strip.instrument.map { (strip.id, ObjectIdentifier($0)) }
        })
        if source !== au || output == nil || identities != targets {
            setEnabled(false)
            source?.midiOutputEventBlock = nil
            source = au
            targets = identities
            parameters = Dictionary((au.parameterTree?.allParameters ?? []).map { ($0.identifier, $0) },
                                    uniquingKeysWith: { first, _ in first })
            let router = BloomOutput(available.compactMap { strip in
                guard let send = strip.instrument?.auAudioUnit.scheduleMIDIEventBlock else { return nil }
                return BloomOutput.Destination(id: strip.id, send: send)
            })
            output = router
            au.midiOutputEventBlock = router.block()
        }
        guard ["enable", "panic", "key", "tempo", "dynamics", "slot1On", "slot6Style"].allSatisfy({ parameters[$0] != nil }) else {
            setEnabled(false)
            issue = "Update Bloom to 0.3.0 or later, then reopen this set."
            return
        }
        let playable = next.lanes.filter { lane in
            (1...6).contains(lane.slot) && available.contains {
                $0.id == lane.channelID && $0.bloomSlot == lane.slot && $0.instrument?.auAudioUnit.scheduleMIDIEventBlock != nil
            }
        }
        guard !playable.isEmpty else {
            setEnabled(false)
            issue = "No Bloom instruments could load. Check the channels and retry."
            return
        }
        issue = nil
        if playable.count != next.lanes.count {
            let missing = next.lanes.filter { !playable.contains($0) }.map { lane in
                strips.first { $0.id == lane.channelID }?.name ?? "Part \(lane.slot)"
            }
            warning = "Unavailable · " + missing.joined(separator: ", ")
            scene?.lanes = playable
            activeParts = playable.filter { lane in
                preset.channelStates.contains { $0.channelId == lane.channelID && $0.muted != true && ($0.volume ?? 1) > 0 }
            }.count
        }
        // Bloom disarms when key or channel changes. Send a fresh rising edge
        // after all assignments. A simple mix change must not retrigger a chord.
        let newKey = Self.key(preset)
        let remap = previous?.bloom?.lanes.contains { old in
            next.lanes.contains { $0.slot == old.slot && $0.channelID != old.channelID }
        } ?? false
        if remap || parameters["key"]?.value != newKey { setEnabled(false) }
        set("key", newKey)
        set("tempo", Float(preset.bpm ?? 0))
        set("capo", Float(next.setup.capo ?? 0))
        set("dynamics", Float(next.setup.dynamics ?? 60))
        set("gate", Float(next.setup.gate ?? -55))
        set("ending", 0)
        set("fade", Float(next.setup.fade ?? 4))
        set("follow", 2)
        set("bassNote", 1)
        set("swell", 0)
        set("bendRange", 2)
        for slot in 1...6 {
            let prefix = "slot\(slot)"
            let lane = playable.first { $0.slot == slot }
            if lane == nil { set(prefix + "On", 0) }
            set(slot == 1 ? "midiChannel" : prefix + "Channel", Float(slot))
            guard let lane else { continue }
            set(prefix + "Part", Float(Self.parts.firstIndex(of: lane.part) ?? 0))
            set(prefix + "Style", Float(Self.styles.firstIndex(of: lane.style) ?? 0))
            set(prefix + "Entry", 0)
            set(slot == 1 ? "velocity" : prefix + "Velocity", Float(lane.velocity))
            set(prefix + "On", 1)
        }
        setEnabled(wasEnabled)
    }

    private static let parts: [BloomPart] = [.pad, .strings, .synth, .steel, .bass]
    private static let styles: [BloomStyle] = [.simple, .strums, .eighths, .arpeggio, .fastArpeggio, .movingLine]

    private static func key(_ preset: PerformanceSong) -> Float {
        let root = preset.rootNote + (preset.scaleType == .minor ? 3 : 0)
        return Float((root % 12 + 12) % 12 + 1)
    }
}
