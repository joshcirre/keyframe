import XCTest
@testable import KeyframeKit

final class StudioTests: XCTestCase {
    let directory = FileManager.default.temporaryDirectory.appending(path: "Studio-\(UUID())")
    var library: Library { Library(directory: directory.appending(path: "Library")) }
    var cloud: CloudFolder { CloudFolder(directory: directory.appending(path: "Cloud")) }

    override func tearDown() { try? FileManager.default.removeItem(at: directory) }

    func song() throws -> LibrarySong {
        LibrarySong(title: "Dusk", key: try MusicalKey("D"), bpm: 83,
                    elements: [.existingChannel("Keys")], sections: [.cue("Opening"), .cue("Close")])
    }

    func testDraftSaveDoesNotPublishAndNewerChangesAreProtected() throws {
        let draft = StudioDraft(name: "Friday", entries: [StudioEntry(try song())])
        let baseline = try library.saveStudio(draft, comparedTo: .init())
        var next = try baseline.open(draft.id)
        XCTAssertEqual(next.entries.map(\.title), ["Dusk"])
        XCTAssertTrue(try cloud.packages().items.isEmpty)
        var changed = baseline.songs[0]
        changed.bpm = 94
        try library.save(changed)
        let externalEdit = try library.studioLibrary()
        XCTAssertEqual(externalEdit.songs.first?.bpm, 94)
        next.entries[0].song.artist = "B"
        XCTAssertThrowsError(try library.saveStudio(next, comparedTo: baseline))
        XCTAssertThrowsError(try library.publishStudio(baseline, to: cloud, macName: "Mac"))
        XCTAssertTrue(try cloud.packages().items.isEmpty)
        XCTAssertEqual(try library.studioLibrary(), externalEdit)
    }

    func testSetConflictAndUnrelatedChanges() throws {
        let initial = StudioDraft(name: "Sunday", entries: [StudioEntry(try song())])
        let baseline = try library.saveStudio(initial, comparedTo: .init())
        try library.save(LibrarySong(title: "Extra"))
        var edit = try baseline.open(initial.id)
        edit.entries[0].stageTitle = "First"
        let saved = try library.saveStudio(edit, comparedTo: baseline)
        XCTAssertEqual(saved.songs.count, 2)
        XCTAssertEqual(saved.setlists.first?.items.first?.stageTitle, "First")
        XCTAssertThrowsError(try library.saveStudio(initial, comparedTo: baseline))
        XCTAssertThrowsError(try library.saveStudio(StudioDraft(name: "SUNDAY"), comparedTo: saved))
    }

    func testInvalidSongStopsAllWrites() throws {
        var bad = StudioDraft(name: "Show", entries: [StudioEntry(try song()), StudioEntry(title: "Day")])
        bad.entries[1].song.bpm = 0
        XCTAssertThrowsError(try library.saveStudio(bad, comparedTo: .init()))
        XCTAssertEqual(try library.studioLibrary(), .init())
    }

