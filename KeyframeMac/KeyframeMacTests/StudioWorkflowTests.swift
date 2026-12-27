import AppKit
import XCTest
import KeyframeKit
import SwiftUI

/// Every test has its own library, report, editable set, destination and defaults.
@MainActor
struct StudioRig {
    let dir = URL.temporaryDirectory.appending(path: "Studio-\(UUID())")
    let suite = "Studio-\(UUID())"
    let prefs: UserDefaults
    let library: Library
    let folder: CloudFolder
    let workspace: StudioWorkspace
    let tablet: DeviceInventory
    let theme: ThemeProvider
    let report: PluginSounds

    init(attached: Bool = true) throws {
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        prefs = defaults
        theme = ThemeProvider(defaults: defaults, apply: { _ in })
        let local = Library(directory: dir.appending(path: "Mac/Library"))
        let destination = dir.appending(path: "Distribution")
        let storage = StudioStorage(cloud: attached ? destination : nil, local: local)
        library = local
        folder = CloudFolder(directory: destination)
        workspace = StudioWorkspace(storage: storage, defaults: defaults)
        let synth = DeviceInventory.Plugin(id: "aumu/Dawn/Test", name: "Dawn", manufacturer: "Test", kind: .instrument)
        let presets = [PluginSounds.Preset(name: "First light", number: 3), .init(name: "Copper", number: 7)]
        let attack = PluginSounds.Parameter(path: "env.a", name: "Attack", address: "18", min: 0, max: 2,
                                             value: 0.2, unit: "s", choices: nil, writable: true)
        let detail = PluginSounds(plugin: synth.id, version: "1.2.1", presets: presets, parameters: [attack],
                                  receivesMIDI: true, outputs: 1)
        report = detail
        var device = DeviceInventory(id: UUID(), name: "Stage iPad", publishedAt: .now, plugins: [
            .init(id: SoundPatch.samplerID, name: "AUSampler", manufacturer: "Apple", kind: .instrument),
            .init(id: GuitarSetup.bloomID, name: "Bloom", manufacturer: "Bloom", kind: .effect), synth
        ], channels: [
            .init(id: UUID(), name: "Pickup", plugins: [], kind: .audioInput),
            .init(id: UUID(), name: "Soft keys", plugins: [synth.id], kind: .instrument)
        ])
        device.soundDesignVersion = 1
        device.sounds = [detail.summary]
        tablet = device
        try folder.saveSounds(detail, device: device.id)
        try folder.publish(device)
    }

    func close() {
        workspace.sounds.stop()
        try? FileManager.default.removeItem(at: dir)
        prefs.removePersistentDomain(forName: suite)
    }

    func show() throws -> StudioDraft {
        let titles = ["Morning light", "The crossing", "Open water", "Distant shore", "Low tide", "Home", "Home · Reprise"]
        let keys = ["G", "A", "Bb", "F", "G", "Db", "Db"]
        let tempo = [86, 113, 126, 104, 92, 72, 72]
        var entries = [StudioEntry]()
        for i in titles.indices {
            var entry = StudioEntry(title: titles[i])
            entry.song.key = try MusicalKey(keys[i])
            entry.song.bpm = Double(tempo[i])
            entry.song.timeSignature = "4/4"
            for cue in ["Intro", "Verse", "Chorus", "Bridge", "Ending"].prefix(i == 0 ? 5 : 3) {
                entry.song.addSection(cue)
            }
            if i == 0 {
                entry.notes = "Fingerpick the intro. Bring in the band on the second verse."
                entry.song.sections?[2].notes = "Let the steel carry the transition."
                entry.song.sections?[2].fadeSeconds = 1.5
            }
            let voices: [SoundPatch.Voice] = i == 0 ? [.halo, .pulse, .bass, .steel, .strings] : [.halo]
            for (j, voice) in voices.enumerated() {
                let layer = try XCTUnwrap(StudioSound(.voice(voice)).makeLayer(on: tablet, guitar: true))
                let name = try entry.song.addLayer(layer, in: 0)
                for s in 0..<(entry.song.sections?.count ?? 0) {
                    let audible = j == 0 || (s > 0 && j <= s + 1)
                    let volume = [0.58, 0.39, 0.68, 0.33, 0.49][j]
                    entry.song.setLevel(audible ? volume : nil, for: name, in: s)
                }
            }
            entries.append(entry)
        }
        var show = StudioDraft(name: "Sunday morning · Acoustic", entries: entries)
        show.guitar = GuitarSetup(channel: "Pickup", level: 0.85, dynamics: 64, capo: 2)
        return show
    }

