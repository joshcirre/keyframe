import XCTest
@testable import KeyframeKit

final class SoundDesignTests: XCTestCase {
    private let root = URL.temporaryDirectory.appending(path: "SoundDesign-\(UUID())")
    private var cloud: CloudFolder { .init(directory: root.appending(path: "Cloud")) }
    private var library: Library { .init(directory: root.appending(path: "Library")) }
    private var oldCloud: String?

    override func setUpWithError() throws {
        oldCloud = ProcessInfo.processInfo.environment["KEYFRAME_ICLOUD"]
        try FileManager.default.createDirectory(at: cloud.directory, withIntermediateDirectories: true)
        setenv("KEYFRAME_ICLOUD", cloud.directory.path, 1)
    }

    override func tearDownWithError() throws {
        if let oldCloud { setenv("KEYFRAME_ICLOUD", oldCloud, 1) } else { unsetenv("KEYFRAME_ICLOUD") }
        try FileManager.default.removeItem(at: root)
    }

    private func call(_ name: String, _ arguments: JSONObject) throws -> JSONObject {
        let tool = try XCTUnwrap(Tool.named(name))
        let output = try tool.call(arguments, in: library)
        return try XCTUnwrap(try JSONSerialization.jsonObject(with: Data(output.utf8)) as? JSONObject)
    }

    private let synth = "aumu/test/Test"
    private var scan: PluginSounds {
        PluginSounds(plugin: synth, version: "1.0.0",
                     presets: [.init(name: "Dusk", number: 42), .init(name: "Dusk", number: -3), .init(name: "Brass", number: 4)],
                     parameters: [
                        .init(path: "osc.tint", name: "Tint", address: "12", min: -1, max: 1, value: 0, unit: "value", choices: nil, writable: true),
                        .init(path: "vu", name: "Meter", address: "234", min: -120, max: 12, value: -20, unit: "dB", choices: nil, writable: false)
                     ])
    }
    private var device: DeviceInventory {
        var result = DeviceInventory(id: UUID(), name: "Stage", publishedAt: .now,
                                     plugins: [.init(id: synth, name: "Test Unit", manufacturer: "Test", kind: .instrument),
                                               .init(id: SoundPatch.samplerID, name: "Sampler", manufacturer: "Apple", kind: .instrument),
                                               .init(id: GuitarSetup.bloomID, name: "Bloom", manufacturer: "Bloom", kind: .effect)],
                                     channels: [.init(id: UUID(), name: "Pickup", plugins: [], kind: .audioInput)])
        result.soundDesignVersion = 1
        return result
    }

    func testPresetIdentityAndWritableControls() throws {
        let catalog = scan
        try catalog.validate(.init(preset: "Dusk", number: -3, parameters: [.init(path: "osc.tint", value: 0.6)]))
        try catalog.validate(.init(parameters: [.init(path: "osc.tint", value: -1)]))
        for invalid: SoundPatch in [
            .init(), .init(number: 42), .init(preset: "Dusk"), .init(preset: "Dusk", number: 4), .init(preset: "brass"),
            .init(voice: .felt), .init(release: 0.2, preset: "Brass"),
            .init(parameters: [.init(path: "osc.tint", value: 1.1)]),
            .init(parameters: [.init(path: "osc.tint", value: .infinity)]),
            .init(parameters: [.init(path: "vu", value: -9)]),
            .init(parameters: [.init(path: "osc.tint", value: 0), .init(path: "osc.tint", value: 0.1)])
        ] { XCTAssertThrowsError(try catalog.validate(invalid), "\(invalid)") }
        var ambiguous = catalog
        ambiguous.parameters.append(catalog.parameters[0])
        XCTAssertThrowsError(try ambiguous.validate(.init(parameters: [.init(path: "osc.tint", value: 1)])))
    }

