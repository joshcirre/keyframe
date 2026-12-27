import CryptoKit
import Network
import os
import XCTest
@testable import KeyframeKit

/// Real encrypted connections, over loopback.
@MainActor
final class SyncTests: XCTestCase {
    private var folder: URL!
    private var library: Library!
    private let ipadID = UUID()

    override func setUp() async throws {
        folder = FileManager.default.temporaryDirectory.appending(path: "KeyframeSync-\(UUID().uuidString)")
        library = Library(directory: folder.appending(path: "Library"))
        let song = LibrarySong(title: "Way Maker", bpm: 68)
        try library.save(song)
        try library.save(LibrarySetlist(name: "Sunday", items: [SetlistItem(songID: song.id)]))
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: folder)
    }

    private var macPairings: PairingStore { .standard(for: library) }
    private var ipadPairings: PairingStore { PairingStore(file: folder.appending(path: "iPad.json")) }
    private var client: NearbyClient { NearbyClient(library: library, pairings: macPairings, macName: "Studio") }

    private func inventory(at date: Date = Date()) -> DeviceInventory {
        DeviceInventory(id: ipadID, name: "Stage iPad", publishedAt: date, plugins: [], channels: [])
    }

    private func makeHost(_ received: @escaping (SetlistPackage) -> Void = { _ in }) -> NearbyHost {
        let answer = inventory()
        return NearbyHost(deviceID: ipadID, deviceName: "Stage iPad", pairings: ipadPairings) { package in
            received(package)
            return answer
        }
    }

    private func endpoint(of host: NearbyHost) async throws -> NWEndpoint {
        for _ in 0..<200 where (host.port?.rawValue ?? 0) == 0 { try await Task.sleep(for: .milliseconds(10)) }
        return .hostPort(host: "127.0.0.1", port: try XCTUnwrap(host.port))
    }

    private func assertThrows(_ text: String, line: UInt = #line, _ body: () async throws -> Void) async {
        do {
            try await body()
            XCTFail("Did not throw", line: line)
        } catch {
            XCTAssertTrue(error.localizedDescription.contains(text), error.localizedDescription, line: line)
        }
    }

    func testPairThenSync() async throws {
        var packages: [SetlistPackage] = []
        let host = makeHost { packages.append($0) }
        var paired: [String?] = []
        host.onPairingEnded = { paired.append($0) }
        host.start()
        defer { host.stop() }
        XCTAssertNil(host.port, "Nothing can connect before pairing")

        let code = host.beginPairing()
        let name = try await client.pair(code: PairingCode(code.text.lowercased()), with: endpoint(of: host))
        XCTAssertEqual(name, "Stage iPad")
        XCTAssertEqual(paired, ["Studio"])
        XCTAssertEqual(try macPairings.all().first?.secret, try ipadPairings.all().first?.secret)

        try await client.sync(with: endpoint(of: host), pairing: macPairings.all()[0])
        XCTAssertEqual(packages.map { $0.setlists.map(\.name) }, [["Sunday"]])
        XCTAssertEqual(packages.first?.macID, try library.macID())
        XCTAssertEqual(try library.devices().items.map(\.name), ["Stage iPad"])

        // The code works once
        await assertThrows("already tried") { _ = try await client.pair(code: code, with: endpoint(of: host)) }
        await assertThrows("no longer waiting") { _ = try await client.pair(code: wrong(code), with: endpoint(of: host)) }

        try host.forget(library.macID())
        XCTAssertNil(host.port)
    }

    func testStudioChecksTheReviewedVersionBeforeSending() async throws {
        var packages: [SetlistPackage] = []
        let host = makeHost { packages.append($0) }
        host.start()
        defer { host.stop() }
        let code = host.beginPairing()
        _ = try await client.pair(code: code, with: endpoint(of: host))
        let target = try await endpoint(of: host)
        let paired = try XCTUnwrap(macPairings.all().first)
        let snapshot = try library.studioLibrary()
        try await client.sync(with: target, pairing: paired, baseline: snapshot)
        XCTAssertEqual(packages.count, 1)
        XCTAssertEqual(try library.devices().items.first?.id, ipadID)
        try library.save(LibrarySong(title: "Another"))
        await assertThrows("changed") {
            try await client.sync(with: target, pairing: paired, baseline: snapshot)
        }
        XCTAssertEqual(packages.count, 1)
    }

    func testStudioCanReadSetupWithoutTransmittingAnySetlists() async throws {
        var packages: [SetlistPackage] = []
        let host = makeHost { packages.append($0) }
        host.start()
        defer { host.stop() }
        _ = try await client.pair(code: host.beginPairing(), with: endpoint(of: host))
        let target = try await endpoint(of: host)
        let paired = try XCTUnwrap(macPairings.all().first)

        // Receivers without the report callback still acknowledge the request.
        // In particular, never fall back to sending the library.
        await assertThrows("Keyframe 1.2") {
            try await client.requestReport(from: target, pairing: paired)
        }
        XCTAssertTrue(packages.isEmpty)
        XCTAssertTrue(try library.devices().items.isEmpty)
        var report = inventory()
        report.plugins = [.init(id: SoundPatch.samplerID, name: "Sampler", manufacturer: "Apple", kind: .instrument)]
        host.onReportRequested = { report }
        try await client.requestReport(from: target, pairing: paired)
        XCTAssertTrue(packages.isEmpty)
        XCTAssertEqual(try library.devices().items.first?.plugins, report.plugins)
        host.onReportRequested = {
            DeviceInventory(id: UUID(), name: "Someone else", publishedAt: Date(), plugins: [], channels: [])
        }
        await assertThrows("different iPad") {
            try await client.requestReport(from: target, pairing: paired)
        }
        XCTAssertEqual(try library.devices().items.map(\.id), [ipadID])
    }

    func testPairedSoundCheckReturnsOnlyTheRequestedStereoPart() async throws {
        let host = makeHost { _ in XCTFail("An audition cannot transfer the setlist") }
        host.start()
        defer { host.stop() }
        _ = try await client.pair(code: host.beginPairing(), with: endpoint(of: host))
        let target = try await endpoint(of: host)
        let paired = try XCTUnwrap(macPairings.all().first)
        var entry = StudioEntry(title: "Live")
        entry.song.elements = [.instrument(SoundPatch.samplerID, name: "One", patch: .init(voice: .pulse))]
        let cue = try XCTUnwrap(StudioScore(.init(name: "Live", entries: [entry])).cues.first)
        let phrase = StudioPhrase(cue: cue, layer: cue.layers[0])
        let request = StudioProbe(device: ipadID, source: .instrument(plugin: SoundPatch.samplerID,
            version: nil, patch: .init(voice: .pulse)), phrase: phrase)
        await assertThrows("allow a sound check") {
            _ = try await client.requestProbe(request, from: target, pairing: paired)
        }
        host.onProbeRequested = { _ in throw StudioProbe.Unavailable("Permission ended") }
        do {
            _ = try await client.requestProbe(request, from: target, pairing: paired)
            XCTFail("A disabled device should end the batch")
        } catch let issue as StudioProbe.Unavailable {
            XCTAssertTrue(issue.message.contains("Permission ended"))
        }
        host.onProbeRequested = { _ in throw LibraryError("Unknown preset") }
        do {
            _ = try await client.requestProbe(request, from: target, pairing: paired)
            XCTFail("The requested sound must fail")
        } catch let issue as LibraryError {
            XCTAssertTrue(issue.message.contains("Unknown preset"))
        }
        let frames = Data(repeating: 32, count: 4 * phrase.frames)
        host.onProbeRequested = { .init(id: $0.id, audio: frames) }
        let reply = try await client.requestProbe(request, from: target, pairing: paired)
        XCTAssertEqual(reply, frames)
        XCTAssertThrowsError(try request.checked(.init(id: UUID(), audio: frames)))
        XCTAssertThrowsError(try request.checked(.init(id: request.id, audio: Data())))
        XCTAssertTrue(try library.devices().items.isEmpty)
    }

    func testNearbyCatalogAndSingleOptInClipStayBoundToTheScan() async throws {
        let host = makeHost { _ in XCTFail("A sound request must never sync a setlist") }
        host.start()
        defer { host.stop() }
        _ = try await client.pair(code: host.beginPairing(), with: endpoint(of: host))
        let target = try await endpoint(of: host)
        let paired = try XCTUnwrap(macPairings.all().first)
        var scan = PluginSounds(plugin: "aumu/Test/Keys", version: "3", presets: [.init(name: "Mist", number: 5)])
        let clipID = UUID()
        scan.presets[0].preview = .init(id: clipID, peakDB: -6, sustainDB: -9, tailDB: -21)
        let summary = scan.summary
        let bytes = Data([0, 0, 0, 20]) + Data("ftypM4A ".utf8) + Data(repeating: 0, count: 8)
        let cache = CloudFolder(directory: folder.appending(path: "Offline"))
        try cache.savePreview(bytes, device: ipadID, id: clipID)
        let catalog = NearbySoundRequest(summary, device: ipadID)
        let audio = NearbySoundRequest(summary, device: ipadID, clip: clipID)
        await assertThrows("Keyframe 1.2") { _ = try await client.requestSound(catalog, from: target, pairing: paired) }
        host.onSoundRequested = { try $0.read(scan, in: cache) }
        guard case .catalog(let report) = try await client.requestSound(catalog, from: target, pairing: paired),
              case .audio(let received) = try await client.requestSound(audio, from: target, pairing: paired) else {
            return XCTFail("Missing catalog or preview")
        }
        XCTAssertEqual(report.presets, scan.presets)
        XCTAssertEqual(received, bytes)
        let unrelated = UUID()
        try cache.savePreview(bytes, device: ipadID, id: unrelated)
        let unknown = NearbySoundRequest(summary, device: ipadID, clip: unrelated)
        await assertThrows("Make a preview") { _ = try await client.requestSound(unknown, from: target, pairing: paired) }
        let other = NearbySoundRequest(summary, device: UUID())
        await assertThrows("Choose this iPad") { _ = try await client.requestSound(other, from: target, pairing: paired) }
        scan.scannedAt.addTimeInterval(15)
        await assertThrows("catalog changed") { _ = try await client.requestSound(catalog, from: target, pairing: paired) }
        XCTAssertThrowsError(try audio.checked(.audio(Data())))
        XCTAssertThrowsError(try audio.checked(.catalog(scan)))
        XCTAssertThrowsError(try catalog.checked(.audio(bytes)))
    }

    /// Needs local network access, so it only runs when asked. It does not connect: the Mac
    /// firewall ignores connections to unsigned programs, such as this test, except on loopback.
    func testDiscovery() async throws {
        try XCTSkipIf(ProcessInfo.processInfo.environment["KEYFRAME_TEST_DISCOVERY"] == nil)
        let host = makeHost()
        host.start()
        defer { host.stop() }
        _ = host.beginPairing()
        let id = ipadID
        let found = try await NearbyClient.browse(for: 8) { $0.deviceID == id && $0.isPairing }
        XCTAssertTrue(found.contains { $0.deviceID == id && $0.isPairing })
    }

    func testSilentHostTimesOut() async throws {
        let listener = try NWListener(using: .tcp)
        listener.newConnectionHandler = { $0.start(queue: .global()) }  // Never speaks TLS
        listener.start(queue: .global())
        defer { listener.cancel() }
        for _ in 0..<200 where (listener.port?.rawValue ?? 0) == 0 { try await Task.sleep(for: .milliseconds(10)) }
        // Many times, because states that arrive together once finished a connection twice
        for _ in 0..<40 {
            let connection = NWConnection(to: .hostPort(host: "127.0.0.1", port: try XCTUnwrap(listener.port)), using: .nearby(keys: [("test", NWParameters.pairingKey)]))
            await assertThrows("did not answer in time") {
                try await connection.limited(to: 0.03) { try await connection.open(on: .global()) }
            }
        }
    }

    func testWrongCodeAndUnknownMacAreRefused() async throws {
        var count = 0
        let host = makeHost { _ in count += 1 }
        host.start()
        defer { host.stop() }
        var codes = [host.beginPairing()]
        host.onNewCode = { codes.append($0) }
        await assertThrows("did not accept") { _ = try await client.pair(code: wrong(codes[0]), with: endpoint(of: host)) }
        for _ in 0..<100 where codes.count < 2 { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertEqual(codes.count, 2)
        // The code that was on screen is gone, and the new one works
        await assertThrows("did not accept") { _ = try await client.pair(code: codes[0], with: endpoint(of: host)) }
        for _ in 0..<100 where codes.count < 3 { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertEqual(try ipadPairings.all(), [])
        XCTAssertEqual(try macPairings.all(), [])

        let stranger = Pairing(deviceID: ipadID, name: "Stage iPad", secret: Data(repeating: 7, count: 32))
        await assertThrows("Pair them again") { try await client.sync(with: endpoint(of: host), pairing: stranger) }
        XCTAssertEqual(count, 0)
        XCTAssertEqual(try ipadPairings.all(), [])
    }

    /// Sends a request that is signed with another key than the connection uses, or late.
    private func send(_ request: NearbyRequest, signedWith key: SymmetricKey, over connection: NWConnection) async throws -> NearbyResponse {
        try await connection.limited(to: 5) {
            try await connection.sendRequest(request, key: key)
            return try await connection.receiveMessage()
        }
    }

    func testAPairedMacCanOnlySpeakForItself() async throws {
        var count = 0
        let host = makeHost { _ in count += 1 }
        host.start()
        defer { host.stop() }
        _ = try await client.pair(code: host.beginPairing(), with: endpoint(of: host))
        let macID = try library.macID(), key = try macPairings.all()[0].key
        let other = Pairing(deviceID: UUID(), name: "Other", secret: Data(repeating: 3, count: 32))
        try ipadPairings.add(other)
        _ = host.beginPairing()

        func connect() async throws -> NWConnection {
            let connection = NWConnection(to: try await endpoint(of: host), using: .nearby(keys: [(macID.uuidString, key)]))
            try await connection.open(on: .global())
            return connection
        }
        let package = try library.package(macName: "Studio")
        var stolen = package
        stolen.macID = other.deviceID

        // Speaking for another Mac, and sending its setlists
        let requests = [
            NearbyRequest(macID: other.deviceID, macName: "Rogue", package: stolen),
            NearbyRequest(macID: macID, macName: "Rogue", package: stolen)
        ]
        for request in requests {
            let response = try await send(request, signedWith: key, over: connect())
            XCTAssertNotNil(response.problem)
        }
        XCTAssertEqual(try ipadPairings.all().count, 2)

        // Forgotten while it was connected
        let connection = try await connect()
        try host.forget(macID)
        let response = try await send(NearbyRequest(macID: macID, macName: "Studio", package: package), signedWith: key, over: connection)
        XCTAssertNotNil(response.problem)
        XCTAssertEqual(count, 0)
    }

    /// MIDI arrives on the main thread of the iPad, so a request must not be read there.
    func testRequestsAreReadOffTheMainThread() async throws {
        let key = NWParameters.pairingKey
        let listener = try NWListener(using: .nearby(keys: [("test", key)]))
        defer { listener.cancel() }
        let accepted = AsyncStream<NWConnection> { continuation in
            listener.newConnectionHandler = { continuation.yield($0) }
        }
        listener.start(queue: .global())
        for _ in 0..<200 where (listener.port?.rawValue ?? 0) == 0 { try await Task.sleep(for: .milliseconds(10)) }

        let client = NWConnection(to: .hostPort(host: "127.0.0.1", port: try XCTUnwrap(listener.port)), using: .nearby(keys: [("test", key)]))
        defer { client.cancel() }
        async let opened: Void = client.open(on: .global())
        var incoming = accepted.makeAsyncIterator()
        let next = await incoming.next()
        let server = try XCTUnwrap(next)
        defer { server.cancel() }
        try await server.open(on: .global())
        try await opened
        try await client.sendRequest(NearbyRequest(macID: UUID(), macName: "Studio"), key: key)

        let wasOnMain = OSAllocatedUnfairLock(initialState: true)
        // This test is on the main actor, as the host is. The key is asked for after decoding.
        _ = try await server.receiveRequest { @Sendable _ in
            wasOnMain.withLock { $0 = pthread_main_np() != 0 }
            return key
        }
        XCTAssertFalse(wasOnMain.withLock { $0 })
    }

    func testConnectionsThatSayNothingAreLimited() async throws {
        let host = makeHost()
        host.start()
        defer { host.stop() }
        _ = try await client.pair(code: host.beginPairing(), with: endpoint(of: host))
        let pairing = try macPairings.all()[0], endpoint = try await endpoint(of: host)

        let closed = OSAllocatedUnfairLock(initialState: 0)
        let silent = (0..<30).map { _ in NWConnection(to: endpoint, using: .tcp) }
        for connection in silent {
            connection.start(queue: .global())
            connection.receive(minimumIncompleteLength: 1, maximumLength: 1) { _, _, _, _ in closed.withLock { $0 += 1 } }
        }
        for _ in 0..<200 where closed.withLock({ $0 }) < 22 { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertEqual(closed.withLock { $0 }, 22)

        for connection in silent { connection.cancel() }
        try await Task.sleep(for: .milliseconds(200))
        try await client.sync(with: endpoint, pairing: pairing)
    }

    /// Without the iPad's clock: nearby is always the newest.
    func testNearbyReportReplacesOneFromTheFuture() async throws {
        var future = inventory(at: Date(timeIntervalSinceNow: 5000))
        future.name = "Old"
        try library.save(future)
        let host = makeHost()
        host.start()
        defer { host.stop() }
        _ = try await client.pair(code: host.beginPairing(), with: endpoint(of: host))
        try await client.sync(with: endpoint(of: host), pairing: macPairings.all()[0])
        XCTAssertEqual(try library.devices().items.map(\.name), ["Stage iPad"])
    }

    /// An iPad gets them over two routes, so the date alone has to tell which is newer.
    func testEveryPackageIsLaterThanTheOneBefore() throws {
        let file = library.directory.appending(path: "Mac.json")
        let id = try library.macID()
        // The clock was an hour ahead and has been set right
        let ahead = Date(timeIntervalSinceNow: 3600)
        let text = "{\"formatVersion\": 1, \"id\": \"\(id)\", \"lastSentAt\": \"\(ahead.formatted(.iso8601))\"}"
        try Data(text.utf8).write(to: file)
        var last = ahead - 1
        for _ in 0..<20 {
            let package: SetlistPackage = try Library.decode(Library.encode(library.package(macName: "Studio")))
            XCTAssertGreaterThan(package.sentAt, last)
            XCTAssertEqual(package.macID, id)
            last = package.sentAt
        }
    }

    func testReportsInTheSameSecondAreToldApart() throws {
        let date = Date(timeIntervalSince1970: 1_800_000_000.2)
        try library.receive(inventory(at: date))
        var newer = inventory(at: date + 0.5)
        newer.name = "Newer"
        try library.receive(newer)
        XCTAssertEqual(try library.devices().items.map(\.name), ["Newer"])
        let plain: DeviceInventory = try Library.decode(Data(#"{"formatVersion":1,"id":"\#(ipadID)","name":"A","publishedAt":"2027-01-03T09:00:00Z","plugins":[],"channels":[]}"#.utf8))
        XCTAssertEqual(plain.publishedAt.timeIntervalSince1970, 1_798_966_800)
    }

    /// The first, a middle or the last character is wrong.
    private func wrong(_ code: PairingCode, at index: Int = 3) throws -> PairingCode {
        var text = Array(code.text)
        text[index] = text[index] == "A" ? "B" : "A"
        return try PairingCode(String(text))
    }

    /// Connects as a Mac and stops right after the iPad answered.
    private func startPairing(with host: NearbyHost) async throws -> NWConnection {
        let connection = NWConnection(to: try await endpoint(of: host), using: .nearby(keys: [(NWParameters.pairingIdentity, NWParameters.pairingKey)]))
        try await connection.open(on: .global())
        let key = Curve25519.KeyAgreement.PrivateKey().publicKey.rawRepresentation
        try await connection.sendRequest(NearbyRequest(macID: UUID(), macName: "Slow", publicKey: key), key: NWParameters.pairingKey)
        let response: NearbyResponse = try await connection.receiveMessage()
        XCTAssertNotNil(response.publicKey, response.problem ?? "")
        return connection
    }

    func testAnotherOfferEndsAnAttempt() async throws {
        let host = makeHost()
        var renewed = 0
        host.onNewCode = { _ in renewed += 1 }
        _ = host.beginPairing()
        host.start()
        defer { host.stop() }

        for cancelsFirst in [true, false] {
            let old = try await startPairing(with: host)
            if cancelsFirst { host.cancelPairing() }
            let code = host.beginPairing()
            await assertThrows("closed too early") { _ = try await old.receivePairing(\.commitment) }
            try await Task.sleep(for: .milliseconds(50))
            XCTAssertEqual(renewed, 0)
            let name = try await client.pair(code: code, with: endpoint(of: host))
            XCTAssertEqual(name, "Stage iPad")
            _ = host.beginPairing()
        }
        XCTAssertEqual(try ipadPairings.all().map(\.name), ["Studio"])
    }

    func testIPadDoesNotPairWhenTheMacCannotSave() async throws {
        let host = makeHost()
        let code = host.beginPairing()
        var ended = 0, renewed = 0
        host.onPairingEnded = { _ in ended += 1 }
        host.onNewCode = { _ in renewed += 1 }
        host.start()
        defer { host.stop() }

        // A folder is in the way of the file
        let file = folder.appending(path: "Mac.json")
        try FileManager.default.createDirectory(at: file.appendingPathExtension("new").appending(path: "x"), withIntermediateDirectories: true)
        let broken = PairingStore(file: file)
        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: file.appendingPathExtension("new").path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: file.appendingPathExtension("new").path) }
        await assertThrows("Could not save") {
            _ = try await NearbyClient(library: library, pairings: broken, macName: "Studio").pair(code: code, with: endpoint(of: host))
        }
        for _ in 0..<100 where renewed == 0 { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertEqual([ended, renewed], [0, 1])
        XCTAssertEqual(try ipadPairings.all(), [])
    }

    func testPairingStopsAfterFiveWrongCodes() async throws {
        let host = makeHost()
        var code = host.beginPairing(), ended = 0, renewed = 0
        host.onNewCode = { code = $0; renewed += 1 }
        host.onPairingEnded = { if $0 == nil { ended += 1 } }
        host.start()
        defer { host.stop() }
        let endpoint = try await endpoint(of: host)
        for attempt in 1...5 {
            await assertThrows("did not accept") { _ = try await client.pair(code: wrong(code, at: attempt % 4), with: endpoint) }
            for _ in 0..<100 where renewed + ended < attempt { try await Task.sleep(for: .milliseconds(10)) }
        }
        XCTAssertEqual([renewed, ended], [4, 1])
        XCTAssertNil(host.port)
        XCTAssertEqual(try ipadPairings.all(), [])
    }

    /// Someone in between has their own keys with each side, so nothing they pass on fits.
    func testPassingOnTheProofsDoesNotWork() throws {
        typealias Key = Curve25519.KeyAgreement.PrivateKey
        let code = PairingCode(), macKey = Key(), ipadKey = Key(), middle = Key()
        func party(_ key: Key, _ name: String) -> PairingExchange.Party { .init(id: ipadID, name: name, publicKey: key.publicKey.rawRepresentation) }
        let mac = try PairingExchange(code: code, privateKey: macKey, mac: party(macKey, "Mac"), iPad: party(middle, "iPad"))
        let ipad = try PairingExchange(code: code, privateKey: ipadKey, mac: party(middle, "Mac"), iPad: party(ipadKey, "iPad"))
        XCTAssertFalse(ipad.check(0, by: .mac, commitment: mac.commitment(0, by: .mac), nonce: mac.nonce(0)))
        XCTAssertFalse(mac.check(0, by: .iPad, commitment: ipad.commitment(0, by: .iPad), nonce: ipad.nonce(0)))

        // Without anyone in between it fits, but not for another round or the other side
        let real = try PairingExchange(code: code, privateKey: macKey, mac: party(macKey, "Mac"), iPad: party(ipadKey, "iPad"))
        let other = try PairingExchange(code: code, privateKey: ipadKey, mac: party(macKey, "Mac"), iPad: party(ipadKey, "iPad"))
        for round in 0..<4 { XCTAssertTrue(other.check(round, by: .mac, commitment: real.commitment(round, by: .mac), nonce: real.nonce(round))) }
        XCTAssertFalse(other.check(1, by: .mac, commitment: real.commitment(0, by: .mac), nonce: real.nonce(0)))
        XCTAssertFalse(other.check(0, by: .iPad, commitment: real.commitment(0, by: .mac), nonce: real.nonce(0)))
        XCTAssertEqual(real.secret, other.secret)
        XCTAssertTrue(other.check(.agreed, by: .mac, proof: real.proof(.agreed, by: .mac)))
        XCTAssertFalse(other.check(.saved, by: .mac, proof: real.proof(.agreed, by: .mac)))
        XCTAssertFalse(other.check(.agreed, by: .iPad, proof: real.proof(.agreed, by: .mac)))
        XCTAssertNotEqual(mac.secret, ipad.secret)
    }

    func testCodeRunsOut() async throws {
        let host = makeHost()
        var ended = 0
        host.onPairingEnded = { if $0 == nil { ended += 1 } }
        host.start()
        defer { host.stop() }
        _ = host.beginPairing(for: 0.05)
        for _ in 0..<100 where ended == 0 { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertEqual(ended, 1)
        XCTAssertNil(host.port)
    }

    func testCodes() throws {
        let code = PairingCode()
        XCTAssertEqual(code.text.count, 4)
        XCTAssertEqual(try PairingCode(" \(code.text.lowercased()) "), code)
        XCTAssertGreaterThan(Set((0..<50).map { _ in PairingCode().text }).count, 40)
        for text in ["", "ABC", code.text + "A", "ABC0"] { XCTAssertThrowsError(try PairingCode(text)) }
    }

    func testSecretsAreOnlyReadableByTheOwner() throws {
        try macPairings.add(Pairing(deviceID: ipadID, name: "A", secret: Data(count: 32)))
        try macPairings.add(Pairing(deviceID: ipadID, name: "B", secret: Data(count: 32)))
        XCTAssertEqual(try macPairings.all().map(\.name), ["B"])
        let file = folder.appending(path: "Library-Pairings.json")
        XCTAssertEqual(try FileManager.default.attributesOfItem(atPath: file.path)[.posixPermissions] as? Int, 0o600)
    }

    func testCloudFolder() throws {
        let cloud = CloudFolder(directory: folder.appending(path: "Cloud"))
        XCTAssertEqual(try cloud.packages().items, [])
        try cloud.send(library.package(macName: "Studio"))
        try cloud.send(library.package(macName: "Studio 2"))
        XCTAssertEqual(try cloud.packages().items.map(\.macName), ["Studio 2"])
        XCTAssertEqual(try cloud.packages().items.first?.songs.map(\.title), ["Way Maker"])

        try cloud.publish(inventory())
        try library.receive(XCTUnwrap(cloud.devices().items.first))
        // An older report that arrives late changes nothing
        var old = inventory(at: Date(timeIntervalSinceNow: -1000))
        old.name = "Old"
        try library.receive(old)
        XCTAssertEqual(try library.devices().items.map(\.name), ["Stage iPad"])
    }

    /// Without the download it cannot be read, but it must not be missed without a word.
    func testCloudFileThatIsNotDownloadedIsNotSkipped() throws {
        let cloud = CloudFolder(directory: folder.appending(path: "Cloud"))
        try cloud.send(library.package(macName: "Studio"))
        try Data().write(to: cloud.directory.appending(path: "Macs/.OTHER.json.icloud"))
        let contents = try cloud.packages()
        XCTAssertEqual(contents.items.count, 1)
        XCTAssertEqual(contents.problems.count, 1)
        XCTAssertTrue(contents.problems.first?.hasPrefix("Macs/OTHER.json") == true)
    }

    func testNothingIsSentWhenPartOfTheLibraryIsUnreadable() throws {
        try Data("oops".utf8).write(to: library.directory.appending(path: "Songs/broken.json"))
        XCTAssertThrowsError(try library.package(macName: "Studio"))
    }
}
