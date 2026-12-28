import XCTest
import KeyframeKit
import SwiftUI
import AppKit

@MainActor
final class StudioWalkthroughTests: XCTestCase {
    /// Render native controls off screen. Do not activate the app or change the user's theme.
    private func screen<Content: View>(_ name: String, _ content: Content, _ width: CGFloat,
                                        _ height: CGFloat? = nil, check: ((NSView) async throws -> Void)? = nil) async throws {
        _ = NSApplication.shared
        let root = content.environment(\.accessibilityEnabled, true).frame(width: width, height: height)
        let view: AnyView
        if #available(macOS 15, *) { view = AnyView(root.allowsWindowActivationEvents()) }
        else { view = AnyView(root) }
        let host = NSHostingView(rootView: view)
        let size = NSSize(width: width, height: height ?? host.fittingSize.height)
        let rect = NSRect(origin: .zero, size: size)
        let window = NSWindow(contentRect: rect, styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        defer { window.close() }
        window.setContentSize(size)
        host.layoutSubtreeIfNeeded()
        try await Task.sleep(for: .milliseconds(200))
        host.layoutSubtreeIfNeeded()
        XCTAssertEqual(host.bounds.size, rect.size, name)
        try capture(name, host)
        if let check {
            // Give the test a local window number for mouse events. The window
            // stays off screen, transparent, behind other apps and never key.
            window.setFrameOrigin(NSPoint(x: -30000, y: -30000))
            window.alphaValue = 0
            window.orderBack(nil)
            try await Task.sleep(for: .milliseconds(150))
            window.displayIfNeeded()
            host.layoutSubtreeIfNeeded()
            XCTAssertGreaterThan(window.windowNumber, 0)
            try await check(host)
        }
    }

    private func capture(_ name: String, _ host: NSView) throws {
        let bitmap = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
        host.cacheDisplay(in: host.bounds, to: bitmap)
        let png = try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
        XCTAssertGreaterThan(png.count, 3500)
        let attachment = XCTAttachment(data: png, uniformTypeIdentifier: "public.png")
        attachment.name = "Studio-\(name)"
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    /// Find the fixed controls by identifier. AppKit does not include the SwiftUI
    /// buttons inside the offscreen scroll document, so tap those at the actual
    /// locations visible in the screenshots. This also catches layout shifts.
    private func control(_ identifier: String, in host: NSView) -> AnyObject? {
        func find(_ nodes: [Any], depth: Int) -> AnyObject? {
            guard depth < 12 else { return nil }
            for node in nodes {
                let item = node as AnyObject
                if item.accessibilityIdentifier?() == identifier { return item }
                if let children = item.accessibilityChildren?(), let match = find(children, depth: depth + 1) {
                    return match
                }
            }
            return nil
        }
        return find(host.accessibilityChildren() ?? [], depth: 0)
    }

    private func center(_ identifier: String, in host: NSView) throws -> CGPoint {
        let frame = try XCTUnwrap(control(identifier, in: host)?.accessibilityFrame?(), identifier)
        let local = try XCTUnwrap(host.window).convertFromScreen(frame)
        XCTAssertTrue(host.bounds.intersects(local), identifier)
        return CGPoint(x: local.midX, y: host.bounds.height - local.midY)
    }

    private func click(_ host: NSView, _ id: String) async throws {
        let point = try center(id, in: host)
        try await click(host, x: point.x, y: point.y)
    }

    /// Native events stay inside the offscreen test window. Points are measured
    /// from the top left in screen-independent units, as in the attachments.
    private func click(_ host: NSView, x: CGFloat, y: CGFloat) async throws {
        let window = try XCTUnwrap(host.window)
        let location = NSPoint(x: x, y: host.bounds.height - y)
        func event(_ type: NSEvent.EventType) throws -> NSEvent {
            try XCTUnwrap(NSEvent.mouseEvent(with: type, location: location, modifierFlags: [],
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                context: nil, eventNumber: 0, clickCount: 1, pressure: type == .leftMouseDown ? 1 : 0))
        }
        let down = try event(.leftMouseDown)
        NSApp.postEvent(try event(.leftMouseUp), atStart: true)
        // Dispatch to this test's own window. NSApplication can swallow the
        // first click of a background window while another test is closing.
        window.sendEvent(down)
        if let release = NSApp.nextEvent(matching: .leftMouseUp, until: nil, inMode: .default, dequeue: true) {
            if release.windowNumber == window.windowNumber { window.sendEvent(release) }
            else { NSApp.postEvent(release, atStart: true) }
        }
        try await Task.sleep(for: .milliseconds(120))
        host.layoutSubtreeIfNeeded()
    }

    func testEditorAndCueSelection() async throws {
        let rig = try StudioRig()
        defer { rig.close() }
        try await rig.openShow()
        let studio = rig.workspace, theme = rig.theme
        theme.isDarkMode = true
        try await screen("Order", StudioView(studio: studio, theme: theme).defaultAppStorage(rig.prefs), 1240, 750) { host in
            let fields = try XCTUnwrap(host.accessibilityChildren()).map { $0 as AnyObject }
            let save = try XCTUnwrap(fields.first { $0.accessibilityIdentifier?() == "studio.save" })
            XCTAssertEqual(save.accessibilityRole?(), .button)
            try await self.click(host, x: 103, y: 195)
            XCTAssertEqual(studio.selectedIndex, 1)
            try self.capture("Order-selected", host)
            try await self.click(host, x: 103, y: 136)
            XCTAssertEqual(studio.selectedIndex, 0)
            try await self.click(host, x: 550, y: 246)
            XCTAssertEqual(studio.cue, 1)
            XCTAssertFalse(studio.dirty)
        }
        studio.selectCue(2)
        studio.inspect("Analog pulse")
        try await screen("Patch", StudioView(studio: studio, theme: theme).defaultAppStorage(rig.prefs), 1040, 620)
        studio.browse(replacing: "Analog pulse")
        studio.bank = .units
        try await screen("Replace", StudioView(studio: studio, theme: theme).defaultAppStorage(rig.prefs), 1240, 750)
        studio.cancelReplacement()
        studio.bank = .voices
        theme.isDarkMode = false
        studio.pane = .guitar
        try await screen("Guitar", StudioView(studio: studio, theme: theme).defaultAppStorage(rig.prefs), 1040, 620)
        studio.pane = .sounds
        studio.update { $0.stageTitle = "A song with a long title and a second cue for the closing transition" }
        try await screen("Compact", StudioView(studio: studio, theme: theme).defaultAppStorage(rig.prefs), 1040, 620)
    }

    func testSwitchboardSharesEditsAndKeepsLocalLayout() async throws {
        let rig = try StudioRig(attached: false)
        defer { rig.close() }
        let studio = rig.workspace
        await studio.start()
        studio.tryAcousticSet()
        studio.stage.rebuild()
        rig.theme.isDarkMode = true
        let original = try XCTUnwrap(studio.draft)
        let row = studio.row
        let layer = try XCTUnwrap(studio.entry?.song.elements?.first?.name)
        let view = StudioView(studio: studio, theme: rig.theme).defaultAppStorage(rig.prefs)
        try await screen("Board", view, 1240, 790) { host in
            try await self.click(host, x: 550, y: 246)
            XCTAssertEqual(studio.cue, 1)
            XCTAssertFalse(studio.canUndo)
            // Move the same fader twice in quick succession. It undoes as one edit.
            try await self.click(host, x: 740, y: 416)
            let quieter = try XCTUnwrap(studio.entry?.song.level(layer, in: 1))
            XCTAssertEqual(quieter, 0.27, accuracy: 0.05)
            try await self.click(host, x: 920, y: 416)
            let louder = try XCTUnwrap(studio.entry?.song.level(layer, in: 1))
            XCTAssertGreaterThan(louder, quieter)
            studio.undo()
            XCTAssertEqual(studio.draft, original)
            XCTAssertFalse(studio.canUndo)
            try await self.click(host, x: 306, y: 416)
            XCTAssertNotEqual(studio.draft, original)
            let edited = studio.draft
            try await self.click(host, "setup.runSheet")
            try self.capture("Run-sheet", host)
            try await self.click(host, "setup.grid")
            XCTAssertEqual(rig.prefs.string(forKey: SetupLayout.preference), "grid")
            try self.capture("Grid", host)
            XCTAssertEqual(studio.cue, 1)
            XCTAssertEqual(studio.row, row)
            XCTAssertEqual(studio.draft, edited)
            XCTAssertFalse(studio.stage.listening)
            studio.undo()
            XCTAssertEqual(studio.draft, original)
            XCTAssertTrue(studio.canRedo)
            try await self.click(host, "setup.board")
            try await self.click(host, x: 403, y: 416)
            XCTAssertTrue(studio.inspectorVisible)
            XCTAssertEqual(studio.layer, layer)
            try await self.click(host, "studio.closeInspector")
            XCTAssertFalse(studio.inspectorVisible)
            XCTAssertEqual(studio.cue, 1)
            XCTAssertEqual(studio.draft, original)
            XCTAssertTrue(studio.canRedo)
        }
        for layout in SetupLayout.allCases {
            rig.prefs.set(layout.rawValue, forKey: SetupLayout.preference)
            try await screen("Small-" + layout.rawValue, view, 1040, 620) { host in
                guard layout == .board else { return }
                let lastLayer = try XCTUnwrap(studio.entry?.song.elements?.last?.name)
                // The fourth layer should open directly above the transport.
                try await self.click(host, x: 403, y: 504)
                XCTAssertEqual(studio.layer, lastLayer)
                XCTAssertTrue(studio.inspectorVisible)
                try self.capture("Small-last-layer", host)
                try await self.click(host, x: 387, y: 371)
                XCTAssertEqual(studio.layer, layer)
                try await self.click(host, x: 387, y: 504)
                XCTAssertEqual(studio.layer, lastLayer)
                try await self.click(host, "studio.closeInspector")
                XCTAssertEqual(studio.draft, original)
            }
        }
    }

    func testRunSheetToGridEditsOnlyTheChosenPart() async throws {
        let rig = try StudioRig(attached: false)
        defer { rig.close() }
        let studio = rig.workspace
        await studio.start()
        studio.tryAcousticSet()
        studio.stage.rebuild()
        let original = try XCTUnwrap(studio.draft)
        let layer = try XCTUnwrap(original.entries[1].song.elements?.first?.name)
        let view = StudioView(studio: studio, theme: rig.theme).defaultAppStorage(rig.prefs)
        try await screen("Across-views", view, 1240, 790) { host in
            try await self.click(host, "setup.runSheet")
            try await self.click(host, x: 821, y: 270) // Second song, Chorus
            XCTAssertEqual(studio.row, original.entries[1].id)
            XCTAssertEqual(studio.cue, 2)
            try await self.click(host, "setup.grid")
            let existing = Set(NSApp.windows.map(ObjectIdentifier.init))
            try await self.click(host, x: 770, y: 288) // Warm pad, Verse
            XCTAssertEqual(studio.cue, 1)
            XCTAssertEqual(studio.draft, original)
            // Popovers are separate inactive windows in this offscreen host.
            // The slider's native action edits the same binding as its drag gesture.
            let editorID = "studio.gain." + layer
            let deadline = Date().addingTimeInterval(3)
            var panel: NSView?
            repeat {
                try await Task.sleep(for: .milliseconds(40))
                panel = NSApp.windows.lazy.filter { $0.isVisible && !existing.contains(ObjectIdentifier($0)) }
                    .compactMap(\.contentView).first { self.control(editorID, in: $0) != nil }
            } while panel == nil && Date() < deadline
            let editor = try XCTUnwrap(panel)
            let slider = try XCTUnwrap(self.control(editorID, in: editor))
            XCTAssertEqual(slider.accessibilityRole?(), .slider)
            XCTAssertEqual(slider.accessibilityValueDescription?(), "32%")
            XCTAssertEqual(slider.accessibilityPerformIncrement?(), true)
            // AppKit delivers the accessibility action on the next run loop.
            let applied = Date().addingTimeInterval(2)
            while studio.draft == original && Date() < applied {
                try await Task.sleep(for: .milliseconds(15))
            }
            let changed = try XCTUnwrap(studio.entry?.song.level(layer, in: 1))
            XCTAssertEqual(changed, 0.33, accuracy: 0.0001)
            var expected = original
            expected.entries[1].song.setLevel(changed, for: layer, in: 1)
            XCTAssertEqual(studio.draft, expected)
            try await self.click(host, "setup.board")
            XCTAssertEqual(rig.prefs.string(forKey: SetupLayout.preference), "board")
            XCTAssertEqual(studio.row, original.entries[1].id)
            XCTAssertEqual(studio.cue, 1)
            XCTAssertEqual(studio.draft, expected)
            studio.undo()
            XCTAssertEqual(studio.draft, original)
            XCTAssertFalse(studio.canUndo)
        }
    }

    func testGettingStartedAndAcousticExample() async throws {
        let rig = try StudioRig(attached: false)
        defer { rig.close() }
        let studio = rig.workspace, theme = rig.theme
        theme.isDarkMode = false
        await studio.start()
        try await screen("Welcome", StudioView(studio: studio, theme: theme).defaultAppStorage(rig.prefs), 1040, 620)
        let colors = theme.colors
        try await screen("New", StudioSetDetails(studio: studio, colors: colors, mode: .newSet), 520)
        studio.load(StudioDraft(name: "Friday"))
        try await screen("Empty", StudioView(studio: studio, theme: theme).defaultAppStorage(rig.prefs), 1040, 620)
        studio.load(nil)
        studio.tryAcousticSet()
        XCTAssertEqual(studio.draft?.cueCount, 12)
        try await screen("Example", StudioView(studio: studio, theme: theme).defaultAppStorage(rig.prefs), 1240, 750)
    }

    func testDetailsPresetsAndDelivery() async throws {
        let rig = try StudioRig()
        defer { rig.close() }
        try await rig.openShow()
        let studio = rig.workspace
        rig.theme.isDarkMode = true
        let colors = rig.theme.colors
        let entry = try XCTUnwrap(studio.entry)
        try await screen("Arrangement", StudioSetDetails(studio: studio, colors: colors, mode: .copySet).macAppearance(colors), 520)
        try await screen("Song", StudioSongDetails(studio: studio, colors: colors, entry: entry).macAppearance(colors), 520)
        try await screen("Cue", StudioCueDetails(studio: studio, colors: colors, song: entry.song, index: 2).macAppearance(colors), 520)
        try await screen("Library", StudioLibraryPicker(studio: studio, colors: colors).macAppearance(colors), 544, 452)
        try await screen("Presets", StudioSoundSheet(studio: studio, colors: colors, pluginID: rig.report.plugin, replacing: nil).macAppearance(colors), 700, 560) { host in
            // Select the first preset, edit its Attack slider and add to the selected cue.
            try await self.click(host, x: 621, y: 244)
            try await self.click(host, x: 360, y: 409)
            try await self.click(host, x: 633, y: 525)
            XCTAssertEqual(studio.currentLayer?.patch?.number, 3)
            XCTAssertEqual(studio.currentLayer?.patch?.parameters?.first?.path, "env.a")
            XCTAssertGreaterThan(studio.currentLayer?.patch?.parameters?.first?.value ?? 0, 0.5)
            XCTAssertEqual(studio.entry?.song.level("First light", in: 2), 0.7)
            studio.undo()
        }
        try await screen("Delivery", StudioDelivery(studio: studio, colors: colors).macAppearance(colors), 772, 557)
    }
}

extension StudioWalkthroughTests {
    /// Freeze output preparation to capture exactly the same cold start at
    /// both widths, independent of local device and plug-in load times.
    func testRehearsalControlsStayPutAcrossSlowLoads() async throws {
        for width in [1040, 1440] {
            let rig = try StudioRig()
            defer { rig.close() }
            let sink = TestStageOutput()
            let stage = StudioStage(defaults: rig.prefs, output: sink) { stem, _ in
                Data(repeating: 1, count: stem.phrase.frames * 4)
            }
            let studio = StudioWorkspace(storage: rig.workspace.storage, defaults: rig.prefs, stage: stage)
            _ = try rig.library.saveStudio(rig.show(), comparedTo: .init())
            await studio.start()
            studio.selectCue(2)
            studio.inspect("Analog pulse")
            stage.rebuild()
            rig.theme.isDarkMode = true
            try await screen("Cold-\(width)", StudioView(studio: studio, theme: rig.theme).defaultAppStorage(rig.prefs),
                             CGFloat(width), width == 1040 ? 620 : 820) { host in
                for mode in ["studio", "stage"] {
                    if mode == "stage" { stage.enter() }
                    let point = mode == "studio"
                        ? CGPoint(x: width == 1040 ? 708 : 1034, y: width == 1040 ? 377 : 416)
                        : CGPoint(x: 286, y: 337)
                    let name = "Targets-\(mode)-\(width)"
                    @MainActor func record(_ index: Int) async throws {
                        if index == 2 || index == 3 {
                            let limit = Date().addingTimeInterval(12)
                            while !stage.ready && stage.listening && Date() < limit {
                                try await Task.sleep(for: .milliseconds(20))
                            }
                        }
                        try await Task.sleep(for: .milliseconds(210))
                        host.layoutSubtreeIfNeeded()
                        try self.capture("\(name)-\(index)", host)
                    }
                    try await record(0)
                    let gate = StageOpening<Void>()
                    sink.opening = gate
                    stage.toggleSolo("Warm pad")
                    let deadline = Date().addingTimeInterval(12)
                    while !gate.pending, Date() < deadline { try await Task.sleep(for: .milliseconds(20)) }
                    try await record(1)
                    XCTAssertTrue(gate.finish(.success(())))
                    try await record(2)
                    XCTAssertTrue(stage.ready)
                    try await self.click(host, x: point.x, y: point.y)
                    XCTAssertNil(stage.solo, "Clicking Solo again should return to the mix")
                    try await record(3)
                    XCTAssertTrue(stage.ready)
                    stage.stop()
                    try await record(4)
                    try await self.click(host, x: point.x, y: point.y)
                    XCTAssertEqual(stage.solo, "Warm pad", "The same point must still select Warm pad after Stop")
                    stage.stop()
                }
            }
            stage.close()
        }
    }

    func testListenAndSoloAcrossTheEditorStageBoundary() async throws {
        let rig = try StudioRig()
        defer { rig.close() }
        let sink = TestStageOutput()
        let stage = StudioStage(defaults: rig.prefs, output: sink)
        let studio = StudioWorkspace(storage: rig.workspace.storage, defaults: rig.prefs, stage: stage)
        _ = try rig.library.saveStudio(rig.show(), comparedTo: .init())
        await studio.start()
        studio.selectCue(2)
        stage.rebuild()
        let original = try XCTUnwrap(studio.draft)
        rig.theme.isDarkMode = true
        func expectTracks(_ count: Int) async throws {
            let deadline = Date().addingTimeInterval(24)
            while stage.listening && !stage.ready && Date() < deadline {
                try await Task.sleep(for: .milliseconds(30))
            }
            XCTAssertTrue(stage.ready, stage.message ?? "Audio never became ready")
            XCTAssertFalse(sink.silent)
            XCTAssertEqual(sink.played.last?.count, count)
        }
        try await screen("Listen", StudioView(studio: studio, theme: rig.theme).defaultAppStorage(rig.prefs), 1040, 620) { host in
            try await self.click(host, x: 970, y: 134) // Listen
            try await expectTracks(4)
            for tab in ["setup.grid", "setup.runSheet", "setup.board"] {
                try await self.click(host, tab)
                XCTAssertTrue(stage.listening)
                XCTAssertFalse(sink.silent)
                XCTAssertEqual(sink.played.count, 1, "Switching layouts must not restart Listen")
            }
            try await self.click(host, "studio.stage") // Stage
            XCTAssertTrue(stage.presented)
            XCTAssertTrue(stage.listening)
            XCTAssertEqual(sink.played.count, 1)
            try await self.click(host, x: 286, y: 337) // Warm pad
            try await expectTracks(1)
            XCTAssertEqual(stage.solo, "Warm pad")
            try await self.click(host, x: 55, y: 28) // Studio
            XCTAssertFalse(stage.presented)
            XCTAssertTrue(sink.silent)
            XCTAssertFalse(stage.listening)
            try await self.click(host, x: 1001, y: 377) // Solo in the editor
            try await expectTracks(1)
            XCTAssertEqual(stage.solo, "Warm pad")
            try await self.click(host, x: 970, y: 134) // Stop
            XCTAssertTrue(sink.silent)
            XCTAssertNil(stage.solo)
            XCTAssertFalse(studio.dirty)
            XCTAssertEqual(studio.draft, original)
            XCTAssertFalse(studio.canUndo)
        }
        let current = try XCTUnwrap(stage.current)
        try await screen("Compare", StageMapping(studio: studio, colors: rig.theme.colors, cue: current,
            layer: current.layers[0]).macAppearance(rig.theme.colors), 510)
        stage.close()
    }

    func testStageAndMacSoundAtMinimumWindowSize() async throws {
        let rig = try StudioRig()
        defer { rig.close() }
        let out = TestStageOutput()
        let stage = StudioStage(defaults: rig.prefs, output: out)
        let studio = StudioWorkspace(storage: rig.workspace.storage, defaults: rig.prefs, stage: stage)
        let draft = try rig.show()
        studio.load(draft, saved: true)
        studio.selectCue(2)
        stage.enter()
        rig.theme.isDarkMode = true
        try await screen("Stage", StageView(studio: studio, colors: rig.theme.colors).macAppearance(rig.theme.colors), 1240, 750) { host in
            for (x, expected) in [(1166.0, 3), (1098.0, 2), (1166.0, 3)] {
                try await self.click(host, x: x, y: 718)
                let deadline = Date().addingTimeInterval(3)
                while studio.cue != expected, Date() < deadline { try await Task.sleep(for: .milliseconds(20)) }
                XCTAssertEqual(studio.cue, expected)
            }
            XCTAssertFalse(studio.dirty)
        }
        stage.select(stage.cues[2])
        let cue = try XCTUnwrap(stage.current)
        let layer = try XCTUnwrap(cue.layers.first)
        try await screen("Listen-output", RehearsalOutputList(stage: stage, colors: rig.theme.colors, available: {
            [.init(id: "internal", name: "Mac speakers"), .init(id: "usb", name: "USB headphones")]
        }).macAppearance(rig.theme.colors), 315) { host in
            try await self.click(host, x: 88, y: 150)
            XCTAssertEqual(stage.rehearsalOutput?.id, "usb")
            XCTAssertFalse(studio.dirty)
        }
        try await screen("Live-setup", StageSetup(studio: studio, colors: rig.theme.colors).macAppearance(rig.theme.colors), 530)
        try await screen("Prepare", PrepareStage(stage: stage, colors: rig.theme.colors).macAppearance(rig.theme.colors), 514)
        try await screen("Mac-sounds", StageMapping(studio: studio, colors: rig.theme.colors, cue: cue, layer: layer)
            .macAppearance(rig.theme.colors), 510)
        stage.listen(only: layer.id)
        let deadline = Date().addingTimeInterval(10)
        while !stage.ready && Date() < deadline { try await Task.sleep(for: .milliseconds(30)) }
        XCTAssertTrue(stage.ready)
        rig.theme.isDarkMode = false
        try await screen("Solo", StageView(studio: studio, colors: rig.theme.colors).macAppearance(rig.theme.colors), 1040, 620) { host in
            try await self.click(host, x: 974, y: 26)
            XCTAssertTrue(out.silent)
            XCTAssertFalse(stage.listening)
            XCTAssertFalse(studio.dirty)
        }
        stage.leave()
    }
}
