import XCTest

@MainActor
final class PersistenceTests: XCTestCase {
    private var directory: URL!
    private var defaults: UserDefaults!
    private var suiteName: String!

    override func setUp() async throws {
        directory = FileManager.default.temporaryDirectory.appending(path: "PersistenceTests-\(UUID().uuidString)")
        suiteName = "PersistenceTests-\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suiteName)
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: directory)
        defaults.removePersistentDomain(forName: suiteName)
    }

    // MARK: - Helpers

    private var currentFile: URL { directory.appending(path: "CurrentSession.json") }

    private func savedFile(_ session: Session) -> URL {
        directory.appending(path: "Sessions/\(session.id.uuidString).json")
    }

    private func makeStore(delay: TimeInterval = 0.5) -> SessionStore {
        SessionStore(directory: directory, legacyDefaults: defaults, saveDelay: delay)
    }

    private func recoveredData() -> [Data] {
        let folder = directory.appending(path: "Recovery")
        let files = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? []
        return files.compactMap { try? Data(contentsOf: $0) }
    }

    private func store(named names: String..., in store: SessionStore) {
        for name in names {
            store.savedSessions.append(Session(name: name))
        }
        store.saveSessions()
        store.flushPendingSave()
    }

    // MARK: - Round trips

    func testCurrentAndSavedSessionsSurviveRelaunch() {
        let first = makeStore()
        XCTAssertNil(first.recoveryMessage)
        first.currentSession.name = "Tonight"
        first.saveCurrentSession()
        store(named: "A", "B", "C", in: first)

        let second = makeStore()
        XCTAssertEqual(second.currentSession, first.currentSession)
        XCTAssertEqual(second.savedSessions, first.savedSessions)
        XCTAssertNil(second.recoveryMessage)
    }

    func testReorderKeepsThePlayingCueAndItsMixAcrossLaunches() {
        let store = makeStore()
        let guitar = ChannelConfiguration(kind: .audioInput, name: "Acoustic", volume: 0.74)
        let songs = ["Intro", "Verse", "Chorus", "Ending"].enumerated().map {
            PerformanceSong(name: $0.element, bpm: 86, order: $0.offset)
        }
        store.loadSession(Session(name: "Show", channels: [guitar], songs: songs, activeSongId: songs[0].id))
        store.moveSong(from: 0, to: 1)
        XCTAssertEqual(store.currentSession.activeSong?.name, "Intro")
        XCTAssertEqual(store.currentSession.songs.map(\.name), ["Verse", "Intro", "Chorus", "Ending"])
        store.moveSong(from: 3, to: 0)
        store.flushPendingSave()
        let restored = makeStore().currentSession
        XCTAssertEqual(restored.songs.map(\.order), [0, 1, 2, 3])
        XCTAssertEqual(restored.songs.map(\.name), ["Ending", "Verse", "Intro", "Chorus"])
        XCTAssertEqual(restored.activeSongId, songs[0].id)
        XCTAssertEqual(restored.channels, [guitar])
    }

    func testDeletedSessionStaysDeleted() {
        let first = makeStore()
        store(named: "Delete", "Keep", in: first)
        // A second version, so that a backup exists too
        first.savedSessions[0].masterVolume = 0.5
        first.saveSessions()
        first.deleteSession(first.savedSessions[0])
        first.flushPendingSave()

        XCTAssertEqual(makeStore().savedSessions.map(\.name), ["Keep"])
    }

    func testSessionsLargerThanTheUserDefaultsLimitPersist() {
        let preset = Data((0..<3_000_000).map { UInt8(truncatingIfNeeded: $0 &* 31) })
        let plugin = PluginConfiguration(
            name: "Sampler", manufacturerName: "Test",
            componentType: 1, componentSubType: 2, componentManufacturer: 3, presetData: preset
        )
        let first = makeStore()
        first.currentSession.channels = [ChannelConfiguration(instrument: plugin)]
        first.saveCurrentSession()
        first.savedSessions = (0..<3).map { Session(name: "Big \($0)", channels: [ChannelConfiguration(instrument: plugin)]) }
        first.saveSessions()
        first.flushPendingSave()

        let second = makeStore()
        XCTAssertEqual(second.currentSession.channels.first?.instrument?.presetData, preset)
        XCTAssertEqual(second.savedSessions, first.savedSessions)
    }

    func testMIDISourceRoundTrip() throws {
        for source in [nil, "__none__", "Keystation"] {
            let channel = ChannelConfiguration(midiSourceName: source)
            let decoded = try JSONDecoder().decode(ChannelConfiguration.self, from: JSONEncoder().encode(channel))
            XCTAssertEqual(decoded.midiSourceName, source)
        }
    }

    // MARK: - Unreadable files

    func testCorruptCurrentSessionFallsBackToBackupAndKeepsBytes() throws {
        let first = makeStore()
        first.currentSession.name = "Version 1"
        first.saveCurrentSession()
        first.flushPendingSave()
        first.currentSession.name = "Version 2"
        first.saveCurrentSession()
        first.flushPendingSave()

        let garbage = Data("{ not a session".utf8)
        try garbage.write(to: currentFile)

        let second = makeStore()
        XCTAssertEqual(second.currentSession.name, "Version 1")
        XCTAssertNotNil(second.recoveryMessage)
        XCTAssertEqual(recoveredData(), [garbage])

        // The restored version is a normal file again
        let third = makeStore()
        XCTAssertEqual(third.currentSession.name, "Version 1")
        XCTAssertNil(third.recoveryMessage)
    }

    func testCorruptCurrentSessionWithoutBackupIsNotOverwritten() throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let garbage = Data("garbage".utf8)
        try garbage.write(to: currentFile)

        let store = makeStore()
        XCTAssertNotNil(store.recoveryMessage)
        store.saveCurrentSession()
        store.flushPendingSave()
        store.saveCurrentSession()
        store.flushPendingSave()

        XCTAssertEqual(recoveredData(), [garbage])
    }

    func testUnreadableFileThatCannotBeMovedAsideBlocksSaving() throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let garbage = Data("garbage".utf8)
        try garbage.write(to: currentFile)
        // A plain file where the recovery folder belongs makes the move fail
        try Data().write(to: directory.appending(path: "Recovery"))

        let store = makeStore()
        store.saveCurrentSession()
        store.flushPendingSave()

        XCTAssertEqual(try Data(contentsOf: currentFile), garbage)
    }

    func testOneBadSavedSessionDoesNotHideTheOthers() throws {
        let first = makeStore()
        store(named: "A", "B", "C", in: first)
        let garbage = Data("{}".utf8)
        try garbage.write(to: savedFile(first.savedSessions[1]))

        let second = makeStore()
        XCTAssertEqual(second.savedSessions.map(\.name), ["A", "C"])
        XCTAssertNotNil(second.recoveryMessage)
        XCTAssertEqual(recoveredData(), [garbage])
    }

    func testFailedSaveIsReported() async throws {
        try Data().write(to: directory)  // A file where the folder belongs
        let store = SessionStore(directory: directory)
        store.saveCurrentSession()
        store.flushPendingSave()

        let reported = expectation(description: "The result reaches the main queue")
        DispatchQueue.main.async { reported.fulfill() }
        await fulfillment(of: [reported], timeout: 5)
        XCTAssertNotNil(store.recoveryMessage)
    }

    func testNamedCopyTracksWriteFailureUntilTheRetryActuallyFinishes() async throws {
        let store = SessionStore(directory: directory)
        let copy = Session(name: "Sunday")
        store.currentSession = copy
        store.savedSessions = [copy]
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let blocked = directory.appending(path: "Sessions")
        try Data().write(to: blocked)

        func save() async {
            store.saveSessions()
            store.saveCurrentSession()
            store.writePendingSave()
            await withCheckedContinuation { continuation in
                store.afterPendingWrites { continuation.resume() }
            }
        }

        await save()
        XCTAssertTrue(store.currentSaveFailed)
        XCTAssertTrue(store.savedCopyNeedsRetry(copy.id))
        XCTAssertFalse(store.savedCopyNeedsRetry(UUID()))
        XCTAssertTrue(FileManager.default.fileExists(atPath: currentFile.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: savedFile(copy).path))

        store.recoveryMessage = nil
        await save()
        XCTAssertNil(store.recoveryMessage, "Repeated failures keep the inline warning without another alert")
        XCTAssertTrue(store.currentSaveFailed)

        store.recoveryMessage = "An unrelated plugin needs attention."
        try FileManager.default.removeItem(at: blocked)
        await save()
        XCTAssertFalse(store.currentSaveFailed)
        XCTAssertFalse(store.savedCopyNeedsRetry(copy.id))
        XCTAssertEqual(store.recoveryMessage, "An unrelated plugin needs attention.")
        XCTAssertEqual(SessionStore(directory: directory).savedSessions, [copy])
    }

    // MARK: - Migration

    func testMigrationMovesSessionsOnceAndKeepsOldKeys() throws {
        let current = Session(name: "Current")
        let saved = [Session(name: "A"), Session(name: "B")]
        let currentData = try JSONEncoder().encode(current)
        defaults.set(currentData, forKey: "currentSession")
        defaults.set(try JSONEncoder().encode(saved), forKey: "savedSessions")

        let first = makeStore()
        XCTAssertEqual(first.currentSession, current)
        XCTAssertEqual(first.savedSessions, saved)
        XCTAssertNil(first.recoveryMessage)
        XCTAssertEqual(defaults.data(forKey: "currentSession"), currentData)
        XCTAssertNotNil(defaults.data(forKey: "savedSessions"))

        first.currentSession.name = "Edited"
        first.saveCurrentSession()
        first.deleteSession(saved[0])
        first.flushPendingSave()

        let second = makeStore()
        XCTAssertEqual(second.currentSession.name, "Edited")
        XCTAssertEqual(second.savedSessions.map(\.name), ["B"])
    }

    func testMigrationKeepsReadableSessionsAndRawBytes() throws {
        let good = try JSONSerialization.jsonObject(with: JSONEncoder().encode(Session(name: "Good")))
        let savedData = try JSONSerialization.data(withJSONObject: [["name": "Bad"], good])
        let currentData = Data("not json".utf8)
        defaults.set(savedData, forKey: "savedSessions")
        defaults.set(currentData, forKey: "currentSession")

        let store = makeStore()
        XCTAssertEqual(store.savedSessions.map(\.name), ["Good"])
        XCTAssertNotNil(store.recoveryMessage)
        XCTAssertEqual(Set(recoveredData()), [savedData, currentData])
    }

    func testMigrationKeepsSessionsThatShareAnID() throws {
        let original = Session(name: "Original")
        var copy = original
        copy.name = "Copy"
        defaults.set(try JSONEncoder().encode([original, copy]), forKey: "savedSessions")

        XCTAssertEqual(Set(makeStore().savedSessions.map(\.name)), ["Original", "Copy"])
        XCTAssertEqual(Set(makeStore().savedSessions.map(\.name)), ["Original", "Copy"])
    }

    // MARK: - Debounce

    func testRepeatedSavesAreCombined() async throws {
        let store = makeStore(delay: 0.2)
        for step in 0..<100 {
            store.currentSession.masterVolume = Float(step) / 100
            store.saveCurrentSession()
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: currentFile.path))

        try await Task.sleep(for: .seconds(0.6))
        store.flushPendingSave()
        let written = try JSONDecoder().decode(Session.self, from: Data(contentsOf: currentFile))
        XCTAssertEqual(written.masterVolume, 0.99)
        // A second write would have left the first one here
        XCTAssertFalse(FileManager.default.fileExists(atPath: directory.appending(path: "Backups/CurrentSession.json").path))
    }
}
