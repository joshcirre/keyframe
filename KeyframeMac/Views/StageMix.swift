import Foundation
import KeyframeKit

/// SetlistConverter groups identical programs on one strip, except when they
/// play different Bloom slots. Use its louder-fader rule on both Mac paths.
struct StageStrip: Hashable, Sendable {
    let channel: UUID?
    let plugin: String?
    let name: String?
    let patch: SoundPatch?
    let slot: Int?
    let substitute: StageProgram?

    init(_ layer: StudioScore.Layer, substitute: StageProgram?) {
        let named = layer.element.channel != nil
        channel = layer.channel?.id
        plugin = channel == nil ? layer.element.plugin : nil
        name = channel == nil && named ? layer.element.channel : nil
        patch = channel == nil ? layer.element.patch : nil
        slot = layer.slot
        self.substitute = substitute
    }
}

struct StageMix: Sendable {
    struct Track: Equatable, Sendable {
        let strip: StageStrip
        let stem: StageStem
        let name: String
        let pan: Double
        var gain: Double

        func sameAudio(as other: Track) -> Bool {
            strip == other.strip && stem == other.stem && pan == other.pan
        }
    }

    let location: StudioScore.Location
    let page: Int
    var tracks: [Track] = []
    var issues: [String: String] = [:]

    init(cue: StudioScore.Cue, page: Int, solo: String?, route: (StudioScore.Layer) -> StageRoute) {
        self.location = cue.id
        self.page = page
        for layer in cue.layers {
            let isSolo = solo == layer.id
            guard isSolo || (solo == nil && layer.level > 0) else { continue }
            let gain = isSolo && layer.level == 0 ? 0.7 : layer.level
            let mapping = route(layer)
            guard let stem = mapping.stem(cue, layer: layer, page: page) else {
                issues[layer.id] = mapping.problem ?? "Choose a Mac sound."
                continue
            }
            let strip = StageStrip(layer, substitute: mapping.substitute ? mapping.live : nil)
            if let index = tracks.firstIndex(where: { $0.strip == strip && $0.stem == stem }) {
                tracks[index].gain = max(tracks[index].gain, gain)
            } else {
                tracks.append(Track(strip: strip, stem: stem, name: layer.id, pan: layer.pan, gain: gain))
            }
        }
    }

    func sameAudio(as other: StageMix) -> Bool {
        location == other.location && page == other.page && issues == other.issues &&
            tracks.elementsEqual(other.tracks, by: { $0.sameAudio(as: $1) })
    }
}

/// Bounded memory only. Changing performance, dynamics, patch, native channel
/// revision or device results in a different key. Gains are applied downstream.
struct StageCache {
    private var buffers = [StageStem: Data]()
    private var order: [StageStem] = []
    private var cost = 0
    var limit = 64 * 1024 * 1024

    mutating func read(_ key: StageStem) -> Data? {
        guard let data = buffers[key] else { return nil }
        order.removeAll { $0 == key }
        order.append(key)
        return data
    }

    mutating func save(_ data: Data, for key: StageStem) {
        guard data.count <= limit else { return }
        if let existing = buffers[key] {
            order.removeAll { $0 == key }
            cost -= existing.count
        }
        while cost + data.count > limit, let first = order.first {
            cost -= buffers.removeValue(forKey: first)?.count ?? 0
            order.removeFirst()
        }
        order.append(key)
        buffers[key] = data
        cost += data.count
    }

    func contains(_ key: StageStem) -> Bool { buffers[key] != nil }
}