    func testSlotsAndPortableVoiceValidation() throws {
        var song = LibrarySong(title: "Form", elements: [
            .init(name: "Bed", plugin: SoundPatch.samplerID, bloomPart: .pad, patch: .init(voice: .halo)),
            .init(name: "Keys", plugin: SoundPatch.samplerID, bloomPart: .pad, bloomSlot: 1, patch: .init(voice: .felt)),
            .init(name: "Low", plugin: synth, bloomPart: .bass)
        ])
        try song.validate()
        XCTAssertEqual(try song.bloomSlots(), ["Bed": 6, "Keys": 1, "Low": 5])
        for extra: Element in [
            .init(name: "Bad", plugin: synth, bloomSlot: 2),
            .init(name: "Bad", plugin: synth, bloomPart: .steel, bloomSlot: 1),
            .init(name: "Bad", plugin: synth, bloomPart: .bass, bloomVelocity: 128),
            .init(name: "Bad", plugin: synth, bloomPart: .steel, bloomStyle: .eighths),
            .init(name: "Bad", plugin: synth, bloomPart: .bass, bloomStyle: .movingLine),
            .init(name: "Bad", plugin: synth, channel: "Keys", patch: .init(preset: "Brass"))
        ] {
            var invalid = song
            invalid.elements?.append(extra)
            XCTAssertThrowsError(try invalid.validate())
        }
        for i in 0..<4 { song.elements?.append(.init(name: "Extra \(i)", plugin: synth, bloomPart: .strings)) }
        XCTAssertThrowsError(try song.validate())
        for invalid: SoundPatch in [
            .init(voice: .bass, attack: 0), .init(voice: .steel, release: 8), .init(voice: .strings, tone: -0.1),
            .init(voice: .organ, preset: "Dusk"), .init(voice: .felt, parameters: [.init(path: "mix", value: 1)])
        ] { XCTAssertThrowsError(try VoiceBank.make(invalid)) }
        for invalid: GuitarSetup in [.init(channel: "  "), .init(level: 2), .init(gate: -18), .init(capo: 12), .init(dynamics: 110), .init(fade: 0)] {
            XCTAssertThrowsError(try invalid.validate())
        }
    }

    func testBothGenerationsReadTheRightSetlistsAndRevisionIncludesThePatch() throws {
        let original = LibrarySong(title: "Keys")
        var guitar = LibrarySong(title: "Guitar", key: try MusicalKey("D"), bpm: 88, elements: [
            .init(name: "Pad", plugin: SoundPatch.samplerID, bloomPart: .pad, patch: .init(voice: .halo))
        ])
        let old = LibrarySetlist(name: "Old", items: [.init(songID: original.id)])
        var new = LibrarySetlist(name: "New", guitar: .init(channel: "Pickup", level: 0.74), items: [.init(songID: guitar.id)])
        let package = SetlistPackage(macID: UUID(), macName: "Studio", songs: [original, guitar], setlists: [old, new])
        let data = try Library.encode(package)
        let decoded: SetlistPackage = try Library.decode(data)
        XCTAssertEqual(decoded.setlists.map(\.id), [old.id, new.id])
        struct Legacy: Decodable { var setlists: [LibrarySetlist] }
        let previous: Legacy = try Library.decode(data)
        XCTAssertEqual(previous.setlists.map(\.id), [old.id])
        let revision = try new.revision(songs: [guitar])
        var tablet = device
        tablet.soundDesignVersion = nil
        XCTAssertFalse(Readiness(new, songs: [guitar], device: tablet).songs[0].problems.isEmpty)
        tablet.soundDesignVersion = 1
        XCTAssertFalse(Readiness(new, songs: [guitar], device: tablet).isReady)
        tablet.receipts = [.init(setlistID: new.id, revision: revision, receivedAt: .now, sessionName: new.name)]
        XCTAssertTrue(Readiness(new, songs: [guitar], device: tablet).isReady)
        new.guitar?.capo = 1
        XCTAssertNotEqual(revision, try new.revision(songs: [guitar]))
        new.guitar?.capo = nil
        guitar.elements?[0].patch?.tone = 0.2
        XCTAssertEqual(Readiness(new, songs: [guitar], device: tablet).delivery, .outdated)
    }

