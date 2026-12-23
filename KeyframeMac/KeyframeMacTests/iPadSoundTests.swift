import XCTest
import SwiftUI
import AppKit
import KeyframeKit

@MainActor
final class IPadSoundTests: XCTestCase {
    func testOpenCatalogCopyDraftAndForgetWithoutChangingTheReport() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        let suite = "Keyframe-Tests-\(UUID())"
        let prefs = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer {
            try? FileManager.default.removeItem(at: root)
            prefs.removePersistentDomain(forName: suite)
        }
        let folder = CloudFolder(directory: root)
        let plugin = DeviceInventory.Plugin(id: "aumu/Dawn/Test", name: "Dawn", manufacturer: "Test", kind: .instrument)
        let preset = PluginSounds.Preset(name: "Light", number: 17)
        let parameter = PluginSounds.Parameter(path: "env.a", name: "Attack", address: "18", min: 0, max: 2,
                                               value: 0.2, unit: "s", choices: nil, writable: true)
        let report = PluginSounds(plugin: plugin.id, version: "1.0.0", presets: [preset], parameters: [parameter])
        var tablet = DeviceInventory(id: UUID(), name: "Test", publishedAt: .now, plugins: [plugin], channels: [])
        tablet.sounds = [report.summary]
        try folder.saveSounds(report, device: tablet.id)
        try folder.publish(tablet)
        let catalog = IPadSoundLibrary(defaults: prefs)
        await catalog.read(root)
        XCTAssertNil(catalog.message)
        XCTAssertEqual(catalog.devices.first?.id, tablet.id)
        let scan = try await catalog.details(report.summary, device: tablet.id)
        XCTAssertEqual(scan.presets, [preset])
        var draft = IPadPatchDraft(preset: preset, edits: ["env.a": 1.2])
        let text = try draft.element(for: plugin, report: scan)
        let value = try JSONDecoder().decode(KeyframeKit.Element.self, from: Data(text.utf8))
        XCTAssertEqual(value.plugin, plugin.id)
        XCTAssertEqual(value.patch?.number, 17)
        XCTAssertEqual(value.patch?.parameters?.first?.value, 1.2)
        XCTAssertNil(value.channel)
        draft.edits["env.a"] = 3
        XCTAssertThrowsError(try draft.element(for: plugin, report: scan))
        await catalog.read(root.appending(path: "Missing"))
        XCTAssertNotNil(catalog.message)
        XCTAssertEqual(catalog.devices.count, 1)
        catalog.forget()
        XCTAssertNil(catalog.folder)
        XCTAssertTrue(catalog.devices.isEmpty)
        XCTAssertEqual(try folder.loadSounds(report.summary, device: tablet.id).parameters, [parameter])
    }
}

extension IPadSoundTests {
    func testBrowserAtMinimumWindowSize() async throws {
        _ = NSApplication.shared
        let folder = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let library = IPadSoundLibrary()
        let unit = DeviceInventory.Plugin(id: SoundPatch.samplerID, name: "AUSampler", manufacturer: "Apple", kind: .instrument)
        let effect = DeviceInventory.Plugin(id: GuitarSetup.bloomID, name: "Bloom", manufacturer: "Bloom", kind: .effect)
        let report = PluginSounds(plugin: unit.id, version: "1.0", parameters: [
            .init(path: "master.gain", name: "Output", address: "12", min: -80, max: 12, value: 0, unit: "dB", choices: nil, writable: true)
        ])
        var tablet = DeviceInventory(id: UUID(), name: "Stage iPad", publishedAt: .now, plugins: [unit, effect], channels: [])
        tablet.sounds = [report]
        try CloudFolder(directory: folder).publish(tablet)
        await library.read(folder)
        XCTAssertEqual(library.devices.count, 1)
        let view = IPadSoundsView(library: library).frame(width: 780, height: 510)
        let host = NSHostingView(rootView: view)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 780, height: 510), styleMask: [.borderless],
                              backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        defer { window.close() }
        host.layoutSubtreeIfNeeded()
        try await Task.sleep(for: .milliseconds(240))
        host.layoutSubtreeIfNeeded()
        let bitmap = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
        host.cacheDisplay(in: host.bounds, to: bitmap)
        let png = try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
        XCTAssertGreaterThan(png.count, 3000)
        let attachment = XCTAttachment(data: png, uniformTypeIdentifier: "public.png")
        attachment.name = "iPad-sound-browser"
        attachment.lifetime = .keepAlways
        add(attachment)
    }
}