    func openShow() async throws {
        let draft = try show()
        _ = try library.saveStudio(draft, comparedTo: .init())
        await workspace.start()
        XCTAssertNil(workspace.problem)
        XCTAssertEqual(workspace.draft?.id, draft.id)
        workspace.selectCue(2)
    }
}

@MainActor
final class StudioWorkflowTests: XCTestCase {
    func testChangingAnInstrumentKeepsTheMixAndBloomLanesAndCanBeUndone() async throws {
        let rig = try StudioRig()
        defer { rig.close() }
        try await rig.openShow()
        let studio = rig.workspace
        let prior = try XCTUnwrap(studio.entry?.song)
        studio.inspect("Round bass")
        studio.browse(replacing: "Round bass")
        studio.bank = .units
        studio.soundSearch = "dawn"
        XCTAssertTrue(studio.drop([.init(.instrument(rig.tablet.id, rig.report.plugin))], at: 2, replacing: studio.replacement))
        XCTAssertEqual(studio.currentLayer?.plugin, rig.report.plugin)
        XCTAssertEqual(studio.currentLayer?.bloomPart, .bass)
        XCTAssertNil(studio.currentLayer?.patch)
        XCTAssertEqual(studio.entry?.song.sections, prior.sections)
        XCTAssertEqual(try studio.entry?.song.bloomSlots(), try prior.bloomSlots())
        XCTAssertNil(studio.replacement)
        XCTAssertEqual(studio.bank, .units)
        XCTAssertEqual(studio.soundSearch, "dawn")
        studio.undo()
        XCTAssertEqual(studio.entry?.song, prior)
        XCTAssertFalse(studio.dirty)
        XCTAssertTrue(studio.canRedo)
        studio.redo()
        XCTAssertEqual(studio.currentLayer?.plugin, rig.report.plugin)
        XCTAssertEqual(studio.entry?.song.sections, prior.sections)
        studio.undo()
        XCTAssertFalse(studio.drop([.init(.voice(.organ))], at: 2, replacing: "Removed"))
        XCTAssertFalse(studio.drop([.init(.voice(.organ))], at: 99))
        XCTAssertFalse(studio.dirty)
    }

    func testSampleOpensUnsavedAndUsesNoExplicitGuitarGain() async throws {
        let rig = try StudioRig(attached: false)
        defer { rig.close() }
        let studio = rig.workspace
        await studio.start()
        studio.tryAcousticSet()
        let draft = try XCTUnwrap(studio.draft)
        XCTAssertTrue(studio.dirty)
        XCTAssertEqual(studio.cue, 2)
        XCTAssertEqual(draft.guitar, GuitarSetup())
        XCTAssertEqual(draft.cueCount, 12)
        XCTAssertEqual(try draft.entries.first?.song.bloomSlots().count, 4)
        XCTAssertEqual(draft.entries.first?.song.level("Round bass", in: 2), 0.46)
        XCTAssertNil(draft.entries.first?.song.level("Round bass", in: 3))
        XCTAssertTrue(try rig.library.studioLibrary().songs.isEmpty)
        XCTAssertTrue(try rig.folder.packages().items.isEmpty)
    }

