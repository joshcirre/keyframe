import AppKit
import AVFoundation
import CoreMIDI
import Network
import SwiftUI
import XCTest

/// Runs real SwiftUI views in an unordered window, with a temporary show, an
/// offline audio graph and no MIDI devices. Never launches the user's app.
final class MacWalkthroughTests: MacEngineTestCase {
    private lazy var store = makeStore()
    private let discovery = KeyframeDiscovery(advertise: false)
    private lazy var midi = MacMIDIEngine(defaults: defaults, connectsHardware: false)

    private let plugins: MacPluginManager = {
        func plugin(_ name: String, _ id: OSType, type: OSType = kAudioUnitType_Effect) -> MacPluginInfo {
            MacPluginInfo(name: name, manufacturerName: "Keyframe Test",
                audioComponentDescription: TestAudioUnit.description(id, type: type),
                hasCustomView: false, isSandboxSafe: id != 4)
        }
        return MacPluginManager(
            instruments: [plugin("Stage keys", 1, type: kAudioUnitType_MusicDevice),
                          plugin("Pipes", 4, type: kAudioUnitType_MusicDevice)],
            effects: [plugin("Tape delay", 2), plugin("Hall", 3), plugin("Chorus", 5),
                      plugin("Twin delays", 6), plugin("Twin delays", 6, type: kAudioUnitType_MusicEffect)]
        )
    }()

    func testLightAndDarkTextContrast() {
        // Color.Resolved exposes linear (already decoded) sRGB components.
        func luminance(_ color: Color) -> Float {
            let c = color.resolve(in: EnvironmentValues())
            XCTAssertEqual(c.opacity, 1)
            return 0.2126 * c.linearRed + 0.7152 * c.linearGreen + 0.0722 * c.linearBlue
        }
        func check(_ ink: Color, on surface: Color, line: UInt = #line) {
            let a = luminance(ink), b = luminance(surface)
            let ratio = (max(a, b) + 0.05) / (min(a, b) + 0.05)
            XCTAssertGreaterThanOrEqual(ratio, 4.5, "\(ink) on \(surface)", line: line)
        }

        for dark in [true, false] {
            let theme = ThemeColors(isDarkMode: dark)
            for surface in [theme.windowBackground, theme.sectionBackground, theme.controlBackground, theme.field] {
                for ink in [theme.primaryText, theme.secondaryText, theme.accentInk,
                            theme.success, theme.warning, theme.error] {
                    check(ink, on: surface)
                }
            }
            check(theme.accentText, on: theme.accent)
        }
        let stage = ThemeColors(isDarkMode: true)
        check(stage.alarmText, on: stage.alarm)
    }

    private func prepareShow() {
        midi.setSessionStore(store)
        midi.currentBPM = 84
        midi.currentRootNote = NoteName.db.midiValue
        let instruments = ["Grand piano", "Warm pad", "Hammond", "Strings", "Bass", "Lead"]
        let channels = instruments.enumerated().map { index, name in
            MacChannelConfiguration(
                name: name, instrument: TestAudioUnit.instrument("Stage keys"),
                effects: index == 0 ? [TestAudioUnit.plugin("Tape delay", 2), TestAudioUnit.plugin("Hall", 3)] : [],
                volume: [0.8, 0.45, 0.62, 0.34, 0.7, 0.56][index], pan: index == 1 ? -0.4 : 0,
                isMuted: index == 3, midiChannel: 1, midiSourceName: index == 0 ? "Studio keyboard" : nil
            )
        }
        restore(channels)
        let states = channels.map { MacChannelState(channelId: $0.id, volume: $0.volume, pan: $0.pan, isMuted: $0.isMuted) }
        let names = ["First light", "River", "Coastline", "Sunday morning", "Westbound", "Home"]
        let notes: [NoteName] = [.db, .a, .bb, .g, .e, .c]
        let songs = names.enumerated().map { index, name in
            MacSong(name: name, bpm: Double(84 + 6 * index), rootNote: notes[index], scale: index == 1 ? .minor : .major,
                    sections: ["Intro", "Verse 1", "Chorus", "Bridge"].enumerated().map {
                        SongSection(name: $0.element, channelStates: states, order: $0.offset)
                    }, order: index)
        }
        let presets = songs.map { MacPreset(name: $0.name, rootNote: $0.rootNote, scale: $0.scale, bpm: $0.bpm, channelStates: states) }
        var set = Setlist(name: "Sunday morning")
        set.entries = presets.map { SetlistEntry(presetId: $0.id) }
        set.entries[0].notes = "Piano alone for the first four bars."
        set.entries[2].pauseAfter = true
        store.currentSession = MacSession(name: "Sunday morning", channels: channels, presets: presets, songs: songs,
                                          setlists: [set, Setlist(name: "Rehearsal")], activeSetlistId: set.id)
        store.currentSongId = songs[0].id
        store.currentSectionIndex = 1
        drainMainQueue()
    }

    @MainActor
    @discardableResult
    private func render<Content: View>(_ name: String, _ content: Content, _ width: CGFloat, _ height: CGFloat,
                                       captureInitial: Bool = true) throws -> NSWindow {
        _ = NSApplication.shared
        let root = content
            .environmentObject(audioEngine!)
            .environmentObject(midi)
            .environmentObject(store)
            .environmentObject(discovery)
            .environmentObject(plugins)
            .frame(width: width, height: height)
            .background(Color(nsColor: .windowBackgroundColor))
        let host = NSHostingView(rootView: root)
        let rect = NSRect(x: 0, y: 0, width: width, height: height)
        // Prefer the same native scale across runs even when a different
        // display has the menu bar. The window remains unordered.
        let screen = NSScreen.screens.max { $0.backingScaleFactor < $1.backingScaleFactor }
        let window = NSWindow(contentRect: rect, styleMask: [.borderless], backing: .buffered,
                              defer: false, screen: screen)
        if let screen {
            window.setFrameOrigin(NSPoint(x: screen.frame.minX + 30, y: screen.frame.minY + 30))
        }
        window.isReleasedWhenClosed = false
        window.contentView = host
        // AppKit can retain unordered windows across test cases. Disconnect
        // each host so the next change to the shared theme only redraws the
        // windows that the current walkthrough is exercising.
        addTeardownBlock { [weak window] in
            await MainActor.run { [weak window] in
                window?.contentView = nil
                window?.close()
            }
        }
        window.setContentSize(rect.size)
        host.layoutSubtreeIfNeeded()
        settleLayout(window, for: 0.10)
        XCTAssertEqual(host.bounds.size, rect.size, name)
        if captureInitial { try capture(window, as: name) }
        return window
    }

    /// Let AppKit commit the SwiftUI transaction, then force layout before
    /// checking actual pixels and controls. A timer fulfilled on the same
    /// main queue can expire inside a long repaint during a debug test.
    @MainActor
    private func settleLayout(_ window: NSWindow, for seconds: TimeInterval = 0.08) {
        RunLoop.main.run(until: Date(timeIntervalSinceNow: seconds))
        window.contentView?.layoutSubtreeIfNeeded()
    }

