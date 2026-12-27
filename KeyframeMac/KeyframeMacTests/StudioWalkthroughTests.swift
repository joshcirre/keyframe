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
        let bitmap = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
        host.cacheDisplay(in: host.bounds, to: bitmap)
        let png = try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
        XCTAssertGreaterThan(png.count, 3500)
        let attachment = XCTAttachment(data: png, uniformTypeIdentifier: "public.png")
        attachment.name = "Studio-\(name)"
        attachment.lifetime = .keepAlways
        add(attachment)
        if let check {
            // Give the test a local window number for mouse events. The window
            // stays off screen, transparent, behind other apps and never key.
            window.setFrameOrigin(NSPoint(x: -30000, y: -30000))
            window.alphaValue = 0
            window.orderBack(nil)
            try await Task.sleep(for: .milliseconds(150))
            try await check(host)
        }
    }

    /// Native events stay inside the offscreen test window. Points are measured
    /// from the top left in screen-independent units, as in the attachments.
    private func click(_ host: NSView, x: CGFloat, y: CGFloat) async throws {
        let window = try XCTUnwrap(host.window)
        let location = NSPoint(x: x, y: host.bounds.height - y)
        func event(_ type: NSEvent.EventType) throws -> NSEvent {
            try XCTUnwrap(NSEvent.mouseEvent(with: type, location: location, modifierFlags: [],
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                context: nil, eventNumber: 0, clickCount: 1, pressure: 1))
        }
        let down = try event(.leftMouseDown)
        NSApp.postEvent(try event(.leftMouseUp), atStart: true)
        NSApp.sendEvent(down)
        if let release = NSApp.nextEvent(matching: .leftMouseUp, until: nil, inMode: .default, dequeue: true) {
            NSApp.sendEvent(release)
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
        try await screen("Order", StudioView(studio: studio, theme: theme), 1240, 750) { host in
            let fields = try XCTUnwrap(host.accessibilityChildren()).map { $0 as AnyObject }
            let save = try XCTUnwrap(fields.first { $0.accessibilityIdentifier?() == "studio.save" })
            XCTAssertEqual(save.accessibilityRole?(), .button)
            try await self.click(host, x: 480, y: 270)
            XCTAssertEqual(studio.cue, 1)
            XCTAssertFalse(studio.dirty)
        }
        studio.selectCue(2)
        studio.inspect("Analog pulse")
        try await screen("Patch", StudioView(studio: studio, theme: theme), 1040, 620)
        studio.browse(replacing: "Analog pulse")
        studio.bank = .units
        try await screen("Replace", StudioView(studio: studio, theme: theme), 1240, 750)
        studio.cancelReplacement()
        studio.bank = .voices
        theme.isDarkMode = false
        studio.pane = .guitar
        try await screen("Guitar", StudioView(studio: studio, theme: theme), 1040, 620)
        studio.pane = .sounds
        studio.update { $0.stageTitle = "A song with a long title and a second cue for the closing transition" }
        try await screen("Compact", StudioView(studio: studio, theme: theme), 1040, 620)
    }

    func testGettingStartedAndAcousticExample() async throws {
        let rig = try StudioRig(attached: false)
        defer { rig.close() }
        let studio = rig.workspace, theme = rig.theme
        theme.isDarkMode = false
        await studio.start()
        try await screen("Welcome", StudioView(studio: studio, theme: theme), 1040, 620)
        let colors = theme.colors
        try await screen("New", StudioSetDetails(studio: studio, colors: colors, mode: .newSet), 520)
        studio.load(StudioDraft(name: "Friday"))
        try await screen("Empty", StudioView(studio: studio, theme: theme), 1040, 620)
        studio.load(nil)
        studio.tryAcousticSet()
        XCTAssertEqual(studio.draft?.cueCount, 12)
        try await screen("Example", StudioView(studio: studio, theme: theme), 1240, 750)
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
