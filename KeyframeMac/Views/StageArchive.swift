import CryptoKit
import Foundation
import KeyframeKit
import Observation

extension StageStem {
    /// Names do not disclose song, device or preset names on disk. Bump this
    /// namespace for any change to the renderer that invalidates saved audio.
    var fileKey: String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        guard let body = try? encoder.encode(self) else { return "" }
        return "v1-" + SHA256.hash(data: body).map { String(format: "%02x", $0) }.joined()
    }
}

/// Explicitly prepared sound checks stay on the Mac. No samples go in the
/// library, iCloud, deliveries or backups. Each write is independently atomic,
/// so a disconnected iPad or cancellation preserves finished work.
actor StageArchive {
    private let root: URL
    init(root: URL = URL.applicationSupportDirectory.appending(path: "Keyframe/PreparedSounds")) {
        self.root = root
    }

    private func folder(_ set: UUID) -> URL { root.appending(path: set.uuidString, directoryHint: .isDirectory) }
    private func file(_ key: String, in set: UUID) -> URL { folder(set).appending(path: key + ".pcm") }

    private func files(_ set: UUID) -> Set<String> {
        let files = (try? FileManager.default.contentsOfDirectory(at: folder(set), includingPropertiesForKeys: nil)) ?? []
        return Set(files.filter { $0.pathExtension == "pcm" }.map { $0.deletingPathExtension().lastPathComponent })
    }

    struct Inventory: Sendable {
        var valid = Set<String>()
        var damaged = Set<String>()
    }

    func inventory(_ set: UUID) async -> Inventory {
        var result = Inventory()
        for key in files(set) {
            guard !Task.isCancelled else { break }
            if checkedFile(key, in: set) != nil { result.valid.insert(key) }
            else { result.damaged.insert(key) }
            // A large saved set should not make the first Listen wait.
            await Task.yield()
        }
        return result
    }

    private func checksum(_ key: String, _ body: Data) -> SHA256.Digest {
        var digest = SHA256()
        digest.update(data: Data(key.utf8))
        digest.update(data: body)
        return digest.finalize()
    }

    func audio(_ stem: StageStem, in set: UUID) -> Data? {
        guard let data = checkedFile(stem.fileKey, in: set), data.count == stem.phrase.frames * 4 + 32 else { return nil }
        return Data(data.dropFirst(32))
    }

    // Bind the actual sound to its recipe as well as checking its bytes.
    // Another valid sound of the same duration must not pass for this one.
    private func checkedFile(_ key: String, in set: UUID) -> Data? {
        let url = file(key, in: set)
        guard !key.isEmpty, let info = try? url.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey, .isSymbolicLinkKey]),
              info.isRegularFile == true, info.isSymbolicLink != true, let length = info.fileSize,
              (22_050 * 4 + 32...StudioPhrase.longest * 4 + 32).contains(length), length % 4 == 0,
              let data = try? Data(contentsOf: url), data.count == length else { return nil }
        guard data.prefix(32).elementsEqual(checksum(key, data.dropFirst(32))) else { return nil }
        return data
    }

    func save(_ data: Data, stem: StageStem, in set: UUID) throws {
        try Task.checkCancellation()
        try stem.phrase.validate()
        let key = stem.fileKey
        guard !key.isEmpty, data.count == stem.phrase.frames * 4 else {
            throw LibraryError("Incomplete audio. Try this sound again.")
        }
        var dir = folder(set)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        var flags = URLResourceValues()
        flags.isExcludedFromBackup = true
        try dir.setResourceValues(flags)
        let contents = Data(checksum(key, data)) + data
        try contents.write(to: file(key, in: set), options: .atomic)
    }

    func remove(_ set: UUID, keeping keys: Set<String> = []) throws {
        for key in files(set).subtracting(keys) {
            try Task.checkCancellation()
            try FileManager.default.removeItem(at: file(key, in: set))
        }
    }
}

struct PreparationPlan {
    struct Job {
        let stem: StageStem
        let name: String
        let key: String
        var remote: Bool {
            if case .iPad = stem.source { return true }
            return false
        }
    }
    var jobs: [Job] = []
    var issues: [String] = []
    var bytes: Int64 = 0

    init() {}