    @MainActor
    private func bitmap(_ window: NSWindow) throws -> NSBitmapImageRep {
        let host = try XCTUnwrap(window.contentView)
        host.layoutSubtreeIfNeeded()
        let rect = host.bounds
        let rep = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: rect))
        host.cacheDisplay(in: rect, to: rep)
        return rep
    }

    @MainActor
    @discardableResult
    private func capture(_ window: NSWindow, as name: String) throws -> NSBitmapImageRep {
        let rep = try bitmap(window)
        let png = try XCTUnwrap(rep.representation(using: .png, properties: [:]))
        XCTAssertGreaterThan(png.count, 3000, name)
        let attachment = XCTAttachment(data: png, uniformTypeIdentifier: "public.png")
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
        return rep
    }

    @MainActor
    func testWorkspace() throws {
        _ = NSApplication.shared
        try render("mac-empty", MixerView(), 800, 500)
        prepareShow()
        try render("mac-mixer", MixerView(), 1200, 700)
        try render("mac-small", MixerView(), 800, 500)
        try render("mac-channel", ChannelDetailView(channel: audioEngine.channelStrips[0],
                   config: .constant(store.currentSession.channels[0]), colors: ThemeProvider.shared.colors), 380, 700)
        try render("mac-settings", SettingsView(), 730, 600)
    }

    @MainActor
    private func click(_ window: NSWindow, x: CGFloat, y: CGFloat) throws {
        let location = NSPoint(x: x, y: y)
        func event(_ type: NSEvent.EventType) throws -> NSEvent {
            try XCTUnwrap(NSEvent.mouseEvent(with: type, location: location, modifierFlags: [],
                             timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                             context: nil, eventNumber: 0, clickCount: 1, pressure: 1))
        }
        let down = try event(.leftMouseDown)
        let up = try event(.leftMouseUp)
        NSApp.postEvent(up, atStart: true)
        NSApp.sendEvent(down)
        if let release = NSApp.nextEvent(matching: .leftMouseUp, until: nil, inMode: .default, dequeue: true) {
            NSApp.sendEvent(release)
        }
        settleLayout(window)
    }

    @MainActor
    private func drag(_ window: NSWindow, x: CGFloat, from start: CGFloat, to end: CGFloat) throws {
        func event(_ type: NSEvent.EventType, at y: CGFloat) throws -> NSEvent {
            try XCTUnwrap(NSEvent.mouseEvent(with: type, location: NSPoint(x: x, y: y), modifierFlags: [],
                             timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                             context: nil, eventNumber: 0, clickCount: 1, pressure: 1))
        }
        // AppKit may synchronously consume the drag inside mouseDown.
        let down = try event(.leftMouseDown, at: start)
        let move = try event(.leftMouseDragged, at: end)
        let up = try event(.leftMouseUp, at: end)
        NSApp.postEvent(up, atStart: true)
        NSApp.postEvent(move, atStart: true)
        NSApp.sendEvent(down)
        for kind: NSEvent.EventTypeMask in [.leftMouseDragged, .leftMouseUp] {
            if let pending = NSApp.nextEvent(matching: kind, until: nil, inMode: .default, dequeue: true) {
                NSApp.sendEvent(pending)
            }
        }
        drainMainQueue(for: 0.08)
    }

    @MainActor
    private func enableLocalClicks(_ window: NSWindow) {
        // AppKit requires a window number eligible for local events. Keep
        // the panel transparent, offscreen, behind other apps and never key.
        window.setFrameOrigin(NSPoint(x: -30000, y: -30000))
        window.alphaValue = 0
        window.orderBack(nil)
        drainMainQueue(for: 0.12)
    }

    @MainActor
    func testMIDIStatusResetsWithoutRunningAudio() throws {
        prepareShow()
        let window = try render("mac-midi-quiet", MixerView(), 960, 520)
        enableLocalClicks(window)
        defer { window.orderOut(nil) }
        // With audio stopped the only green in the left end of the status
        // bar is the MIDI indicator. Test its rendered state at either scale.
        func isReceiving(_ bitmap: NSBitmapImageRep) -> Bool {
            let scale = CGFloat(bitmap.pixelsWide) / 960
            for x in Int(75 * scale)..<Int(165 * scale) {
                for y in Int(10 * scale)..<Int(24 * scale) {
                    guard let dot = bitmap.colorAt(x: x, y: bitmap.pixelsHigh - y)?.usingColorSpace(.sRGB) else { continue }
                    if dot.greenComponent > dot.redComponent + 0.14 { return true }
                }
            }
            return false
        }
        XCTAssertFalse(isReceiving(try bitmap(window)))
        let size = 1024
        let memory = UnsafeMutableRawPointer.allocate(byteCount: size, alignment: 8)
        defer { memory.deallocate() }
        let list = memory.assumingMemoryBound(to: MIDIEventList.self)
        let packet = MIDIEventListInit(list, ._1_0)
        XCTAssertNotNil(MIDIEventListAdd(list, size, packet, 0, 1, [0x20B0_0B40]))
        midi.handleMIDIEventList(list, sourceName: "Keyboard")
        drainMainQueue(for: 0.20)
        XCTAssertNotNil(midi.lastActivity)
        XCTAssertFalse(audioEngine.isRunning)
        XCTAssertTrue(isReceiving(try capture(window, as: "mac-midi-received")))
        drainMainQueue(for: 1.15)
        XCTAssertFalse(isReceiving(try capture(window, as: "mac-midi-idle")))
    }

    @MainActor
    func testAppKitCanIdentifyAndAdjustTheChannelAndMasterSliders() throws {
        prepareShow()
        let first = audioEngine.channelStrips[0]
        let strip = TEChannelStripView(channel: first, config: .constant(store.currentSession.channels[0]),
            isSelected: false, onSelect: {}, onRemove: {}, colors: ThemeProvider.shared.colors)
        let channel = try render("Channel", strip.environment(\.accessibilityEnabled, true), 136, 452, captureInitial: false)
        let mixer = try render("Master", MixerView().environment(\.accessibilityEnabled, true), 960, 520, captureInitial: false)
        // Use the accessibility elements of the real SwiftUI controls. Neither
        // window needs keyboard focus or an external accessibility client.
        func element(_ id: String, in window: NSWindow) throws -> AnyObject {
            let children = try XCTUnwrap(window.contentView?.accessibilityChildren())
            return try XCTUnwrap(children.map { $0 as AnyObject }.first { $0.accessibilityIdentifier?() == id }, id)
        }
        let piano = try element("mac.channel.1.volume", in: channel)
        let master = try element("mac.master", in: mixer)
        XCTAssertEqual(piano.accessibilityRole?(), .slider)
        XCTAssertEqual(piano.accessibilityLabel?(), "Grand piano volume")
        XCTAssertEqual(piano.accessibilityValueDescription?(), "80%")
        XCTAssertEqual((piano.accessibilityMinValue?() as? NSNumber)?.floatValue, 0)
        XCTAssertEqual((piano.accessibilityMaxValue?() as? NSNumber)?.floatValue, 1)
        XCTAssertEqual(master.accessibilityRole?(), .slider)
        XCTAssertEqual(master.accessibilityLabel?(), "Master volume")
        XCTAssertEqual(master.accessibilityValueDescription?(), "100%")
        XCTAssertEqual((master.accessibilityMinValue?() as? NSNumber)?.floatValue, 0)
        XCTAssertEqual((master.accessibilityMaxValue?() as? NSNumber)?.floatValue, 1)
        XCTAssertEqual(piano.accessibilityPerformIncrement?(), true)
        drainMainQueue(for: 0.05)
        XCTAssertEqual(first.volume, 0.81, accuracy: 0.0001)
        XCTAssertEqual(audioEngine.masterVolume, 1)
        XCTAssertEqual(master.accessibilityPerformDecrement?(), true)
        drainMainQueue(for: 0.05)
        XCTAssertEqual(audioEngine.masterVolume, 0.99, accuracy: 0.0001)
        XCTAssertEqual(first.volume, 0.81, accuracy: 0.0001)
        XCTAssertEqual(audioEngine.channelStrips[1].volume, 0.45, accuracy: 0.0001)
        // A recalled sound can have a level between the displayed marks.
        first.volume = 0.615
        drainMainQueue(for: 0.05)
        let recalled = try element("mac.channel.1.volume", in: channel)
        XCTAssertEqual(recalled.accessibilityPerformIncrement?(), true)
        drainMainQueue(for: 0.05)
        XCTAssertEqual(first.volume, 0.625, accuracy: 0.0001)
        let instrument = try element("mac.channel.1.plugin", in: channel)
        XCTAssertEqual(instrument.accessibilityLabel?(), "Open Stage keys for Grand piano")
    }

    @MainActor
    func testMouseAndKeyboardAdjustOnlyTheChosenFader() throws {
        prepareShow()
        // This offscreen host never becomes key. Allow activation clicks in
        // the test window so the first mouse event reaches its root controls.
        let window: NSWindow
        if #available(macOS 15, *) {
            window = try render("mac-levels", MixerView().allowsWindowActivationEvents(), 960, 520)
        } else {
            window = try render("mac-levels", MixerView(), 960, 520)
        }
        enableLocalClicks(window)
        defer { window.orderOut(nil) }
        audioEngine.start()
        let full = try renderedPeak()
        let first = audioEngine.channelStrips[0]
        let second = audioEngine.channelStrips[1]
        try click(window, x: 71, y: 237)
        let midpoint = first.volume
        let lower = try renderedPeak()
        XCTAssertEqual(midpoint, 0.5, accuracy: 0.025)
        XCTAssertEqual(second.volume, 0.45, accuracy: 0.001)
        XCTAssertEqual(audioEngine.masterVolume, 1)
        XCTAssertLessThan(lower, full)

        func key(_ name: Int, code: UInt16) throws {
            let characters = String(try XCTUnwrap(UnicodeScalar(name)))
            for type in [NSEvent.EventType.keyDown, .keyUp] {
                let event = try XCTUnwrap(NSEvent.keyEvent(with: type, location: .zero, modifierFlags: .function,
                    timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                    context: nil, characters: characters, charactersIgnoringModifiers: characters, isARepeat: false, keyCode: code))
                window.sendEvent(event)
            }
            drainMainQueue(for: 0.08)
        }
        try key(NSUpArrowFunctionKey, code: 126)
        XCTAssertEqual(first.volume, midpoint + 0.01, accuracy: 0.001)
        try key(NSDownArrowFunctionKey, code: 125)
        XCTAssertEqual(first.volume, midpoint, accuracy: 0.001)

        try click(window, x: 904, y: 198)
        let quarter = audioEngine.masterVolume
        XCTAssertEqual(quarter, 0.25, accuracy: 0.025)
        XCTAssertEqual(try renderedPeak(), lower * quarter, accuracy: 0.001)
        try drag(window, x: 904, from: 198, to: 265)
        let master = audioEngine.masterVolume
        XCTAssertEqual(master, 0.5, accuracy: 0.025)
        XCTAssertEqual(first.volume, midpoint, accuracy: 0.001)
        XCTAssertEqual(try renderedPeak(), lower * master, accuracy: 0.001)
        try key(NSDownArrowFunctionKey, code: 125)
        XCTAssertEqual(audioEngine.masterVolume, master - 0.01, accuracy: 0.001)
        XCTAssertEqual(first.volume, midpoint, accuracy: 0.001)
        XCTAssertEqual(second.volume, 0.45, accuracy: 0.001)
        print("Mac fader measured \(midpoint), master click \(quarter), drag \(master), key \(audioEngine.masterVolume)")
        try capture(window, as: "mac-adjusted-levels")
    }

    @MainActor
    func testMixerControls() throws {
        _ = NSApplication.shared
        prepareShow()
        let theme = ThemeProvider(defaults: defaults, apply: { _ in })
        theme.isDarkMode = true
        let window = try render("mac-dark", MixerView(themeProvider: theme), 1024, 650)
        enableLocalClicks(window)
        defer { window.orderOut(nil) }
        audioEngine.start()
        let full = try renderedPeak()
        XCTAssertGreaterThan(full, 0.001)
        try click(window, x: 50, y: 112)
        XCTAssertTrue(audioEngine.channelStrips[0].isMuted)
        let others = try renderedPeak()
        XCTAssertLessThan(others, full)
        try click(window, x: 50, y: 112)
        XCTAssertFalse(audioEngine.channelStrips[0].isMuted)
        XCTAssertEqual(try renderedPeak(), full, accuracy: 0.001)
        try click(window, x: 108, y: 112)
        XCTAssertTrue(audioEngine.channelStrips[0].isSoloed)
        let solo = try renderedPeak()
        XCTAssertGreaterThan(solo, 0.001)
        XCTAssertEqual(solo + others, full, accuracy: 0.001)
        print("Offline Mac output peaks. All \(full), first muted \(others), first soloed \(solo)")
        try click(window, x: 52, y: 548)
        try capture(window, as: "mac-inspector")
        var panic = false
        audioEngine.onPanic = { panic = true }
        try click(window, x: 1024 - 32, y: 622)
        XCTAssertTrue(panic)
        try click(window, x: 172, y: 622)
        try capture(window, as: "mac-song-tab")
    }

    @MainActor
    func testCancelAndRetrySlowPluginEditors() throws {
        prepareShow()
        let strip = audioEngine.channelStrips[0]
        let keys = try testUnit(strip.instrument)
        let echo = try testUnit(strip.effectSlots[0].unit)
        keys.holdEditors = true
        echo.holdEditors = true
        let manager = PluginWindowManager.shared
        let effectID = try XCTUnwrap(strip.effectWindowId(at: 0))
        let theme = ThemeProvider(defaults: defaults, apply: { _ in })
        let window = try render("mac-editor-wait", MixerView(themeProvider: theme), 1024, 650, captureInitial: false)
        enableLocalClicks(window)
        defer { window.orderOut(nil) }
        try click(window, x: 75, y: 467)
        drainMainQueue(for: 0.35)
        XCTAssertEqual(keys.editorRequests.count, 1)
        XCTAssertTrue(manager.waiting.contains(strip.instrumentWindowId))
        try capture(window, as: "mac-editor-wait")
        try click(window, x: 75, y: 467)
        XCTAssertFalse(manager.waiting.contains(strip.instrumentWindowId))

        let config = Binding(get: { self.store.currentSession.channels[0] }, set: { self.store.updateChannel($0) })
        let inspector = try render("mac-cancel-fx", ChannelDetailView(channel: strip, config: config,
            colors: ThemeColors(isDarkMode: false)), 380, 700, captureInitial: false)
        enableLocalClicks(inspector)
        defer { inspector.orderOut(nil) }
        try click(inspector, x: 5, y: 380)
        try click(inspector, x: 116, y: 386)
        try click(inspector, x: 299, y: 538)
        drainMainQueue(for: 0.35)
        XCTAssertEqual(echo.editorRequests.count, 1)
        XCTAssertEqual(keys.editorRequests.count, 2)
        try XCTUnwrap(keys.editorRequests.first)(nil)
        drainMainQueue()
        XCTAssertTrue(manager.waiting.contains(strip.instrumentWindowId))
        XCTAssertTrue(manager.waiting.contains(effectID))
        try capture(inspector, as: "mac-cancel-fx")
        try click(inspector, x: 116, y: 386)
        XCTAssertFalse(manager.waiting.contains(effectID))
        XCTAssertTrue(manager.waiting.contains(strip.instrumentWindowId))
        strip.unloadInstrument()
        try XCTUnwrap(echo.editorRequests.first)(nil)
        try XCTUnwrap(keys.editorRequests.last)(nil)
        drainMainQueue()
        XCTAssertFalse(manager.waiting.contains(strip.instrumentWindowId))
        XCTAssertFalse(manager.mayHaveUnsavedEdits)
    }

    @MainActor
    func testPlugins() throws {
        _ = NSApplication.shared
        prepareShow()
        let config = Binding(get: { self.store.currentSession.channels[0] }, set: { self.store.updateChannel($0) })
        let strip = audioEngine.channelStrips[0]
        let colors = ThemeColors(isDarkMode: false)
        let inspector = try render("mac-fx", ChannelDetailView(channel: strip, config: config, colors: colors), 380, 700)
        enableLocalClicks(inspector)
        defer { inspector.orderOut(nil) }
        // A field editor may have initial focus when this pane is hosted alone.
        try click(inspector, x: 5, y: 380)
        try click(inspector, x: 55, y: 386)
        XCTAssertTrue(strip.isEffectBypassed(at: 0))
        try capture(inspector, as: "mac-bypassed")
        try click(inspector, x: 55, y: 386)
        XCTAssertFalse(strip.isEffectBypassed(at: 0))
        try render("mac-plugins", PluginBrowserSheet(channel: strip, config: config, colors: colors), 500, 550)
        let browser = try render("mac-effects", PluginBrowserSheet(channel: strip, config: config, category: .effect, colors: colors), 500, 550)
        enableLocalClicks(browser)
        defer { browser.orderOut(nil) }
        try click(browser, x: 105, y: 265)
        drainMainQueue(for: 0.2)
        XCTAssertEqual(strip.effectSlots.count, 3)
        XCTAssertEqual(config.wrappedValue.effects.last?.name, "Chorus")
        let fx = config.wrappedValue.effects[0]
        let param = MacAUParameterInfo(address: 1, keyPath: "mix", displayName: "Mix", minValue: 0, maxValue: 1, unit: "", isWritable: true)
        let mapping = try render("mac-control", MacEffectControlBindingEditor(midiEngine: midi,
             channelId: strip.id, pluginId: fx.id, pluginName: fx.name, parameters: [param]), 540, 620)
        enableLocalClicks(mapping)
        defer { mapping.orderOut(nil) }
        try click(mapping, x: 500, y: 594)
        let saved = try XCTUnwrap(store.controlBindings.first)
        XCTAssertEqual(saved.input.number, 74)
        XCTAssertEqual(saved.actions.first?.pluginId, fx.id)
        XCTAssertEqual(saved.actions.first?.parameterKeyPath, "mix")
    }

    @MainActor
    func testSameNameEffectsKeepTheirType() throws {
        prepareShow()
        let config = Binding(get: { self.store.currentSession.channels[1] }, set: { self.store.updateChannel($0) })
        let strip = audioEngine.channelStrips[1]
        let colors = ThemeColors(isDarkMode: false)
        func choose(_ y: CGFloat) throws {
            let picker = PluginBrowserSheet(channel: strip, config: config, category: .effect, colors: colors)
            let browser = try render("mac-effects", picker, 500, 550, captureInitial: false)
            enableLocalClicks(browser)
            defer { browser.orderOut(nil) }
            try click(browser, x: 105, y: y)
            drainMainQueue(for: 0.2)
        }
        try choose(160)
        XCTAssertEqual(config.wrappedValue.effects.last?.audioComponentDescription.componentType, kAudioUnitType_MusicEffect)
        try choose(214)
        let saved = try JSONEncoder().encode(config.wrappedValue)
        let restored = try JSONDecoder().decode(MacChannelConfiguration.self, from: saved)
        XCTAssertEqual(restored.effects.map(\.name), ["Twin delays", "Twin delays"])
        XCTAssertEqual(restored.effects.map(\.audioComponentDescription.componentType), [kAudioUnitType_MusicEffect, kAudioUnitType_Effect])
        XCTAssertEqual(strip.effectSlots.map(\.info.componentType), [kAudioUnitType_MusicEffect, kAudioUnitType_Effect])
        try render("mac-effect-variants", ChannelDetailView(channel: strip, config: config, colors: colors), 380, 760)
    }

    @MainActor
    func testAudioStartFailureAndRetry() throws {
        prepareShow()
        audioEngine.attemptStart {
            throw NSError(domain: "Test", code: 1, userInfo: [NSLocalizedDescriptionKey: "The interface is disconnected."])
        }
        let window = try render("mac-audio-failed", MixerView(), 1024, 650)
        enableLocalClicks(window)
        defer { window.orderOut(nil) }
        XCTAssertFalse(audioEngine.isRunning)
        XCTAssertNotNil(audioEngine.startFailure)
        try render("mac-audio-recovery", ScrollView { AudioSettingsContent().padding() }, 490, 466)
        try click(window, x: 1024 - 93, y: 622)
        XCTAssertNil(audioEngine.startFailure)
        XCTAssertTrue(audioEngine.isRunning)
        XCTAssertGreaterThan(try renderedPeak(), 0.001)
    }

    @MainActor
    func testContinueFromAStalledMacPlugin() throws {
        loader.held = [10]
        let slow = TestAudioUnit.plugin("Stereo delay", 10, sound: "Long echo")
        store.currentSession.channels = [
            MacChannelConfiguration(name: "Piano", instrument: TestAudioUnit.instrument(), effects: [slow])
        ]
        let show = MacShowController(store: store, audioEngine: audioEngine, midiEngine: midi, dialogs: .appKit)
        defer { withExtendedLifetime(show) {} }
        show.restoreAtLaunch()
        drainMainQueue(for: 0.2)
        let window = try render("mac-restoring", MixerView(), 800, 500)
        enableLocalClicks(window)
        defer { window.orderOut(nil) }
        XCTAssertTrue(audioEngine.isRestoringPlugins)
        XCTAssertFalse(audioEngine.isRunning)
        drainMainQueue(for: 5.4)
        try capture(window, as: "mac-restore-waiting")
        try click(window, x: 400, y: 143)
        XCTAssertFalse(audioEngine.isRestoringPlugins)
        drainMainQueue(for: 0.62)
        XCTAssertTrue(audioEngine.isRunning)
        let level = try renderedPeak()
        XCTAssertGreaterThan(level, 0.001)
        loader.releaseHeld()
        drainMainQueue(for: 0.3)
        XCTAssertNil(audioEngine.channelStrips[0].effectSlots[0].unit)
        XCTAssertEqual(try renderedPeak(), level, accuracy: 0.001)
        try capture(window, as: "mac-restore-continued")
        try click(window, x: 43, y: 68)
        try capture(window, as: "mac-restore-inspector")
    }

    @MainActor
    func testMIDIServiceFailureKeepsTheMixerAvailable() throws {
        prepareShow()
        XCTAssertTrue(midi.checkStartup(noErr))
        XCTAssertFalse(midi.checkStartup(-304))
        midi.startMIDILearn(for: .masterVolume)
        midi.startPresetTriggerLearn(forPresetIndex: 0, presetName: "Intro")
        midi.startSongTriggerLearn(songId: UUID(), songName: "First light")
        midi.startControlBindingLearn { _ in XCTFail("MIDI service is offline") }
        XCTAssertNil(midi.learningTarget)
        XCTAssertNil(midi.presetTriggerLearnTarget)
        XCTAssertNil(midi.songTriggerLearnTarget)
        XCTAssertFalse(midi.isControlBindingLearning)
        audioEngine.start()
        let full = try renderedPeak()
        XCTAssertGreaterThan(full, 0.001)
        let window = try render("mac-midi-unavailable", MixerView(), 800, 500)
        enableLocalClicks(window)
        defer { window.orderOut(nil) }
        let theme = ThemeProvider(defaults: defaults, apply: { _ in })
        try click(window, x: 50, y: 112)
        XCTAssertTrue(audioEngine.channelStrips[0].isMuted)
        XCTAssertLessThan(try renderedPeak(), full)
        var panic = false
        audioEngine.onPanic = { panic = true }
        try click(window, x: 800 - 32, y: 472)
        XCTAssertTrue(panic)
        XCTAssertTrue(audioEngine.isRunning)
        try render("mac-midi-recovery", SettingsView(themeProvider: theme), 735, 610)
        XCTAssertEqual(audioEngine.channelStrips.count, 6)
    }

    @MainActor
    func testNetworkSettingsShowWaitingAndFailure() throws {
        let theme = ThemeProvider(defaults: defaults, apply: { _ in })
        let settings = try render("mac-network-start", SettingsView(themeProvider: theme), 735, 610, captureInitial: false)
        enableLocalClicks(settings)
        defer { settings.orderOut(nil) }
        let index = try XCTUnwrap(SettingsCategory.allCases.firstIndex(of: .network))
        discovery.updateListenerState(.waiting(.posix(.ENETDOWN)))
        XCTAssertEqual(discovery.availability, .waiting)
        try click(settings, x: 68, y: CGFloat(580 - index * 40))
        try capture(settings, as: "mac-network-waiting")
        discovery.updateListenerState(.failed(.posix(.ENETDOWN)))
        drainMainQueue(for: 0.1)
        XCTAssertEqual(discovery.availability, .failed)
        try capture(settings, as: "mac-network-failed")
        discovery.updateListenerState(.ready)
        XCTAssertEqual(discovery.availability, .ready)
        discovery.connectedDevices = ["Stage iPad"]
        XCTAssertTrue(discovery.hasConnectediOS)
        discovery.stopAdvertising()
        XCTAssertFalse(discovery.hasConnectediOS)
        XCTAssertTrue(discovery.connectedDevices.isEmpty)
        XCTAssertEqual(discovery.availability, .off)
    }

    @MainActor
    func testRememberedRackInMIDISettings() throws {
        let theme = ThemeProvider(defaults: defaults, apply: { _ in })
        let rack = MacMIDIDestinationInfo(endpoint: 5, name: "Stage rack")
        let helix = MacMIDIDestinationInfo(endpoint: 1, name: "Helix Floor")
        midi.setAvailableDestinations([rack, helix])
        midi.destination = .port(5)
        midi.setAvailableDestinations([helix])
        XCTAssertEqual(midi.destination, .offline("Stage rack"))
        let window = try render("mac-rack-offline", SettingsView(themeProvider: theme), 735, 610)
        midi.setAvailableDestinations([helix, MacMIDIDestinationInfo(endpoint: 9, name: "Stage rack")])
        drainMainQueue(for: 0.12)
        XCTAssertEqual(midi.destination, .port(9))
        try capture(window, as: "mac-rack-connected")
    }

    @MainActor
    func testMissingAndRejectedOutputsInSettings() throws {
        defaults.set("out-2", forKey: "mac.selectedOutputDevice")
        var outputs = MacAudioOutputs(defaults: defaults) { _ in false }
        outputs.refresh([], restoring: true)
        XCTAssertEqual(outputs.selection, .unavailable)
        try render("mac-output-offline", AudioOutputSettings(outputs: outputs, select: { _ in }, refresh: {})
            .padding(), 460, 174)
        let device = AudioDeviceInfo(id: 31, name: "Stage interface", uid: "out-2", isOutput: true)
        outputs.refresh([device])
        outputs.select(.device(device.id))
        XCTAssertNotNil(outputs.problem)
        try render("mac-output-rejected", AudioOutputSettings(outputs: outputs, select: { _ in }, refresh: {})
            .padding(), 460, 174)
    }

    @MainActor
    func testThemesRepaintAnOpenMixerAndKeepItsMix() throws {
        _ = NSApplication.shared
        prepareShow()
        // This target runs in the standalone XCTest bundle, without a host app.
        let library = ThemeLibrary.shared
        let original = library.selected.id
        let savedID = UserDefaults.standard.object(forKey: "keyframe.theme")
        defer {
            library.select(original)
            UserDefaults.standard.set(savedID, forKey: "keyframe.theme")
        }
        let theme = ThemeProvider(defaults: defaults, apply: { _ in })
        let mix = try render("Mixer", MixerView(themeProvider: theme), 1200, 700, captureInitial: false)
        let settings = try render("Appearance", SettingsView(themeProvider: theme), 735, 610, captureInitial: false)
        enableLocalClicks(settings)
        defer { settings.orderOut(nil) }
        try click(settings, x: 68, y: 380)
        let first = audioEngine.channelStrips[0]
        let volume = first.volume
        let document = store.currentSession.id
        let dirty = store.isDocumentDirty
        for dark in [false, true] {
            try click(settings, x: dark ? 585 : 314, y: 440)
            XCTAssertEqual(theme.isDarkMode, dark)
            for (index, choice) in InstrumentTheme.factory.enumerated() {
                // Click both rows of preview keys, using the actual window.
                if index < 8 {
                    try click(settings, x: 296 + 120 * CGFloat(index % 4), y: 213 - 120 * CGFloat(index / 4))
                } else {
                    // Additional rows may be below the fold in this fixed test window.
                    library.select(choice.id)
                    settleLayout(settings)
                }
                XCTAssertEqual(library.selected.id, choice.id)
                XCTAssertEqual(ThemeLibrary(defaults: .standard).selected.id, choice.id)
                let rep = try capture(mix, as: (dark ? "mac-dark-" : "mac-theme-") + choice.id)
                let x = rep.pixelsWide * 5 / 6
                let pixel = try XCTUnwrap(rep.colorAt(x: x, y: rep.pixelsHigh / 2)?.usingColorSpace(.sRGB))
                // Compare through the same display profile. AppKit may cache
                // a bitmap in device RGB even for literal sRGB SwiftUI colors.
                let swatch = try render("Swatch", theme.colors.windowBackground, 12, 12, captureInitial: false)
                let expected = try XCTUnwrap(bitmap(swatch).colorAt(x: 6, y: 6)?.usingColorSpace(.sRGB))
                XCTAssertEqual(pixel.redComponent, expected.redComponent, accuracy: 0.005, choice.id)
                XCTAssertEqual(pixel.greenComponent, expected.greenComponent, accuracy: 0.005, choice.id)
                XCTAssertEqual(pixel.blueComponent, expected.blueComponent, accuracy: 0.005, choice.id)
                XCTAssertEqual(first.volume, volume)
                XCTAssertTrue(audioEngine.channelStrips[3].isMuted)
                XCTAssertEqual(store.currentSession.id, document)
                XCTAssertEqual(store.isDocumentDirty, dirty)
            }
        }
    }

    @MainActor
    func testSettingsAndAppearance() throws {
        _ = NSApplication.shared
        prepareShow()
        let theme = ThemeProvider(defaults: defaults, apply: { _ in })
        discovery.updateListenerState(.ready)
        discovery.connectedDevices = ["Studio iPad"]
        midi.midiMappings = [MIDICCMapping(cc: 11, channel: 1, target: .masterVolume, displayName: "Master volume")]
        midi.presetTriggerMappings = [PresetTriggerMapping(triggerType: .programChange, channel: 1, data1: 14, presetIndex: 0, displayName: "First light")]
        let settings = try render("mac-settings-midi", SettingsView(themeProvider: theme), 735, 610)
        enableLocalClicks(settings)
        defer { settings.orderOut(nil) }
        for (index, category) in SettingsCategory.allCases.enumerated().dropFirst() {
            try click(settings, x: 68, y: CGFloat(580 - index * 40))
            try capture(settings, as: "mac-settings-\(category.rawValue.lowercased())")
        }
        try click(settings, x: 585, y: 440)
        XCTAssertTrue(theme.isDarkMode)
        XCTAssertTrue(ThemeProvider(defaults: defaults, apply: { _ in }).isDarkMode)
        try capture(settings, as: "mac-settings-dark")
        try click(settings, x: 314, y: 440)
        XCTAssertFalse(theme.isDarkMode)
        XCTAssertFalse(ThemeProvider(defaults: defaults, apply: { _ in }).isDarkMode)
    }

    @MainActor
    func testSongs() throws {
        _ = NSApplication.shared
        prepareShow()
        let colors = ThemeProvider.shared.colors
        let song = store.currentSession.songs[0]
        try render("mac-songs", PresetGridView(), 1010, 600)
        let draft = SongDraft(song: song, mappings: [])
        try render("mac-song", SongEditorSheet(draft: draft, colors: colors, onSave: { _ in }), 630, 610)
        try render("mac-section", SectionEditorSheet(draft: draft, section: song.sections[0],
            colors: colors, onSave: { _ in }), 880, 610)
        try render("mac-message", TEMIDIMessageEditorSheet(colors: colors, onSave: { _ in }), 410, 430)
        try render("mac-helix", TEHelixPresetPickerSheet(colors: colors, onSave: { _ in }), 550, 560)
        try render("mac-snapshot", TEHelixSnapshotPickerSheet(colors: colors, onSave: { _ in }), 430, 360)
    }

    @MainActor
    func testRecallAndLearnFromSongs() throws {
        prepareShow()
        let grid = try render("mac-songs-live", PresetGridView(), 1010, 600)
        enableLocalClicks(grid)
        defer { grid.orderOut(nil) }
        audioEngine.channelStrips[0].volume = 0.05
        try click(grid, x: 110, y: 348)
        XCTAssertEqual(store.currentSectionIndex, 2)
        XCTAssertEqual(audioEngine.channelStrips[0].volume, 0.8, accuracy: 0.001)
        try click(grid, x: 900, y: 445)
        XCTAssertEqual(midi.songTriggerLearnTarget?.sectionIndex, 0)
        try capture(grid, as: "mac-section-learn")
        try click(grid, x: 900, y: 445)
        XCTAssertNil(midi.songTriggerLearnTarget)
        try click(grid, x: 105, y: 190)
        XCTAssertEqual(store.currentSongId, store.currentSession.songs[1].id)
        XCTAssertEqual(store.currentSectionIndex, 0)
        XCTAssertEqual(midi.currentBPM, 90)
        XCTAssertEqual(midi.currentRootNote, NoteName.a.midiValue)
        XCTAssertEqual(midi.currentScaleType, .minor)
        try click(grid, x: 75, y: 255)
        XCTAssertEqual(store.currentSession.songs[0].sections.count, 5)
        XCTAssertEqual(store.currentSession.songs[0].sections.last?.channelStates.count, 6)
    }

    @MainActor
    func testSongAndSectionEditsStayLocalUntilSaved() throws {
        prepareShow()
        let colors = ThemeColors(isDarkMode: false)
        var song = store.currentSession.songs[0]
        let missing = MacChannelState(channelId: UUID(), volume: 0.3, pan: 0.5)
        song.sections[0].channelStates.append(missing)
        song.sections[0].externalMIDIMessages = [.helixSnapshot(6)]
        song.externalMIDIMessages = [.helixPreset(31)]
        let draft = SongDraft(song: song, mappings: [])
        var result: SongDraft?
        let editor = try render("mac-song-edit", SongEditorSheet(draft: draft, colors: colors) {
            result = $0
        }, 630, 610)
        enableLocalClicks(editor)
        defer { editor.orderOut(nil) }
        try click(editor, x: 4, y: 410)
        try click(editor, x: 535, y: 360)
        try click(editor, x: 86, y: 470)
        XCTAssertNil(result)
        try capture(editor, as: "mac-song-add")
        try click(editor, x: 590, y: 585)
        let edited = try XCTUnwrap(result)
        XCTAssertNil(edited.song.bpm)
        XCTAssertEqual(edited.song.sections.count, 5)
        XCTAssertEqual(edited.song.externalMIDIMessages, song.externalMIDIMessages)
        XCTAssertEqual(edited.song.sections[0], song.sections[0])
        let section = try render("mac-section-edit", SectionEditorSheet(draft: edited, section: song.sections[0],
            colors: colors, onSave: { result = $0 }), 880, 610)
        enableLocalClicks(section)
        defer { section.orderOut(nil) }
        try click(section, x: 4, y: 390)
        try click(section, x: 460, y: 458)
        try capture(section, as: "mac-section-captured")
        try click(section, x: 450, y: 408)
        XCTAssertFalse(audioEngine.channelStrips[0].isMuted)
        try click(section, x: 840, y: 585)
        let saved = try XCTUnwrap(result?.song.sections.first)
        XCTAssertTrue(try XCTUnwrap(saved.channelStates.first).isMuted)
        XCTAssertEqual(saved.channelStates.last, missing)
        XCTAssertEqual(saved.externalMIDIMessages, song.sections[0].externalMIDIMessages)
        XCTAssertFalse(audioEngine.channelStrips[0].isMuted)
    }

    @MainActor
    func testHelixAndMIDISheetsReturnPreviewedMessages() throws {
        prepareShow()
        let colors = ThemeColors(isDarkMode: true)
        var messages: [ExternalMIDIMessage] = []
        let helix = try render("mac-snapshot-dark", TEHelixSnapshotPickerSheet(colors: colors) {
            messages.append(contentsOf: $0)
        }, 430, 300)
        enableLocalClicks(helix)
        defer { helix.orderOut(nil) }
        try click(helix, x: 353, y: 137)
        try capture(helix, as: "mac-snapshot-eight")
        try click(helix, x: 390, y: 248)
        let snapshot = try XCTUnwrap(messages.first)
        XCTAssertEqual(snapshot.type, .controlChange)
        XCTAssertEqual(snapshot.data1, 69)
        XCTAssertEqual(snapshot.data2, 7)
        let custom = try render("mac-midi-dark", TEMIDIMessageEditorSheet(colors: colors) { messages.append($0) }, 410, 300)
        enableLocalClicks(custom)
        defer { custom.orderOut(nil) }
        try click(custom, x: 369, y: 151)
        try capture(custom, as: "mac-midi-edit")
        try click(custom, x: 371, y: 250)
        XCTAssertEqual(messages.count, 2)
        XCTAssertEqual(messages.last?.type, .programChange)
        XCTAssertEqual(messages.last?.data1, 1)
    }

    func testSetlistOrderPreservesTheCurrentEntry() throws {
        let presets = (1...6).map { MacPreset(name: "Sound \($0)") }
        let selection = Set([presets[5].id, presets[2].id, presets[0].id, UUID()])
        var set = Setlist()
        set.entries = Setlist.entries(for: selection, in: presets)
        XCTAssertEqual(set.entries.map(\.presetId), [presets[0].id, presets[2].id, presets[5].id])
        set.currentIndex = 1
        let current = try XCTUnwrap(set.currentEntry)
        set.moveEntries(from: [0], to: 3)
        XCTAssertEqual(set.currentIndex, 0)
        XCTAssertEqual(set.currentEntry, current)
        set.moveEntries(from: [0], to: 3)
        XCTAssertEqual(set.currentIndex, 2)
        XCTAssertEqual(set.currentEntry, current)
        set.deleteEntries(at: [0])
        XCTAssertEqual(set.currentEntry, current)
        set.deleteEntries(at: [1])
        XCTAssertEqual(set.currentIndex, 0)
        XCTAssertNotNil(set.currentEntry)
        set.deleteEntries(at: [0])
        XCTAssertEqual(set.currentIndex, 0)
        XCTAssertNil(set.currentEntry)
    }

    @MainActor
    func testSwitchBetweenSongsAndSetlist() throws {
        prepareShow()
        // The running order is independent of both the document’s preset
        // array and the flattened list of sections sent to an iPad.
        store.currentSession.setlists[0].entries.swapAt(0, 5)
        let bank = discovery.buildPresetData(store: store)
        XCTAssertEqual(bank.activeIndex, 1)
        XCTAssertEqual(bank.presets[1]["rootNote"] as? String, "Db")
        XCTAssertEqual(bank.presets[1]["name"] as? String, "Verse 1")
        XCTAssertEqual(bank.presets.count, 24)
        var selections: [Int] = []
        var refreshes = 0
        store.onSectionChanged = { selections.append($0) }
        store.onSectionListChanged = { refreshes += 1 }

        let songs = try render("mac-before-setlist", PresetGridView(), 1010, 600)
        let player = try render("mac-reordered-queue", SetlistView(), 600, 500)
        enableLocalClicks(songs)
        enableLocalClicks(player)
        defer { songs.orderOut(nil); player.orderOut(nil) }
        try click(player, x: 470, y: 398)
        XCTAssertEqual(store.currentPresetIndex, 5)
        XCTAssertNil(store.currentSongId)
        XCTAssertNil(store.currentSectionIndex)
        XCTAssertNil(discovery.buildPresetData(store: store).activeIndex)
        XCTAssertEqual(midi.currentBPM, 114)
        XCTAssertEqual(refreshes, 1)
        XCTAssertEqual(selections, [])
        try render("mac-setlist-mixer", MixerView(), 960, 520)

        // This was the last song before opening the setlist. It must now
        // restore its tempo/key, rather than keep those from the setlist.
        try click(songs, x: 110, y: 348)
        XCTAssertEqual(store.currentSectionIndex, 2)
        XCTAssertEqual(store.currentSongId, store.currentSession.songs[0].id)
        XCTAssertNil(store.currentPresetIndex)
        XCTAssertEqual(midi.currentBPM, 84)
        XCTAssertEqual(midi.currentRootNote, NoteName.db.midiValue)
        XCTAssertEqual(discovery.buildPresetData(store: store).activeIndex, 2)
        XCTAssertEqual(selections, [2])
        try click(songs, x: 105, y: 190)
        XCTAssertEqual(selections, [2, 4], "A change of song must not also select the previous section index")
        var first = SongDraft(song: store.currentSession.songs[0], mappings: [])
        first.removeSection(at: 0)
        first.save(to: store, midi: midi)
        XCTAssertEqual(refreshes, 2)
        XCTAssertEqual(discovery.buildPresetData(store: store).activeIndex, 3)
        XCTAssertEqual(selections, [2, 4])

        store.currentSession.setlists[0].entries[1].presetId = UUID()
        XCTAssertNil(store.nextSetlistEntry())
        XCTAssertEqual(store.currentSongId, store.currentSession.songs[1].id)
        XCTAssertNil(store.currentPresetIndex)
    }

    @MainActor
    func testSetlistNavigationAndCreation() throws {
        _ = NSApplication.shared
        prepareShow()
        let selected = store.currentSession.activeSetlistId
        let player = try render("mac-setlist-small", SetlistView(), 600, 500)
        enableLocalClicks(player)
        defer { player.orderOut(nil) }
        try click(player, x: 260, y: 40)
        XCTAssertEqual(store.currentSession.activeSetlist?.currentIndex, 1)
        XCTAssertEqual(store.currentPresetIndex, 1)
        XCTAssertNil(store.currentSongId)
        XCTAssertEqual(midi.currentRootNote, NoteName.a.midiValue)
        XCTAssertEqual(midi.currentBPM, 90)
        try capture(player, as: "mac-setlist-next")
        try click(player, x: 75, y: 40)
        XCTAssertEqual(store.currentSession.activeSetlist?.currentIndex, 0)
        XCTAssertEqual(store.currentPresetIndex, 0)
        XCTAssertEqual(midi.currentBPM, 84)
        try click(player, x: 470, y: 266)
        XCTAssertEqual(store.currentSession.activeSetlist?.currentIndex, 2)
        XCTAssertEqual(midi.currentBPM, 96)

        let create = try render("mac-new-set", SetlistEditorView(startWithNew: true), 840, 560)
        enableLocalClicks(create)
        defer { create.orderOut(nil) }
        XCTAssertEqual(store.currentSession.setlists.count, 2)
        try click(create, x: 8, y: 110)
        try click(create, x: 738, y: 30)
        XCTAssertEqual(store.currentSession.setlists.count, 2)
        XCTAssertEqual(store.currentSession.activeSetlistId, selected)
        try capture(create, as: "mac-cancel-new")
        let save = try render("mac-save-set", SetlistEditorView(startWithNew: true), 840, 560)
        enableLocalClicks(save)
        defer { save.orderOut(nil) }
        try click(save, x: 8, y: 110)
        try click(save, x: 800, y: 30)
        XCTAssertEqual(store.currentSession.setlists.count, 3)
        XCTAssertNotEqual(store.currentSession.activeSetlistId, selected)
        XCTAssertEqual(store.currentSession.activeSetlist?.name, "New Setlist")
    }

    @MainActor
    func testMacWindowSizesAndLongNames() throws {
        prepareShow()
        let theme = ThemeProvider(defaults: defaults, apply: { _ in })
        theme.isDarkMode = true
        let title = "Christmas Eve · Candlelight service with orchestra · Second performance"
        store.currentSession.name = title
        store.currentSession.channels[0].name = "Concert grand with strings and felt damper"
        store.currentSession.songs[0].name = "All the Light We Could Find at the End of the Road"
        store.currentSession.songs[0].sections[1].name = "Final chorus · repeat after the drum break"
        let song = store.currentSession.songs[0]
        let draft = SongDraft(song: song, mappings: [])
        try render("mac-long", MixerView(themeProvider: theme), 800, 500)
        try render("mac-wide", MixerView(themeProvider: theme), 2560, 1100)
        try render("mac-narrow-songs", PresetGridView(themeProvider: theme), 315, 450)
        try render("mac-narrow-editor", SongEditorSheet(draft: draft, colors: theme.colors, onSave: { _ in }), 540, 440)
        try render("mac-narrow-section", SectionEditorSheet(draft: draft, section: song.sections[1],
            colors: theme.colors, onSave: { _ in }), 740, 440)
        let set = try XCTUnwrap(store.currentSession.activeSetlist)
        store.currentSession.setlists[0].name = title
        store.currentSession.presets[0].name = title
        store.currentSession.setlists[0].entries[0].notes = String(repeating: "Piano alone until the second verse. ", count: 16)
        try render("mac-long-setlist", SetlistView(), 600, 500)
        store.currentSession.presets = []
        try render("mac-offline-setlist", SetlistView(), 600, 500)
        try render("mac-empty-presets", PresetPickerView(presets: [], existingEntries: set.entries, onAdd: { _ in }), 470, 440)
    }

    @MainActor
    func testSupportingEditors() throws {
        var zones = [KeyboardZone(name: "Lower", lowNote: 36, highNote: 59),
                     KeyboardZone(name: "Upper", lowNote: 60, highNote: 96)]
        var saves = 0
        let editor = try render("mac-zones", ZoneEditorView(zones: Binding(
            get: { zones }, set: { zones = $0 }
        ), channelName: "Stage keys", onSave: { saves += 1 }), 850, 600)
        enableLocalClicks(editor)
        defer { editor.orderOut(nil) }
        try click(editor, x: 3, y: 225)
        try click(editor, x: 72, y: 40)
        XCTAssertEqual(zones.count, 2)
        try capture(editor, as: "mac-zone-new")
        try click(editor, x: 775, y: 256)
        try click(editor, x: 808, y: 574)
        XCTAssertEqual(saves, 1)
        XCTAssertEqual(zones.count, 3)
        XCTAssertEqual(zones.last?.transpose, 12)
        try render("mac-zones-empty", ZoneEditorView(zones: .constant([]), channelName: "Stage keys", onSave: {}), 660, 480)
        try render("mac-track", BackingTrackView(backingTrack: .constant(nil)), 560, 155)
        audioEngine.start()
        var track = try makeTrack("Orchestra and click", level: 0.15, seconds: 3)
        track.isStereoSplit = true
        XCTAssertTrue(audioEngine.loadBackingTrack(track))
        let playback = try render("mac-track-loaded", BackingTrackView(backingTrack: .constant(track)), 520, 420)
        enableLocalClicks(playback)
        defer { playback.orderOut(nil) }
        try click(playback, x: 30, y: 265)
        XCTAssertTrue(audioEngine.isBackingTrackPlaying)
        XCTAssertGreaterThan(try renderedPeak(), 0.05)
        try click(playback, x: 75, y: 265)
        XCTAssertFalse(audioEngine.isBackingTrackPlaying)
        XCTAssertEqual(audioEngine.backingTrackPosition, 0)
        try render("mac-track-missing", BackingTrackView(backingTrack: .constant(BackingTrack(name: "Offline"))), 460, 380)
    }

    @MainActor
    func testPresetMultiSelection() throws {
        prepareShow()
        let list = store.currentSession.presets
        var result: [SetlistEntry] = []
        let picker = try render("mac-multi", PresetPickerView(presets: list, existingEntries: []) {
            result = $0
        }, 530, 520)
        enableLocalClicks(picker)
        defer { picker.orderOut(nil) }
        try capture(picker, as: "mac-choices")
        try click(picker, x: 24, y: 254)
        try click(picker, x: 24, y: 375)
        try capture(picker, as: "mac-some-selected")
        try click(picker, x: 485, y: 495)
        XCTAssertEqual(result.map(\.presetId), [list[0].id, list[2].id])
        try click(picker, x: 352, y: 444)
        try capture(picker, as: "mac-all-selected")
        try click(picker, x: 485, y: 495)
        XCTAssertEqual(result.map(\.presetId), list.map(\.id))
    }

    @MainActor
    func testSetlists() throws {
        _ = NSApplication.shared
        try render("mac-no-set", SetlistView(), 720, 580)
        prepareShow()
        let session = store.currentSession
        let set = try XCTUnwrap(session.activeSetlist)
        try render("mac-setlist", SetlistView(), 800, 600)
        try render("mac-sets", SetlistEditorView(), 840, 560)
        try render("mac-pick-set", SetlistPickerView(setlists: session.setlists, onSelect: { _ in }, onEdit: {}), 420, 420)
        try render("mac-edit-set", SetlistDetailEditor(setlist: .constant(set), presets: session.presets, onSave: { _ in }, onCancel: {}), 600, 520)
        try render("mac-pick-preset", PresetPickerView(presets: session.presets, existingEntries: set.entries, onAdd: { _ in }), 530, 520)
        try render("mac-notes", EntryNotesEditor(entry: set.entries[0], preset: session.presets[0], onSave: { _ in }, onCancel: {}), 450, 350)
    }
}
