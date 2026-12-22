import XCTest
@testable import KeyframeKit

final class LibraryTests: XCTestCase {
    private var library: Library!

    override func setUp() {
        setenv("KEYFRAME_ICLOUD", "", 1)  // Never the real one
        library = Library(directory: FileManager.default.temporaryDirectory.appending(path: "KeyframeKit-\(UUID().uuidString)"))
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: library.directory)
    }

    @discardableResult
    private func call(_ tool: String, _ json: String = "{}") throws -> JSONObject {
        let arguments = try JSONSerialization.jsonObject(with: Data(json.utf8)) as! JSONObject
        let text = try XCTUnwrap(Tool.named(tool)).call(arguments, in: library)
        return try JSONSerialization.jsonObject(with: Data(text.utf8)) as! JSONObject
    }

    private func assertFails(_ tool: String, _ json: String, _ message: String, line: UInt = #line) {
        XCTAssertThrowsError(try call(tool, json), line: line) {
            XCTAssertTrue($0.localizedDescription.contains(message), $0.localizedDescription, line: line)
        }
    }

    private func publishIPad(daysAgo: Double = 0) throws {
        try library.save(DeviceInventory(
            id: UUID(), name: "Stage iPad", publishedAt: Date().addingTimeInterval(-daysAgo * 86400),
            plugins: [.init(id: "aumu/pad1/Test", name: "Dreamy Pad", manufacturer: "Test", kind: .instrument)],
            channels: [.init(id: UUID(), name: "Guitar", plugins: [])]
        ))
    }

    private let song = """
    {"title": "Holy Forever", "key": "Bb", "bpm": 72,
     "elements": [{"name": "Pad", "plugin": "aumu/pad1/Test"}, {"name": "Guitar", "channel": "guitar"}],
     "sections": [{"name": "Verse", "chords": ["Bb", "Gm7", "Eb/G"], "bars": 8, "fadeSeconds": 4,
                   "elements": [{"element": "Pad", "level": 0.5}, {"element": "Guitar", "level": 1}]}]}
    """

    func testPluginCodesRoundTrip() {
        typealias Codes = DeviceInventory.Plugin.Codes
        XCTAssertEqual(Codes(type: 0x61756D75, subtype: 0x646C7320, manufacturer: 0x6170706C).id, "aumu/dls /appl")
        // "a/b%", bytes that are not text, and zero
        for code: UInt32 in [0x612F6225, 0xA9E92000, 0xFFFFFFFF, 0, 0x20202020, 0x7F7E1F20] {
            let codes = Codes(type: 0x61756D75, subtype: code, manufacturer: code)
            XCTAssertEqual(Codes(id: codes.id), codes, codes.id)
        }
        for id in ["", "aumu", "aumu/pad1", "aumu/pad/Test", "aumu/pad1/Test/", "aumu/pad%/Test", "aumu/pad%4/Test", "aumu/pad%ZZ/Test"] {
            XCTAssertNil(Codes(id: id), id)
        }
    }

    func testChordsAndKeys() throws {
        for name in ["G", "F#m7", "Bbmaj7", "C/E", "Dsus4", "E7#9", "Am7b5", "G6/9", "A2", "Eb/Bb", "Csus2/G", "C#dim", "Fadd9"] {
            XCTAssertEqual(try Chord(name).name, name)
        }
        XCTAssertEqual(try Chord("C/E").bass, 4)
        XCTAssertEqual(try Chord("G6/9").bass, 7)
        for name in ["", "H", "G - D", "G D", "Gx", "C/", "C/E/G", "verse"] { XCTAssertThrowsError(try Chord(name), name) }
        XCTAssertEqual(try MusicalKey("D minor").isMinor, true)
        XCTAssertEqual(try MusicalKey("Cb").pitchClass, 11)
        for name in ["", "I", "Bb7", "C dorian"] { XCTAssertThrowsError(try MusicalKey(name), name) }
    }

    func testSongIsSavedAndOnlySentFieldsChange() throws {
        let id = try XCTUnwrap(try call("save_song", song)["id"] as? String)
        try call("save_song", #"{"song": "holy forever", "bpm": 74, "key": null}"#)
        let saved = try call("get_song", #"{"song": "\#(id)"}"#)
        XCTAssertEqual(saved["bpm"] as? Double, 74)
        XCTAssertNil(saved["key"])
        XCTAssertEqual((saved["sections"] as? [JSONObject])?.first?["chords"] as? [String], ["Bb", "Gm7", "Eb/G"])
        XCTAssertEqual(try library.songs().items.count, 1)
    }

    func testMistakesAreExplainedAndNothingIsSaved() throws {
        assertFails("save_song", #"{"title": "A", "tempo": 70}"#, "no field tempo")
        assertFails("save_song", #"{"title": "A", "bpm": "70"}"#, "bpm must be a number")
        assertFails("save_song", #"{"title": "A", "bpm": true}"#, "bpm must be a number")
        assertFails("save_song", #"{"title": "A", "bpm": 700}"#, "20 to 300")
        assertFails("save_song", #"{"title": " "}"#, "cannot be empty")
        assertFails("save_song", #"{"bpm": 70}"#, "needs a title")
        assertFails("save_song", #"{"title": "A", "sections": [{"name": "V", "chords": ["G D"]}]}"#, "not a chord")
        assertFails("save_song", #"{"title": "A", "sections": [{"name": "V", "elements": [{"element": "Pad", "level": 1}]}]}"#, "not one of the song's elements")
        assertFails("save_song", #"{"title": "A", "elements": [{"name": "Pad", "bloomPart": "drums"}]}"#, "elements[0].bloomPart must be one of")
        assertFails("save_setlist", #"{"name": "S", "date": "2027-02-30"}"#, "not a date")
        assertFails("save_setlist", #"{"name": "S", "songs": [{"song": "Nope"}]}"#, "no song \"Nope\"")
        XCTAssertEqual(try library.songs().items, [])
        XCTAssertEqual(try library.setlists().items, [])

        try call("save_song", song)
        assertFails("save_song", #"{"title": "Holy forever"}"#, "already exists")
        assertFails("save_song", #"{"song": "Holy Forever", "title": null}"#, "title")
        assertFails("get_song", #"{"song": "Holy"}"#, "Similar: \"Holy Forever\"")
    }

    func testSetlistOverridesAndReadiness() throws {
        try call("save_song", song)
        try call("save_song", #"{"title": "Unfinished", "elements": [{"name": "Lead", "plugin": "aumu/gone/Test"}]}"#)
        let setlist = try call("save_setlist", #"{"name": "Sunday", "date": "2027-01-03", "songs": [{"song": "Holy Forever", "key": "C"}, {"song": "Unfinished"}]}"#)
        XCTAssertEqual((setlist["songs"] as? [JSONObject])?.first?["key"] as? String, "C")
        XCTAssertEqual((setlist["songs"] as? [JSONObject])?.first?["bpm"] as? Double, 72)

        var report = try call("check_setlist", #"{"setlist": "Sunday"}"#)
        XCTAssertEqual(report["isReady"] as? Bool, false)
        XCTAssertTrue("\(report["problems"]!)".contains("No iPad has sent"))

        try publishIPad()
        report = try call("check_setlist", #"{"setlist": "Sunday"}"#)
        XCTAssertEqual(report["summary"] as? String, "1 of 2 songs ready. iPad: not received.")
        let problems = "\((report["songs"] as! [JSONObject])[1]["problems"]!)"
        for text in ["No key", "No BPM", "not on Stage iPad"] { XCTAssertTrue(problems.contains(text), problems) }

        try call("save_setlist", #"{"setlist": "Sunday", "songs": [{"song": "Holy Forever"}]}"#)
        report = try call("check_setlist", #"{"setlist": "Sunday"}"#)
        XCTAssertEqual(report["isReady"] as? Bool, false)
        XCTAssertEqual(report["delivery"] as? String, "not received")

        let saved = try library.setlists().items[0]
        var device = try library.devices().items[0]
        device.receipts = [SetlistReceipt(setlistID: saved.id, revision: try saved.revision(songs: library.songs().items), receivedAt: Date(), sessionName: "Sunday")]
        try library.save(device)
        XCTAssertEqual(try call("check_setlist", #"{"setlist": "Sunday"}"#)["isReady"] as? Bool, true)

        device.receipts?[0].problems = ["Pad is missing."]
        try library.save(device)
        report = try call("check_setlist", #"{"setlist": "Sunday"}"#)
        XCTAssertEqual(report["isReady"] as? Bool, false)
        XCTAssertEqual(report["problems"] as? [String], ["On the iPad: Pad is missing."])
        device.receipts?[0].problems = []
        device.receipts?[0].removedPresets = 2
        try library.save(device)
        report = try call("check_setlist", #"{"setlist": "Sunday"}"#)
        XCTAssertEqual(report["isReady"] as? Bool, true)
        XCTAssertEqual((report["warnings"] as? [String])?.count, 1)

        device.receipts?[0].isDeleted = true
        try library.save(device)
        report = try call("check_setlist", #"{"setlist": "Sunday"}"#)
        XCTAssertEqual(report["isReady"] as? Bool, false)
        XCTAssertEqual(report["delivery"] as? String, "was deleted there")
        device.receipts?[0].isDeleted = nil
        try library.save(device)

        // Saving without a change is not a new version, but a change in a song is
        try call("save_song", #"{"song": "Holy Forever", "bpm": 72}"#)
        XCTAssertEqual(try call("check_setlist", #"{"setlist": "Sunday"}"#)["isReady"] as? Bool, true)
        try call("save_song", #"{"song": "Holy Forever", "bpm": 73}"#)
        XCTAssertEqual(try call("check_setlist", #"{"setlist": "Sunday"}"#)["delivery"] as? String, "has an older version")
        XCTAssertEqual(try call("get_setlist", #"{"setlist": "Sunday"}"#)["date"] as? String, "2027-01-03")
    }

    func testChannelsAreCheckedForTheirSound() throws {
        let pad = DeviceInventory.Plugin(id: "aumu/pad1/Test", name: "Dreamy Pad", manufacturer: "Test", kind: .instrument)
        let hall = DeviceInventory.Plugin(id: "aufx/hall/Test", name: "Hall", manufacturer: "Test", kind: .effect)
        let device = DeviceInventory(id: UUID(), name: "iPad", publishedAt: Date(), plugins: [pad, hall], channels: [
            .init(id: UUID(), name: "Keys", plugins: ["aumu/keys/Test"], kind: .instrument),
            .init(id: UUID(), name: "Pad", plugins: [pad.id, hall.id], kind: .instrument),
            .init(id: UUID(), name: "Empty", plugins: [], kind: .instrument),
            .init(id: UUID(), name: "Only hall", plugins: [hall.id], kind: .instrument),
            .init(id: UUID(), name: "Guitar", plugins: [], kind: .audioInput)
        ])
        func report(_ elements: [Element]?) -> Readiness.SongReport {
            var song = LibrarySong(title: "Song", bpm: 70)
            song.key = try? MusicalKey("G")
            song.elements = elements
            return Readiness(LibrarySetlist(name: "Sunday", items: [SetlistItem(songID: song.id)]), songs: [song], device: device).songs[0]
        }
        XCTAssertEqual(report([Element(name: "A", plugin: pad.id, channel: "pad"), Element(name: "B", channel: "Guitar")]).problems, [])
        XCTAssertTrue(report([Element(name: "A", plugin: pad.id, channel: "Keys")]).problems.first?.contains("not on that channel") == true)
        for name in ["Empty", "Only hall"] {
            XCTAssertTrue(report([Element(name: "A", channel: name)]).problems.first?.contains("no instrument") == true, name)
        }
        XCTAssertTrue(report([Element(name: "A", plugin: pad.id)]).warnings.contains { $0.hasSuffix("uses: Keys, Empty, Only hall.") })
        XCTAssertFalse(report(nil).warnings.contains { $0.contains("Silent") })
        XCTAssertTrue(report([Element(name: "A", plugin: pad.id, bloomPart: .pad)]).problems.first?.contains("Bloom") == true)
    }

    /// The channels in a report are the open ones, which may not be those of the setlist.
    func testTheReceiptCountsOnceASetlistHasArrived() throws {
        try call("save_song", #"{"title": "Song", "key": "G", "bpm": 70, "elements": [{"name": "Piano", "channel": "Keys"}]}"#)
        try call("save_setlist", #"{"name": "Sunday", "songs": [{"song": "Song"}]}"#)
        try publishIPad()
        XCTAssertEqual(try call("check_setlist", #"{"setlist": "Sunday"}"#)["isReady"] as? Bool, false)

        let setlist = try library.setlists().items[0]
        var device = try library.devices().items[0]
        device.receipts = [SetlistReceipt(setlistID: setlist.id, revision: try setlist.revision(songs: library.songs().items), receivedAt: Date(), sessionName: "Sunday")]
        try library.save(device)
        XCTAssertEqual(try call("check_setlist", #"{"setlist": "Sunday"}"#)["isReady"] as? Bool, true)
    }

    func testOldPluginListIsNotTrusted() throws {
        try publishIPad(daysAgo: 8)
        try call("save_song", song)
        try call("save_setlist", #"{"name": "Sunday", "songs": [{"song": "Holy Forever"}]}"#)
        XCTAssertEqual(try call("check_setlist", #"{"setlist": "Sunday"}"#)["isReady"] as? Bool, false)
    }

    func testDeletingKeepsTheFile() throws {
        let id = try XCTUnwrap(try call("save_song", song)["id"] as? String)
        try call("save_setlist", #"{"name": "Sunday", "songs": [{"song": "Holy Forever"}]}"#)
        assertFails("delete_song", #"{"song": "Holy Forever"}"#, "used in: Sunday")
        try call("delete_setlist", #"{"setlist": "Sunday"}"#)
        try call("delete_song", #"{"song": "Holy Forever"}"#)
        XCTAssertEqual(try library.songs().items, [])
        XCTAssertTrue(FileManager.default.fileExists(atPath: library.directory.appending(path: "Deleted/Songs/\(id).json").path))
    }

    func testUnreadableAndNewerFilesAreReportedAndLeftAlone() throws {
        try call("save_song", song)
        let folder = library.directory.appending(path: "Songs")
        let newer = Data(#"{"formatVersion": 99, "shape": "unknown"}"#.utf8)
        try newer.write(to: folder.appending(path: "newer.json"))
        try Data("oops".utf8).write(to: folder.appending(path: "broken.json"))
        let result = try call("list_songs")
        XCTAssertEqual((result["songs"] as? [JSONObject])?.count, 1)
        XCTAssertEqual((result["problems"] as? [String])?.count, 2)
        XCTAssertTrue("\(result["problems"]!)".contains("newer version"))
        XCTAssertEqual(try Data(contentsOf: folder.appending(path: "newer.json")), newer)
    }

    func testPluginSearch() throws {
        assertFails("list_plugins", "{}", "No iPad has sent")
        try publishIPad()
        XCTAssertEqual((try call("list_plugins", #"{"query": "pad", "kind": "instrument"}"#)["plugins"] as? [Any])?.count, 1)
        XCTAssertEqual((try call("list_plugins", #"{"kind": "effect"}"#)["plugins"] as? [Any])?.count, 0)
    }

    func testCommandLine() throws {
        func run(_ arguments: String..., input: String = "") throws -> String {
            try KeyframeCommand.run(arguments, in: library) { Data(input.utf8) }
        }
        _ = try run("save-song", "--title", "Way Maker", "--bpm", "68", "--time-signature", "4/4")
        _ = try run("save-song", "-", input: song)
        XCTAssertTrue(try run("list-songs", "--query", "way").contains("Way Maker"))
        XCTAssertFalse(try run("list-songs", "--query", "way").contains("Holy"))
        XCTAssertTrue(try run("help").contains("check-setlist"))
        XCTAssertThrowsError(try run("save-song", "--title"))
        XCTAssertThrowsError(try run("save-song", "--colour", "red"))
        XCTAssertThrowsError(try run("explode"))
    }

    func testMCPMessages() throws {
        let server = MCPServer(library: library)
        func send(_ text: String) throws -> JSONObject? {
            try server.respond(to: Data(text.utf8)).map {
                XCTAssertFalse($0.contains(UInt8(ascii: "\n")))
                return try JSONSerialization.jsonObject(with: $0) as! JSONObject
            }
        }
        let start = try send(#"{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-06-18"}}"#)
        XCTAssertEqual((start?["result"] as? JSONObject)?["protocolVersion"] as? String, "2025-06-18")
        XCTAssertNil(try send(#"{"jsonrpc":"2.0","method":"notifications/initialized"}"#))
        let tools = (try send(#"{"jsonrpc":"2.0","id":"a","method":"tools/list"}"#)?["result"] as? JSONObject)?["tools"] as? [JSONObject]
        XCTAssertEqual(tools?.count, Tool.all.count)

        let saved = try send(#"{"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"save_song","arguments":{"title":"Way Maker"}}}"#)
        XCTAssertEqual((saved?["result"] as? JSONObject)?["isError"] as? Bool, false)
        let failed = try send(#"{"jsonrpc":"2.0","id":3,"method":"tools/call","params":{"name":"get_song","arguments":{"song":"Nope"}}}"#)
        XCTAssertEqual((failed?["result"] as? JSONObject)?["isError"] as? Bool, true)
        XCTAssertEqual((try send("nonsense")?["error"] as? JSONObject)?["code"] as? Int, -32700)
        XCTAssertEqual((try send(#"{"jsonrpc":"2.0","id":4,"method":"resources/list"}"#)?["error"] as? JSONObject)?["code"] as? Int, -32601)
    }

    func testChangesFromSeveralProcessesAtOnceAreAllKept() throws {
        try call("save_song", #"{"title": "Shared"}"#)
        let fields = [#""artist": "A""#, #""key": "G""#, #""bpm": 70"#, #""timeSignature": "6/8""#, #""notes": "N""#, #""links": ["L"]"#]
        DispatchQueue.concurrentPerform(iterations: fields.count) { index in
            _ = try? call("save_song", #"{"song": "Shared", \#(fields[index])}"#)
        }
        let saved = try call("get_song", #"{"song": "Shared"}"#)
        for name in ["artist", "key", "bpm", "timeSignature", "notes", "links"] { XCTAssertNotNil(saved[name], name) }
    }
}