    func testLaterFailureRestoresOriginalSongs() throws {
        let initial = StudioDraft(name: "Morning", entries: [StudioEntry(try song())])
        let baseline = try library.saveStudio(initial, comparedTo: .init())
        var edit = try baseline.open(initial.id)
        edit.entries[0].song.title = "Evening"
        edit.entries.append(StudioEntry(title: "Late"))
        edit.entries.append(StudioEntry(title: "Last"))
        var count = 0
        XCTAssertThrowsError(try library.saveStudio(edit, comparedTo: baseline) { data, file in
            if count == 2 { throw CocoaError(.fileWriteOutOfSpace) }
            try data.write(to: file, options: .atomic)
            count += 1
        })
        XCTAssertEqual(count, 2)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: library.directory.appending(path: "Songs").path).count, 1)
        XCTAssertEqual(try library.studioLibrary(), baseline)
    }

    func testEditingSharedSongForksOnlyTheEditedOccurrence() throws {
        let s = try song()
        try library.save(s)
        let original = LibrarySetlist(name: "Keys", items: [.init(songID: s.id)])
        try library.save(original)
        let show = LibrarySetlist(name: "Guitar", items: [.init(songID: s.id), .init(songID: s.id)])
        try library.save(show)
        let before = try library.studioLibrary()
        var draft = try before.open(show.id)
        XCTAssertNotEqual(draft.entries[0].id, draft.entries[1].id)
        draft.entries[1].song.sections?[0].notes = "Build"
        draft.entries[0].key = try MusicalKey("F")
        let after = try library.saveStudio(draft, comparedTo: before)
        XCTAssertEqual(after.songs.count, 2)
        XCTAssertEqual(try after.open(original.id).entries.first?.song, before.songs.first)
        let edited = try after.open(show.id)
        XCTAssertEqual(edited.entries[0].song.id, s.id)
        XCTAssertEqual(edited.entries[0].soundingKey?.name, "F")
        XCTAssertNotEqual(edited.entries[1].song.id, s.id)
        XCTAssertEqual(edited.entries[1].title, s.title)
        XCTAssertEqual(edited.entries[1].song.sections?[0].notes, "Build")
    }

    func testAlternativeArrangementAndReceipt() throws {
        let base = StudioDraft(name: "Friday", entries: [StudioEntry(try song())])
        let saved = try library.saveStudio(base, comparedTo: .init())
        let original = try saved.open(base.id)
        var alt = original.arrangement(named: "Late")
        alt.entries[0].bpm = 81
        let both = try library.saveStudio(alt, comparedTo: saved)
        XCTAssertEqual(both.songs.count, 2)
        let reopened = try both.open(alt.id)
        XCTAssertNotEqual(reopened.entries[0].song.id, base.entries[0].song.id)
        try library.publishStudio(both, to: cloud, macName: "Studio")
        let package = try XCTUnwrap(try cloud.packages().items.first)
        XCTAssertEqual(package.setlists.count, 2)
        let set = try XCTUnwrap(package.setlists.first { $0.id == alt.id })
        let revision = try set.revision(songs: package.songs)
        let receipt = SetlistReceipt(setlistID: alt.id, revision: revision, receivedAt: .now, sessionName: "Late")
        let device = DeviceInventory(id: UUID(), name: "Stage", publishedAt: .now, plugins: [], channels: [], receipts: [receipt])
        XCTAssertEqual(reopened.check(on: nil).delivery, .notReceived)
        try cloud.publish(device)
        let reply = try XCTUnwrap(try library.updateStudioDevices(from: cloud).items.first)
        XCTAssertTrue(reopened.check(on: reply).isReady)
        XCTAssertFalse(original.check(on: reply).isReady)
        XCTAssertFalse(reopened.check(on: reply, unsaved: true).isReady)
        var later = reopened
        later.entries[0].bpm = 82
        XCTAssertEqual(later.check(on: reply).delivery, .outdated)
    }

    func testLayerReferencesAndSilentCues() throws {
        var music = try song()
        let name = try music.addLayer(.instrument(SoundPatch.samplerID, name: "Keys", patch: .init(voice: .felt)), in: 1)
        XCTAssertEqual(name, "Keys 2")
        XCTAssertNil(music.level(name, in: 0))
        XCTAssertEqual(music.level("Keys", in: 0), 0.7)
        music.setLevel(0.44, for: name, in: 0)
        try music.renameLayer(name, to: "Piano")
        XCTAssertThrowsError(try music.renameLayer("Piano", to: "Keys"))
        XCTAssertEqual(music.level("Piano", in: 0), 0.44)
        XCTAssertEqual(music.level("Piano", in: 1), 0.7)
        music.setLevel(nil, for: "Keys", in: 0)
        music.removeLayer("Piano")
        XCTAssertEqual(music.sections?[0].elements, [])
        XCTAssertNil(music.level("Piano", in: 1))
        music.addSection("Out", copying: 1)
        XCTAssertEqual(music.sections?.last?.name, "Out")
        XCTAssertEqual(music.level("Keys", in: 2), 0.7)
        try music.validate()
    }

    func testSixPartsAndPlayByHand() throws {
        var song = LibrarySong(title: "Layer")
        var layer = Element.instrument(SoundPatch.samplerID, name: "Layer", patch: .init(voice: .halo))
        layer.setPart(.pad)
        layer.bloomStyle = .movingLine
        layer.setPart(.steel)
        XCTAssertNil(layer.bloomStyle)
        for _ in 1...6 { try song.addLayer(layer, in: 0) }
        let before = song
        XCTAssertThrowsError(try song.addLayer(layer, in: 0))
        XCTAssertEqual(song, before)
        layer.setPart(nil)
        try song.addLayer(layer, in: 0)
        XCTAssertEqual(try song.bloomSlots().count, 6)
    }

    func testDateCutoffAndMissingSong() throws {
        let now = try Date("2027-01-01T10:05:00Z", strategy: .iso8601)
        var list = LibrarySetlist(name: "Set", date: "2026-12-31", items: [.init(songID: UUID())])
        XCTAssertFalse(list.isPastForImport(now: now, timeZone: .gmt))
        list.date = "2026-12-30"
        XCTAssertTrue(list.isPastForImport(now: now, timeZone: .gmt))
        list.date = nil
        XCTAssertFalse(list.isPastForImport(now: now, timeZone: .gmt))
        XCTAssertThrowsError(try StudioDraft(setlist: list, songs: []))
    }
}