    func testCanReopenAnEmptyFolderAndSaveBeforePairing() async throws {
        let rig = try StudioRig(attached: false)
        defer { rig.close() }
        let userFolder = rig.dir.appending(path: "My shows")
        try FileManager.default.createDirectory(at: userFolder, withIntermediateDirectories: true)
        let first = try rig.workspace.storage.open(userFolder, isCloud: false, remember: false).location
        XCTAssertTrue(try first.read().setlists.isEmpty)
        let second = try rig.workspace.storage.open(userFolder, isCloud: false, remember: false).location
        let saved = try second.save(rig.show(), baseline: .init())
        let direct = try rig.workspace.storage.open(userFolder.appending(path: "Library"), isCloud: false, remember: false)
        XCTAssertEqual(try direct.location.read(), saved)
        XCTAssertEqual(try first.read(), saved)
        XCTAssertTrue(try rig.library.studioLibrary().setlists.isEmpty)
    }

    func testCatalogWithoutSharedDriveNeedsPairingAndUsesOnlyTheSelectedDevice() async throws {
        let rig = try StudioRig(attached: false)
        defer { rig.close() }
        let library = rig.workspace.sounds, full = rig.report, tablet = rig.tablet
        library.attach(nil, devices: [tablet])
        do {
            _ = try await library.details(full.summary, device: tablet.id)
            XCTFail("A summary must never silently become an empty catalog")
        } catch is LibraryError {}
        library.attach(nil, devices: [tablet], paired: [tablet.id]) { request in
            XCTAssertEqual(request.device, tablet.id)
            return try request.read(full, in: nil)
        }
        let read = try await library.details(full.summary, device: tablet.id)
        XCTAssertEqual(read, full)
        do {
            _ = try await library.details(full.summary, device: UUID())
            XCTFail("Do not browse an unpaired device")
        } catch is LibraryError {}
    }

    func testOldDateStaysLocalUntilACopyIsMadeForRehearsal() async throws {
        let rig = try StudioRig()
        defer { rig.close() }
        let studio = rig.workspace
        await studio.start()
        var old = try rig.show()
        old.date = "2000-01-01"
        studio.load(old)
        await studio.save()
        await studio.send(to: .iCloud(rig.folder.directory))
        XCTAssertNotNil(studio.deliveryProblem)
        XCTAssertTrue(try rig.folder.packages().items.isEmpty)
        var rehearsal = old.arrangement(named: "Rehearsal")
        rehearsal.date = nil
        studio.load(rehearsal)
        await studio.save()
        await studio.send(to: .iCloud(rig.folder.directory))
        XCTAssertNil(studio.deliveryProblem)
        XCTAssertEqual(try rig.folder.packages().items.first?.setlists.count, 2)
        XCTAssertEqual(try studio.library.open(old.id).date, "2000-01-01")
    }

    func testDestinationChangesCannotRedirectAConfirmedDelivery() async throws {
        let rig = try StudioRig()
        defer { rig.close() }
        try await rig.openShow()
        let studio = rig.workspace
        let reviewed = try XCTUnwrap(studio.tablet)
        studio.tablet = UUID()
        await studio.send(to: .nearby(reviewed))
        XCTAssertTrue(studio.deliveryProblem?.contains("iPad changed") == true)
        let stale = rig.dir.appending(path: "Previous folder")
        await studio.send(to: .iCloud(stale))
        XCTAssertTrue(studio.deliveryProblem?.contains("folder changed") == true)
        XCTAssertTrue(try rig.folder.packages().items.isEmpty)
        XCTAssertFalse(FileManager.default.fileExists(atPath: stale.path))
        XCTAssertFalse(studio.busy)
    }