    init(cues: [StudioScore.Cue], includeMuted: Bool, route: (StudioScore.Layer, StudioScore.Cue) -> StageRoute) {
        var unique = Set<StageStem>()
        var missing = Set<StageBinding>()
        for cue in cues {
            for layer in cue.layers where includeMuted || layer.level > 0 {
                let mapping = route(layer, cue)
                for page in 0..<StudioPhrase.pages(cue) {
                    guard let stem = mapping.stem(cue, layer: layer, page: page) else {
                        if missing.insert(StageBinding(cue, layer)).inserted {
                            issues.append("\(cue.title) · \(layer.id) · \(mapping.problem ?? "Choose a Mac sound.")")
                        }
                        break
                    }
                    guard unique.insert(stem).inserted else { continue }
                    jobs.append(Job(stem: stem, name: "\(cue.title) · \(cue.name) · \(layer.id)", key: stem.fileKey))
                    bytes += Int64(stem.phrase.frames * 4)
                }
            }
        }
    }
}

@MainActor @Observable
final class PreparedSounds {
    private(set) var currentSet: UUID?
    private(set) var saved: Set<String> = []
    private(set) var damaged: Set<String> = []
    private(set) var completed = 0
    private(set) var progress: String?
    private(set) var issues: [String] = []
    private(set) var result: String?
    @ObservationIgnored private let archive: StageArchive
    @ObservationIgnored private var task: Task<Void, Never>?
    @ObservationIgnored private var generation = UUID()

    init(_ archive: StageArchive) { self.archive = archive }
    var busy: Bool { progress != nil }

    func open(_ set: UUID?) {
        guard set != currentSet else { return }
        cancel()
        currentSet = set
        saved = []
        damaged = []
        issues = []
        result = nil
        guard let set else { return }
        let token = generation
        task = Task { [weak self, archive] in
            let stored = await archive.inventory(set)
            guard self?.generation == token else { return }
            self?.saved = stored.valid
            self?.damaged = stored.damaged
            self?.task = nil
        }
    }

    func read(_ stem: StageStem, set: UUID) async -> Data? {
        guard currentSet == set else { return nil }
        let data = await archive.audio(stem, in: set)
        if currentSet == set, !Task.isCancelled {
            let key = stem.fileKey
            if data != nil {
                saved.insert(key)
                damaged.remove(key)
            } else if saved.remove(key) != nil {
                damaged.insert(key)
            }
        }
        return data
    }

    func cancel() {
        generation = UUID()
        task?.cancel()
        task = nil
        progress = nil
    }

    func forget() async {
        guard let set = currentSet, !busy else { return }
        cancel()
        let token = generation
        progress = "Removing local audio…"
        defer { if generation == token { progress = nil } }
        do {
            try await archive.remove(set)
            guard generation == token else { return }
            saved = []
            damaged = []
            issues = []
            result = "Saved audio removed. Your set is unchanged."
        } catch { if generation == token { issues = [error.localizedDescription] } }
    }

    func start(_ plan: PreparationPlan, refresh: Bool, paired: Set<UUID>, storage: StudioStorage,
               render: @escaping StudioStage.Renderer) {
        guard let set = currentSet, !busy else { return }
        cancel()
        result = nil
        issues = plan.issues
        completed = 0
        progress = "Reading saved sounds…"
        let token = generation
        task = Task { [weak self, archive] in
            guard let self else { return }
            defer { if generation == token { progress = nil; task = nil } }
            let stored = await archive.inventory(set)
            guard generation == token else { return }
            saved = stored.valid
            damaged = stored.damaged
            var requests = StageRequests(paired: paired)
            var verified = 0
            for job in plan.jobs {
                guard generation == token else { return }
                progress = job.name
                do {
                    if !refresh, saved.contains(job.key) {
                        try Task.checkCancellation()
                    } else {
                        let data = try await requests.render(job.stem, using: storage, renderer: render)
                        try Task.checkCancellation()
                        try await archive.save(data, stem: job.stem, in: set)
                        try Task.checkCancellation()
                        saved.insert(job.key)
                        damaged.remove(job.key)
                    }
                    verified += 1
                } catch {
                    guard generation == token else { return }
                    issues.append(job.name + " · " + error.localizedDescription)
                }
                completed += 1
            }
            guard generation == token else { return }
            result = "\(verified) of \(plan.jobs.count) sounds verified on this Mac."
        }
    }
}