    func testLargeCatalogPagingPreviewsAndSetlistChecks() throws {
        var unit = scan
        var tablet = device
        let clip = PluginSounds.Preview(id: UUID(), peakDB: -10, sustainDB: -16, tailDB: -43)
        unit.presets[0].preview = clip
        tablet.sounds = [unit.summary]
        try library.save(tablet)
        XCTAssertThrowsError(try call("list_patches", ["plugin": synth]))
        try cloud.saveSounds(unit, device: tablet.id)
        let pending = try call("list_patches", ["plugin": synth, "limit": 1])
        let pendingSample = try XCTUnwrap((pending["presets"] as? [JSONObject])?.first?["preview"] as? JSONObject)
        XCTAssertNil(pendingSample["path"])
        XCTAssertNotNil(pendingSample["status"])
        try cloud.savePreview(Data([0, 1, 2]), device: tablet.id, id: clip.id)
        let first = try call("list_patches", ["plugin": synth, "query": "du", "offset": 0, "limit": 1])
        XCTAssertEqual(first["matchingPresets"] as? Int, 2)
        XCTAssertEqual(first["nextOffset"] as? Int, 1)
        let preview = try XCTUnwrap((first["presets"] as? [JSONObject])?.first?["preview"] as? JSONObject)
        XCTAssertEqual(preview["path"] as? String, cloud.previewURL(device: tablet.id, id: clip.id).path)
        let next = try call("list_patches", ["plugin": synth, "query": "dusk", "offset": 1, "limit": 1])
        XCTAssertNil(next["nextOffset"])
        XCTAssertEqual((next["presets"] as? [JSONObject])?.first?["number"] as? Int, -3)
        XCTAssertThrowsError(try call("list_patches", ["plugin": synth, "offset": -1]))
        XCTAssertThrowsError(try call("list_patches", ["plugin": synth, "limit": 1000]))
        let song = LibrarySong(title: "Color", key: try MusicalKey("G"), bpm: 80, elements: [
            .init(name: "Glow", plugin: synth, patch: .init(preset: "Missing"))])
        try library.save(song)
        try library.save(LibrarySetlist(name: "Show", items: [.init(songID: song.id)]))
        let checked = try call("check_setlist", ["setlist": "Show"])
        let problems = try XCTUnwrap((checked["songs"] as? [JSONObject])?.first?["problems"] as? [String])
        XCTAssertTrue(problems.contains { $0.contains("Missing") })
        unit.version = "2.0"
        try cloud.saveSounds(unit, device: tablet.id)
        XCTAssertThrowsError(try call("list_patches", ["plugin": synth]))
    }
}

extension SoundDesignTests {
    func testMCPOnlyAttachesAnExplicitlyRequestedCatalogClip() throws {
        var tablet = device
        var report = scan
        let clip = PluginSounds.Preview(id: UUID(), peakDB: -12, sustainDB: -16, tailDB: -42)
        report.presets[0].preview = clip
        tablet.sounds = [report]
        try library.save(tablet)
        let args = ["plugin": synth, "preview": clip.id.uuidString]
        XCTAssertThrowsError(try call("get_preview", args))
        try cloud.savePreview(Data("other data".utf8), device: tablet.id, id: clip.id)
        XCTAssertThrowsError(try call("get_preview", args))
        // Simulate only the small audio container header for the transport test.
        // iOS tests verify decoding of the real generated AAC files.
        let bytes = Data([0, 0, 0, 28]) + Data("ftypM4A ".utf8) + Data(count: 16)
        try cloud.savePreview(bytes, device: tablet.id, id: clip.id)
        XCTAssertThrowsError(try call("get_preview", ["plugin": SoundPatch.samplerID, "preview": clip.id.uuidString]))
        XCTAssertThrowsError(try call("get_preview", ["plugin": synth, "preview": "../Library"]))
        let server = MCPServer(library: library)
        func content(_ name: String, _ arguments: JSONObject) throws -> [JSONObject] {
            let request: JSONObject = ["jsonrpc": "2.0", "id": 1, "method": "tools/call",
                                       "params": ["name": name, "arguments": arguments] as JSONObject]
            let reply = try XCTUnwrap(server.respond(to: JSONSerialization.data(withJSONObject: request)))
            let object = try XCTUnwrap(try JSONSerialization.jsonObject(with: reply) as? JSONObject)
            let result = try XCTUnwrap(object["result"] as? JSONObject)
            return try XCTUnwrap(result["content"] as? [JSONObject])
        }
        XCTAssertEqual(try content("list_patches", ["plugin": synth]).count, 1)
        let blocks = try content("get_preview", args)
        XCTAssertEqual(blocks.count, 2)
        let audio = try XCTUnwrap(blocks.last)
        XCTAssertEqual(audio["type"] as? String, "audio")
        XCTAssertEqual(audio["mimeType"] as? String, "audio/mp4")
        XCTAssertEqual(audio["data"] as? String, bytes.base64EncodedString())
    }
}
