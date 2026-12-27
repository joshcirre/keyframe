import Foundation

/// A performance uses the order of occurrences, including repeats of one song.
/// Nothing here changes the source song or the contents of a delivery.
public struct StudioScore: Equatable, Sendable {
    public struct Location: Hashable, Sendable {
        public let row: UUID
        public let cue: Int
        public init(row: UUID, cue: Int) { self.row = row; self.cue = cue }
    }
    public struct Cue: Identifiable, Equatable, Sendable {
        public let id: Location
        public let setID: UUID
        public let songID: UUID
        public let songIndex: Int
        public let title: String
        public let name: String
        public let notes: String
        public let key: MusicalKey?
        public let keyboardOffset: Int
        public let chartShift: Int
        public let bpm: Int
        public let inheritedTempo: Bool
        public let meter: String
        public let fade: Double
        public let bars: Int
        public let chords: [Chord]
        public let layers: [Layer]
        public let guitar: GuitarSetup?

        public var quarterNotesPerBar: Double {
            let ratio = meter.split(separator: "/").compactMap { Double($0) }
            guard ratio.count == 2, ratio[1] > 0 else { return 4 }
            return ratio[0] * 4 / ratio[1]
        }

        public var secondsPerBar: Double { quarterNotesPerBar * 60 / Double(bpm) }
        public var duration: Double { Double(bars) * secondsPerBar }
        public var isTestChord: Bool { chords.isEmpty }
        public var soundingChords: [String] {
            let flats = key?.name.contains(where: { "b♭".contains($0) }) == true || key?.name == "F"
            return chords.map { $0.shifted(by: chartShift, flats: flats) }
        }
        public var chordLabel: String {
            if !chords.isEmpty { return soundingChords.joined(separator: "  ·  ") }
            return (key?.name ?? "C") + " test chord"
        }
        public var audible: [Layer] { layers.filter { $0.level > 0 } }
    }

    public struct Layer: Equatable, Sendable, Identifiable {
        public var id: String { element.name }
        public let element: Element
        public let slot: Int?
        public let level: Double
        public let hasCueLevel: Bool
        public let pan: Double
        public let channel: DeviceInventory.Channel?
    }

    public let cues: [Cue]

    public init(_ draft: StudioDraft, device: DeviceInventory? = nil) throws {
        try draft.validate()
        var tempo = 120
        var output: [Cue] = []
        for (index, entry) in draft.entries.enumerated() {
            let song = entry.song
            let slots = try song.bloomSlots()
            let sections = song.sections ?? []
            if let bpm = entry.tempo { tempo = Self.tempo(bpm) }
            let key = entry.soundingKey
            let transpose: Int
            if let key, let played = song.playedKey {
                let from = Self.playedRoot(played, asMinor: key.isMinor)
                let steps = (key.pitchClass - from + 12) % 12
                transpose = steps > 6 ? steps - 12 : steps
            } else { transpose = 0 }
            let setup = song.usesBloom ? (draft.guitar ?? GuitarSetup()) : nil
            let names = (song.elements ?? []).map { element -> DeviceInventory.Channel? in
                guard let device else { return nil }
                if let named = element.channel {
                    let found = device.channels.filter { $0.name.caseInsensitiveCompare(named) == .orderedSame }
                    if found.count == 1 { return found.first }
                }
                guard let plugin = element.plugin,
                      let match = StudioProbe.match(plugin: plugin, patch: element.patch, slot: slots[element.name]) else { return nil }
                let found = device.channels.filter { $0.instrumentMatch == match && $0.kind == .instrument }
                return found.count == 1 ? found.first : nil
            }
            for number in 0..<max(1, sections.count) {
                let section = sections.isEmpty ? nil : sections[number]
                let levels = song.cueLevels(at: number)
                let layers = (song.elements ?? []).enumerated().map { n, part in
                    let channel = names[n]
                    // New iPad instruments start at unity. Named channels may
                    // inherit the actual fader from a recent iPad report.
                    let gain = levels.map { $0[part.name] ?? 0 } ?? channel?.volume ?? 1
                    return Layer(element: part, slot: slots[part.name], level: min(max(gain, 0), 1),
                                 hasCueLevel: levels != nil, pan: min(max(channel?.pan ?? 0, -1), 1), channel: channel)
                }
                let chords = section?.chords ?? []
                let notes = [section?.notes, entry.notes, song.notes].compactMap { $0 }.filter { !$0.isEmpty }
                output.append(Cue(id: Location(row: entry.id, cue: number), setID: draft.id, songID: song.id,
                    songIndex: index, title: entry.title,
                    name: section?.name ?? "Full song", notes: notes.joined(separator: "\n"),
                    key: key, keyboardOffset: transpose,
                    chartShift: (key?.pitchClass ?? 0) - (song.key?.pitchClass ?? key?.pitchClass ?? 0), bpm: tempo, inheritedTempo: entry.tempo == nil,
                    meter: song.timeSignature ?? "4/4", fade: section?.fadeSeconds ?? 0,
                    bars: section?.bars ?? max(1, chords.count), chords: chords, layers: layers, guitar: setup))
            }
        }
        cues = output
    }

    public static func tempo(_ bpm: Double) -> Int { Int(min(max(bpm, 20), 300).rounded()) }
    public static func playedRoot(_ played: MusicalKey, asMinor minor: Bool) -> Int {
        guard played.isMinor != minor else { return played.pitchClass }
        return (played.pitchClass + (minor ? 9 : 3)) % 12
    }
}

extension LibrarySong {
    /// nil means use the channel faders. An explicit empty mix means silence.
    public func cueLevels(at index: Int) -> [String: Double]? {
        guard usesSectionMix, let sections, sections.indices.contains(index) else { return nil }
        return Dictionary((sections[index].elements ?? []).map { ($0.element, $0.level) }, uniquingKeysWith: max)
    }
}
