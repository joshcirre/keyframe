@testable import KeyframeKit
import XCTest

@MainActor
final class SetlistReceiverTests: XCTestCase {
    private var directory: URL!
    private var store: SessionStore!
    private var receiver: SetlistReceiver!
    private var song = LibrarySong(title: "Way Maker", bpm: 68)
    private var setlist = LibrarySetlist(name: "Sunday")
    private let macID = UUID()
    /// Every package is a second newer than the one before.
    private var sentAt = Date(timeIntervalSinceNow: -1000)

    override func setUp() async throws {
        directory = FileManager.default.temporaryDirectory.appending(path: "SetlistReceiverTests-\(UUID().uuidString)")
        song.key = try MusicalKey("E")
        setlist.items = [SetlistItem(songID: song.id)]
        relaunch()
        store.currentSession.name = "Now"
        store.currentSession.channels = [ChannelConfiguration(name: "Keys")]
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: directory)
    }

    // MARK: - Helpers

    private var sessionsDirectory: URL { directory.appending(path: "Sessions") }

    private func relaunch() {
        store?.saveCurrentSession()
        store?.flushPendingSave()
        store = SessionStore(directory: directory)
        receiver = SetlistReceiver(directory: directory.appending(path: "Sync"), store: store)
    }

    private func package() -> SetlistPackage {
        sentAt += 1
        return SetlistPackage(macID: macID, macName: "Studio", sentAt: sentAt, songs: [song], setlists: [setlist])
    }

    private func receive(_ package: SetlistPackage? = nil, over route: SetlistReceiver.Route = .nearby, now: Date = Date()) async throws {
        try await receiver.receive(package ?? self.package(), over: route, now: now) { [] }
    }

    // MARK: - Importing

    func testNewSetlistIsSavedWithoutTouchingTheOpenSession() async throws {
        let open = store.currentSession
        try await receive()

        XCTAssertEqual(store.currentSession, open)
        XCTAssertEqual(store.savedSessions.map(\.name), ["Sunday"])
        XCTAssertEqual(receiver.receipts.map(\.sessionName), ["Sunday"])
        XCTAssertEqual(receiver.receipts.first?.revision, try setlist.revision(songs: [song]))
        XCTAssertEqual(receiver.arrivals, ["Sunday"])
        XCTAssertEqual(receiver.lastRoute, .nearby)
        XCTAssertNil(store.recoveryMessage)

        let imported = store.savedSessions
        relaunch()
        XCTAssertEqual(store.savedSessions, imported)
        XCTAssertEqual(receiver.receipts.map(\.sessionName), ["Sunday"])
    }

    func testRepeatedPackageDoesNothing() async throws {
        let package = package()
        try await receive(package)
        let sessions = store.savedSessions
        receiver.arrivals = []

        try await receive(package, over: .cloud)
        try await receive()
        relaunch()
        try await receive()
        XCTAssertEqual(store.savedSessions, sessions)
        XCTAssertEqual(receiver.arrivals, [])
    }

    func testIncompleteSetlistIsFinishedOnceThePluginIsInstalled() async throws {
        let plugin = DeviceInventory.Plugin(id: "aumu/pad1/Test", name: "Dreamy Pad", manufacturer: "Test", kind: .instrument)
        song.elements = [Element(name: "Pad", plugin: plugin.id)]
        try await receive()
        let id = store.savedSessions.first?.id
        XCTAssertEqual(receiver.receipts.first?.problems?.count, 1)

        // Still missing, so there is nothing new to show
        receiver.arrivals = []
        try await receive()
        XCTAssertEqual(receiver.arrivals, [])

        try await receiver.receive(package(), over: .nearby) { [plugin] }
        XCTAssertEqual(store.savedSessions.map(\.id), [id])
        XCTAssertEqual(store.savedSessions.first?.channels.map(\.name), ["Keys", "Dreamy Pad"])
        XCTAssertEqual(receiver.receipts.first?.problems, [])
        let packages = try FileManager.default.contentsOfDirectory(atPath: directory.appending(path: "Sync/Packages").path)
        XCTAssertEqual(packages.count, 1)
    }

    func testBothRoutesAtOnceSaveOneSession() async throws {
        let package = package()
        async let first: Void = receive(package)
        async let second: Void = receive(package, over: .cloud)
        _ = try await (first, second)
        XCTAssertEqual(store.savedSessions.count, 1)
    }

    func testOlderPackageThatArrivesLateIsIgnored() async throws {
        let old = package()
        song.bpm = 80
        try await receive()
        try await receive(old, over: .cloud)
        XCTAssertEqual(store.savedSessions.map { $0.songs[0].bpm }, [80])
    }

    func testUnchangedSessionIsReplacedByARevision() async throws {
        try await receive()
        let id = store.savedSessions[0].id
        song.bpm = 80
        relaunch()  // The dates must survive being written
        try await receive()

        XCTAssertEqual(store.savedSessions.map(\.id), [id])
        XCTAssertEqual(store.savedSessions.map(\.name), ["Sunday"])
        XCTAssertEqual(store.savedSessions[0].songs[0].bpm, 80)
        XCTAssertEqual(receiver.receipts.map(\.revision), [try setlist.revision(songs: [song])])
        let packages = try FileManager.default.contentsOfDirectory(atPath: directory.appending(path: "Sync/Packages").path)
        XCTAssertEqual(packages.count, 1)
    }

    func testEditedSessionIsKept() async throws {
        try await receive()
        let previous = store.currentSession
        store.loadSession(store.savedSessions[0])
        store.currentSession.masterVolume = 0.3
        // What updateSavedSession does, without the real audio engine
        store.saveCurrentSession()
        store.savedSessions[0] = store.currentSession
        store.saveSessions()
        store.loadSession(previous)

        song.bpm = 80
        try await receive()
        XCTAssertEqual(store.savedSessions.map(\.name), ["Sunday", "Sunday (2)"])
        XCTAssertEqual(store.savedSessions[0].masterVolume, 0.3)
        XCTAssertEqual(receiver.receipts.map(\.sessionName), ["Sunday (2)"])

        // The new one is unchanged, so it is the one that is replaced
        song.bpm = 90
        try await receive()
        XCTAssertEqual(store.savedSessions.map { $0.songs[0].bpm }, [68, 90])
    }

    func testOpenSessionIsKept() async throws {
        try await receive()
        store.loadSession(store.savedSessions[0])
        let open = store.currentSession
        song.bpm = 80
        try await receive()

        XCTAssertEqual(store.currentSession, open)
        XCTAssertEqual(store.savedSessions.map(\.name), ["Sunday", "Sunday (2)"])
        XCTAssertEqual(store.savedSessions.map { $0.songs[0].bpm }, [68, 80])
    }

    func testDeletedSessionHasNoReceiptAndDoesNotComeBack() async throws {
        try await receive()
        store.deleteSession(store.savedSessions[0])
        try await receive()
        XCTAssertEqual(store.savedSessions, [])
        XCTAssertEqual(receiver.receipts, [])
    }

    func testSetlistDeletedOnTheMacStays() async throws {
        try await receive()
        var empty = package()
        empty.setlists = []
        try await receive(empty)
        XCTAssertEqual(store.savedSessions.count, 1)
        XCTAssertEqual(receiver.receipts.count, 1)
    }

    // MARK: - Failure

    func testFailedWriteLeavesNoReceiptAndCanBeRetried() async throws {
        store.saveCurrentSession()
        store.flushPendingSave()
        // A file where the folder belongs
        try Data().write(to: sessionsDirectory)
        let package = package()
        do {
            try await receive(package)
            XCTFail("Did not throw")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("\"Sunday\" could not be saved"), error.localizedDescription)
        }
        XCTAssertEqual(store.savedSessions, [])
        XCTAssertEqual(receiver.receipts, [])
        XCTAssertNil(receiver.lastSync)
        XCTAssertNil(store.recoveryMessage, "That is an alert over the controls")

        try FileManager.default.removeItem(at: sessionsDirectory)
        try await receive(package)
        XCTAssertEqual(receiver.receipts.count, 1)
    }

    func testFailedReplacementKeepsTheOldSession() async throws {
        try await receive()
        let old = store.savedSessions
        let receipts = receiver.receipts
        try FileManager.default.removeItem(at: sessionsDirectory)
        try Data().write(to: sessionsDirectory)

        song.bpm = 80
        do {
            try await receive()
            XCTFail("Did not throw")
        } catch {}
        XCTAssertEqual(store.savedSessions, old)
        XCTAssertEqual(receiver.receipts, receipts)
    }

    // MARK: - Dates

    func testOldSetlistsAreSkipped() async throws {
        let now = Date()
        func day(_ offset: Double) -> String {
            now.addingTimeInterval(offset * 86400).formatted(Date.ISO8601FormatStyle(timeZone: .current).year().month().day())
        }
        setlist.date = day(-2)
        try await receive(now: now)
        XCTAssertEqual(store.savedSessions, [])
        XCTAssertEqual(receiver.receipts, [])

        for offset in [-1.0, 0, 30] {
            setlist.id = UUID()
            setlist.date = day(offset)
            try await receive(now: now)
        }
        XCTAssertEqual(store.savedSessions.count, 3)
    }
}
