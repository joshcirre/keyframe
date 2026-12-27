import CoreAudio
import Foundation
import KeyframeKit
import KeyframePlayback

/// A driver or plug-in may stall, fail to reply, or finish long after Stop.
/// One gate per request. The worker owns any late result and must discard it.
final class StageOpening<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<Value, Error>?
    var pending: Bool { lock.withLock { continuation != nil } }

    func wait(seconds: Double = 15, problem: String, start: (StageOpening<Value>) -> Void) async throws -> Value {
        let value: Value = try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                lock.withLock { self.continuation = continuation }
                guard !Task.isCancelled else { finish(.failure(CancellationError())); return }
                DispatchQueue.global().asyncAfter(deadline: .now() + seconds) { [weak self] in
                    self?.finish(.failure(LibraryError(problem)))
                }
                start(self)
            }
        } onCancel: { self.finish(.failure(CancellationError())) }
        try Task.checkCancellation()
        return value
    }

    @discardableResult
    func finish(_ result: Result<Value, Error>) -> Bool {
        let callback = lock.withLock {
            defer { continuation = nil }
            return continuation
        }
        callback?.resume(with: result)
        return callback != nil
    }
}

/// The device UID is a Mac preference. Never send it along with a show or
/// switch the system default on behalf of Studio.
struct RehearsalOutput: Identifiable, Codable, Equatable, Sendable {
    let id: String
    let name: String

    private static let preference = "Keyframe.Studio.RehearsalOutput"

    static func saved(in defaults: UserDefaults) -> Self? {
        guard let data = defaults.data(forKey: preference) else { return nil }
        return try? JSONDecoder().decode(Self.self, from: data)
    }

    static func store(_ value: Self?, in defaults: UserDefaults) {
        if let value, let data = try? JSONEncoder().encode(value) {
            defaults.set(data, forKey: preference)
        } else {
            defaults.removeObject(forKey: preference)
        }
    }

