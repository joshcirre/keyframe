import XCTest
@testable import KeyframeKit

final class ScoreTests: XCTestCase {
    func testOccurrencesFadersChordsAndCarry() throws {
        var song = LibrarySong(title: "Sample", key: try MusicalKey("D"), playedKey: try MusicalKey("C"), bpm: 86, timeSignature: "6/8")
        song.elements = [.existingChannel("Keys"), .instrument(SoundPatch.samplerID, name: "Pad", patch: .init(voice: .halo))]
        song.sections = [SongSection(name: "A", chords: [try Chord("D"), try Chord("Bm/D")], bars: 2), SongSection(name: "B")]
        var one = StudioEntry(song)
        one.key = try MusicalKey("F")
        one.bpm = 120
        var two = StudioEntry(song)
        two.song.bpm = nil
        two.stageTitle = "Return"
        two.song.setLevel(0.41, for: "Pad", in: 0)
        two.song.sections?[1].elements = []
        var ch = DeviceInventory.Channel(id: UUID(), name: "KEYS", plugins: [], kind: .instrument)
        ch.volume = 0.31
        ch.pan = -0.25
        let inventory = DeviceInventory(id: UUID(), name: "Pad", publishedAt: Date(), plugins: [], channels: [ch])
        let score = try StudioScore(StudioDraft(name: "Test", entries: [one,two]), device: inventory)
        XCTAssertEqual(Set(score.cues.map(\.id)).count, 4)
        let a = score.cues[0]
        XCTAssertEqual(a.duration, 3)
        XCTAssertEqual(a.keyboardOffset, 5)
        XCTAssertEqual(a.layers.map(\.level), [0.31, 1])
        XCTAssertEqual(a.layers.first?.pan, -0.25)
        let pattern = StudioPhrase(cue: a, layer: a.layers[0])
        XCTAssertEqual(pattern.harmony.map(\.root), [5,2])
        XCTAssertEqual(pattern.harmony.map(\.minor), [false,true])
        XCTAssertEqual(pattern.harmony.last?.bass, 5)
        XCTAssertEqual(score.cues[2].title, "Return")
        XCTAssertTrue(score.cues[2].inheritedTempo)
        XCTAssertEqual(score.cues[2].bpm, 120)
        XCTAssertEqual(score.cues[2].layers.map(\.level), [0.7,0.41])
        XCTAssertTrue(score.cues[3].audible.isEmpty)
        XCTAssertEqual(score.cues[3].layers.map(\.level), [0,0])
    }

    func testMissingMetadataMakesNoChangesToTheSong() throws {
        var entry = StudioEntry(title: "Untitled")
        entry.song.elements = [.instrument(SoundPatch.samplerID, name: "Keys", patch: .init(voice: .felt))]
        let draft = StudioDraft(name: "Test", entries: [entry])
        let cue = try XCTUnwrap(StudioScore(draft).cues.first)
        XCTAssertEqual(cue.name, "Full song")
        XCTAssertEqual(cue.chordLabel, "C test chord")
        XCTAssertTrue(cue.inheritedTempo)
        XCTAssertNil(draft.entries[0].tempo)
        XCTAssertNil(draft.entries[0].song.key)
        XCTAssertNil(draft.entries[0].song.sections)
    }
}

extension ScoreTests {
    func testLongChartUsesWholeChordsWithMeterAndTransposition() throws {
        var song = StudioEntry(title: "Chart")
        song.song.key = try MusicalKey("C")
        song.key = try MusicalKey("F")
        song.bpm = 60
        song.song.timeSignature = "6/8"
        song.song.elements = [.instrument(SoundPatch.samplerID, name: "Keys", patch: .init(voice: .felt))]
        song.song.sections = [SongSection(name: "Long", chords: try ["C6/9","Dm7/F","Gsus4","C","D"].map(Chord.init), bars: 5)]
        let cue = try XCTUnwrap(StudioScore(StudioDraft(name: "Chart", entries: [song])).cues.first)
        XCTAssertEqual(cue.soundingChords, ["F6/9","Gm7/Bb","Csus4","F","G"])
        XCTAssertEqual(StudioPhrase.pages(cue), 2)
        let first = StudioPhrase(cue: cue, layer: cue.layers[0])
        XCTAssertEqual(first.seconds, 12)
        XCTAssertEqual(first.numerator, 6)
        XCTAssertEqual(first.denominator, 8)
        XCTAssertEqual(first.harmony.count, 4)
        XCTAssertEqual(first.harmony[1].intervals, [0,3,7,10])
        XCTAssertEqual(first.harmony[2].intervals, [0,5,7])
        let last = StudioPhrase(cue: cue, layer: cue.layers[0], page: 100)
        XCTAssertEqual(last.harmony.count, 1)
        XCTAssertEqual(last.harmony.first?.root, 7)
        XCTAssertEqual(last.seconds, 3)
        XCTAssertEqual(first.seconds + last.seconds, cue.duration)
    }
}