    func testStudioToReceiptAndEditedVersion() async throws {
        let rig = try StudioRig()
        defer { rig.close() }
        let studio = rig.workspace
        await studio.start()
        XCTAssertNil(studio.draft)
        XCTAssertEqual(studio.device?.id, rig.tablet.id)
        XCTAssertFalse(studio.dirty)
        studio.load(try rig.show())
        let selection = try XCTUnwrap(studio.draft?.entries[2])
        studio.select(selection.id)
        studio.selectCue(2)
        studio.inspect("Warm pad")
        await studio.send(to: .iCloud(rig.folder.directory))
        XCTAssertTrue(try rig.folder.packages().items.isEmpty)
        await studio.save()
        XCTAssertNil(studio.problem)
        XCTAssertFalse(studio.dirty)
        XCTAssertFalse(studio.canUndo)
        XCTAssertEqual(studio.entry?.song.id, selection.song.id)
        XCTAssertEqual(studio.cue, 2)
        XCTAssertEqual(studio.currentLayer?.patch?.voice, .halo)
        XCTAssertEqual(studio.pane, .layer)
        XCTAssertTrue(try rig.folder.packages().items.isEmpty)
        await studio.send(to: .iCloud(rig.folder.directory))
        XCTAssertNil(studio.deliveryProblem)
        let package = try XCTUnwrap(try rig.folder.packages().items.first)
        let show = try XCTUnwrap(package.setlists.first)
        let draft = try XCTUnwrap(studio.draft)
        let rev = try show.revision(songs: package.songs)
        XCTAssertEqual(draft.id, show.id)
        XCTAssertEqual(draft.check(on: studio.device).delivery, .notReceived)
        var reply = rig.tablet
        reply.publishedAt = .now.addingTimeInterval(1)
        reply.receipts = [.init(setlistID: show.id, revision: rev, receivedAt: .now, sessionName: draft.name)]
        try rig.folder.publish(reply)
        await studio.refresh()
        let result = draft.check(on: studio.device)
        XCTAssertEqual(result.delivery, .upToDate)
        XCTAssertTrue(result.isReady, "\(result.problems), \(result.songs.flatMap(\.problems))")
        studio.update { $0.bpm = 88 }
        XCTAssertFalse(try XCTUnwrap(studio.draft).check(on: studio.device, unsaved: studio.dirty).isReady)
        await studio.save()
        XCTAssertEqual(studio.draft?.check(on: studio.device).delivery, .outdated)
    }

    func testReorderMixLayerAndUndoAreLocal() async throws {
        let rig = try StudioRig()
        defer { rig.close() }
        try await rig.openShow()
        let studio = rig.workspace
        let selected = studio.row
        studio.move([0], to: 4)
        XCTAssertEqual(selected, studio.row)
        XCTAssertEqual(studio.selectedIndex, 3)
        studio.moveCue(-1)
        XCTAssertEqual(studio.cue, 1)
        XCTAssertEqual(studio.entry?.song.sections?[1].name, "Chorus")
        studio.removeCue()
        XCTAssertEqual(studio.entry?.song.sections?.count, 4)
        studio.undo()
        studio.undo()
        XCTAssertEqual(studio.cue, 2)
        studio.duplicateCue()
        XCTAssertEqual(studio.cue, 3)
        XCTAssertEqual(studio.entry?.song.sections?[3].name, "Chorus copy")
        XCTAssertEqual(studio.entry?.song.sections?[3].fadeSeconds, 1.5)
        XCTAssertEqual(studio.entry?.song.level("Swelling steel", in: 3), 0.33)
        studio.undo()
        XCTAssertEqual(studio.cue, 2)
        studio.update("volume") { $0.song.setLevel(0.29, for: "Warm pad", in: 2) }
        studio.update("volume") { $0.song.setLevel(0.43, for: "Warm pad", in: 2) }
        studio.undo()
        XCTAssertEqual(studio.entry?.song.level("Warm pad", in: 2), 0.58)
        studio.undo()
        XCTAssertFalse(studio.dirty)
        XCTAssertEqual(studio.selectedIndex, 0)
        XCTAssertTrue(studio.drop([.init(.voice(.felt))], at: 2))
        XCTAssertEqual(studio.currentLayer?.patch?.voice, .felt)
        XCTAssertNil(studio.entry?.song.level("Felt keys", in: 0))
        XCTAssertEqual(studio.entry?.song.level("Felt keys", in: 2), 0.7)
        studio.undo()
        XCTAssertFalse(studio.dirty)
        studio.removeSong()
        XCTAssertNotEqual(selected, studio.row)
        studio.undo()
        XCTAssertEqual(selected, studio.row)
        XCTAssertFalse(studio.dirty)
        XCTAssertTrue(try rig.folder.packages().items.isEmpty)
    }