    private static let system = AudioObjectID(kAudioObjectSystemObject)
    private static func address(_ selector: AudioObjectPropertySelector) -> AudioObjectPropertyAddress {
        .init(mSelector: selector, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
    }

    private static func number(_ object: AudioObjectID, _ selector: AudioObjectPropertySelector) -> UInt32 {
        var key = address(selector)
        var result: UInt32 = 0, count = UInt32(MemoryLayout<UInt32>.size)
        return AudioObjectGetPropertyData(object, &key, 0, nil, &count, &result) == noErr ? result : 0
    }

    private static func text(_ object: AudioObjectID, _ selector: AudioObjectPropertySelector) -> String? {
        var key = address(selector)
        var result: Unmanaged<CFString>?
        var count = UInt32(MemoryLayout.size(ofValue: result))
        guard AudioObjectGetPropertyData(object, &key, 0, nil, &count, &result) == noErr else { return nil }
        return result?.takeRetainedValue() as String?
    }

    static var systemDevice: AudioObjectID { number(system, kAudioHardwarePropertyDefaultOutputDevice) }
    static func uid(_ device: AudioObjectID) -> String? {
        guard device != kAudioObjectUnknown, number(device, kAudioDevicePropertyDeviceIsAlive) != 0 else { return nil }
        return text(device, kAudioDevicePropertyDeviceUID)
    }

    private static func outputs() -> [AudioObjectID] {
        var key = address(kAudioHardwarePropertyDevices)
        var count: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(system, &key, 0, nil, &count) == noErr, count > 0 else { return [] }
        var ids = [AudioObjectID](repeating: 0, count: Int(count) / MemoryLayout<AudioObjectID>.size)
        guard AudioObjectGetPropertyData(system, &key, 0, nil, &count, &ids) == noErr else { return [] }
        return ids.filter { object in
            var outputs = address(kAudioDevicePropertyStreams)
            outputs.mScope = kAudioDevicePropertyScopeOutput
            var size: UInt32 = 0
            return object != 0 && AudioObjectGetPropertyDataSize(object, &outputs, 0, nil, &size) == noErr && size > 0
        }
    }

    static func available() -> [RehearsalOutput] {
        outputs().compactMap { object -> RehearsalOutput? in
            guard let id = uid(object), let name = text(object, kAudioObjectPropertyName) else { return nil }
            return .init(id: id, name: name)
        }.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    /// A driver can still report a name, rate and "alive" status but block
    /// during I/O registration. If that happens in AudioQueueStart it holds
    /// the process-wide queue lock. Probe only the intended device first,
    /// without starting it. Another output can then open on a fresh worker.
    private final class Registrations: @unchecked Sendable {
        let lock = NSLock()
        var pending = Set<AudioObjectID>()
    }
    private static let registrations = Registrations()
    static func check(_ selected: String?, system: AudioObjectID) throws -> String {
        let device = selected.map { key in outputs().first(where: { uid($0) == key }) ?? 0 } ?? system
        let failed = LibraryError("This output is unavailable. Choose another device with the speaker button.")
        guard let key = uid(device), selected == nil || key == selected else { throw failed }
        let test = registrations
        guard test.lock.withLock({ test.pending.insert(device).inserted }) else { throw failed }
        defer { _ = test.lock.withLock { test.pending.remove(device) } }
        var token: AudioDeviceIOProcID?
        guard AudioDeviceCreateIOProcIDWithBlock(&token, device, nil, { _, _, _, _, _ in }) == noErr,
              let token else { throw failed }
        guard AudioDeviceDestroyIOProcID(device, token) == noErr else { throw failed }
        return key
    }
}

@MainActor protocol StageOutput: AnyObject {
    func prepare(through uid: String?) async throws
    func play(_ tracks: [Data], gains: [Double], pans: [Double], fade: Double, align: Bool) throws
    func adjust(_ gains: [Double])
    func silence()
    func stop()
    var playhead: Int { get }
    var onDeviceChange: (@MainActor () -> Void)? { get set }
}

@MainActor
final class StageSpeakers: StageOutput {
    private var device = OutputDevice()
    private var target: String?
    var playhead: Int { device.deck.playhead }
    var onDeviceChange: (@MainActor () -> Void)?

    func prepare(through uid: String? = nil) async throws {
        try Task.checkCancellation()
        if target != uid { stop() }
        target = uid
        let attempt = device
        try await attempt.start(through: uid) { [weak self, weak attempt] in
            guard let self, let attempt, self.device === attempt else { return }
            self.onDeviceChange?()
        }
        try Task.checkCancellation()
        guard device === attempt else { throw CancellationError() }
    }

    func play(_ tracks: [Data], gains: [Double], pans: [Double], fade: Double, align: Bool) throws {
        try device.deck.queue(tracks, gains: gains, pans: pans, fade: fade, align: align)
    }

    func adjust(_ gains: [Double]) { device.deck.adjust(gains) }
    func silence() { device.deck.silence() }
    func stop() {
        device.stop()
        // A hung USB driver must not hold the next output or consume its audio.
        device = OutputDevice()
        target = nil
    }
}

private final class OutputDevice: @unchecked Sendable {
    let deck = CueDeck()
    private let queue = DispatchQueue(label: "com.keyframe.studio.output", qos: .userInitiated)
    private var watch: DispatchSourceTimer?

    func start(through uid: String?, changed: @escaping @MainActor @Sendable () -> Void) async throws {
        try await StageOpening<Void>().wait(seconds: 8, problem: "Mac audio couldn’t open. Use the speaker button to choose a rehearsal output.") { done in
            queue.async { [self] in
                guard done.pending else { return }
                if watch != nil { done.finish(.success(())); return }
                do {
                    let system = uid == nil ? RehearsalOutput.systemDevice : kAudioObjectUnknown
                    let route = try RehearsalOutput.check(uid, system: system)
                    guard done.pending else { return }
                    guard deck.openOutput(route) else {
                        throw LibraryError("Check the Mac output or select another device with the speaker button.")
                    }
                    let timer = DispatchSource.makeTimerSource(queue: queue)
                    timer.schedule(deadline: .now() + .milliseconds(600), repeating: .milliseconds(350))
                    timer.setEventHandler { [weak self] in
                        guard let self, self.watch != nil else { return }
                        guard self.deck.outputRunning, uid != nil || RehearsalOutput.systemDevice == system else {
                            self.shutdown()
                            Task { @MainActor in changed() }
                            return
                        }
                    }
                    watch = timer
                    timer.resume()
                    if !done.finish(.success(())) { shutdown() }
                } catch {
                    shutdown()
                    done.finish(.failure(error))
                }
            }
        }
    }

    func stop() {
        deck.silence()
        queue.async { [self] in shutdown() }
    }

    private func shutdown() {
        watch?.cancel()
        watch = nil
        deck.closeOutput()
    }
}