    func testOnlyUseInstrumentsFromCurrentTablet() async throws {
        let rig = try StudioRig()
        defer { rig.close() }
        try await rig.openShow()
        let (tablet, model) = (rig.tablet, rig.workspace)
        let scan = try await model.sounds.details(rig.report.summary, device: tablet.id)
        XCTAssertEqual(scan.presets.first?.number, 3)
        XCTAssertFalse(model.drop([.init(.instrument(tablet.id, GuitarSetup.bloomID))], at: 1))
        XCTAssertFalse(model.drop([.init(.instrument(UUID(), rig.report.plugin))], at: 1))
        XCTAssertFalse(model.drop([.init(.channel(tablet.id, tablet.channels[0].id))], at: 1))
        XCTAssertFalse(model.dirty)
        XCTAssertTrue(model.drop([.init(.channel(tablet.id, tablet.channels[1].id))], at: 1))
        XCTAssertEqual(model.currentLayer?.channel, "Soft keys")
        model.undo()
        XCTAssertTrue(model.drop([.init(.instrument(tablet.id, rig.report.plugin))], at: 1))
        XCTAssertEqual(model.currentLayer?.plugin, rig.report.plugin)
    }

    func testFolderGuardrailsAndNoWritesAfterConcurrentEdits() async throws {
        let rig = try StudioRig(attached: false)
        defer { rig.close() }
        try await rig.openShow()
        let studio = rig.workspace
        let old = try XCTUnwrap(studio.draft)
        XCTAssertThrowsError(try studio.storage.open(rig.folder.directory, isCloud: false, remember: false))
        XCTAssertThrowsError(try studio.storage.open(rig.library.directory, isCloud: true, remember: false))
        await studio.connect(rig.folder.directory, cloud: true, remember: false)
        XCTAssertEqual(studio.device?.id, rig.tablet.id)
        XCTAssertEqual(studio.draft, old)
        var changed = old.entries[0].song
        changed.title = "Different name"
        try rig.library.save(changed)
        await studio.checkLibrary()
        XCTAssertTrue(studio.libraryChanged)
        XCTAssertEqual(studio.draft, old)
        await studio.send(to: .iCloud(rig.folder.directory))
        XCTAssertNotNil(studio.deliveryProblem)
        XCTAssertTrue(try rig.folder.packages().items.isEmpty)
        studio.update { $0.song.title = "Keep this draft" }
        await studio.save()
        XCTAssertTrue(studio.dirty)
        XCTAssertNotNil(studio.problem)
        XCTAssertEqual(studio.entry?.song.title, "Keep this draft")
        let disk = try rig.library.studioLibrary()
        XCTAssertEqual(try disk.open(old.id).entries[0].song.title, "Different name")
        let copy = try XCTUnwrap(studio.draft).arrangement(named: "Rehearsal copy")
        studio.load(copy)
        await studio.save()
        XCTAssertNil(studio.problem)
        XCTAssertFalse(studio.libraryChanged)
        XCTAssertEqual(studio.entry?.song.title, "Keep this draft")
        studio.open(old.id)
        XCTAssertEqual(studio.entry?.song.title, "Different name")
    }
}
