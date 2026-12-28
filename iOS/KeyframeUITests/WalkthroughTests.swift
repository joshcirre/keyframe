import XCTest
import Network
import CoreMIDI
import AVFAudio
import AudioToolbox
import notify

@MainActor
final class WalkthroughTests: XCTestCase {
    private let app = XCUIApplication()
    private var landscape = false
    private let signalID = "com.keyframe.walkthrough.\(UUID().uuidString)"

    private func signal(_ event: String) {
        XCTAssertEqual(notify_post("\(signalID).\(event)"), UInt32(NOTIFY_STATUS_OK))
    }

    private func expect(_ element: XCUIElement, _ format: String, _ value: String, line: UInt = #line) {
        let changed = XCTNSPredicateExpectation(predicate: NSPredicate(format: format, value), object: element)
        XCTAssertEqual(XCTWaiter.wait(for: [changed], timeout: 4), .completed,
                       "\(element) should match \(format) with \(value)", line: line)
    }

    private func start(_ scenario: String = "stage") throws {
        #if !DEBUG || !targetEnvironment(simulator)
        throw XCTSkip("Fixtures run only in Debug on a simulator.")
        #else
        continueAfterFailure = false
        XCUIDevice.shared.orientation = UIDevice.current.userInterfaceIdiom == .phone && !landscape ? .portrait : .landscapeLeft
        app.launchEnvironment["KEYFRAME_UI_SCENARIO"] = scenario
        app.launchEnvironment["KEYFRAME_UI_SIGNAL"] = signalID
        app.launch()
        #endif
    }

    private func sendToBackground(file: StaticString = #filePath, line: UInt = #line) {
        XCUIDevice.shared.press(.home)
        if app.wait(for: .runningBackground, timeout: 4) || app.state == .runningBackgroundSuspended { return }
        #if targetEnvironment(simulator)
        // Home can target the inactive display on a folded simulator.
        // A suspended Settings process can be reclaimed between a state
        // query and activate(). Launch it fresh to force a real transition.
        if app.state == .runningForeground {
            XCUIApplication(bundleIdentifier: "com.apple.Preferences").launch()
        }
        #endif
        XCTAssertTrue(app.wait(for: .runningBackground, timeout: 8) || app.state == .runningBackgroundSuspended,
                      "Keyframe did not enter the background (state \(app.state.rawValue))", file: file, line: line)
    }

    private func snap(_ name: String) {
        // XCTest can report idle before the sheet transition and press highlights have finished.
        let rendered = expectation(description: "Finish drawing \(name)")
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.45) { rendered.fulfill() }
        wait(for: [rendered], timeout: 2)
        let attachment = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    private func focusField(_ field: XCUIElement) {
        field.tap()
        if UIDevice.current.userInterfaceIdiom == .pad {
            // During the iPad keyboard transition even a query for the keyboard
            // itself can block XCTest for 60 seconds. Let it finish before the
            // first typeText. The subsequent assertions still check the input.
            let presented = expectation(description: "Present the iPad keyboard")
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.7) { presented.fulfill() }
            wait(for: [presented], timeout: 3)
        } else {
            _ = app.keyboards.firstMatch.waitForExistence(timeout: 2)
        }
    }

    private func tap(_ label: String) {
        let button = app.buttons.matching(NSPredicate(format: "label CONTAINS[c] %@", label)).firstMatch
        XCTAssertTrue(button.exists || button.waitForExistence(timeout: 10), "Can't find \(label) in \(app.debugDescription)")
        button.tap()
    }

    @discardableResult
    private func button(_ identifier: String, file: StaticString = #filePath, line: UInt = #line) -> XCUIElement {
        let matches = app.buttons.matching(identifier: identifier)
        let first = matches.firstMatch
        XCTAssertTrue(first.exists || first.waitForExistence(timeout: 8), "Missing \(identifier)", file: file, line: line)
        if first.isHittable { return first }
        // A native sheet can keep its presenter's controls in the accessibility tree.
        if let visible = matches.allElementsBoundByIndex.first(where: { $0.isHittable }) { return visible }
        // XCTest scrolls a known element into view when tapped. Tall editor
        // pages on a phone often have controls below the fold.
        if app.scrollViews.containing(.button, identifier: identifier).firstMatch.exists { return first }
        let visible = XCTNSPredicateExpectation(predicate: NSPredicate(format: "isHittable == true"), object: first)
        XCTAssertEqual(XCTWaiter.wait(for: [visible], timeout: 3), .completed, "\(identifier) is offscreen or obstructed", file: file, line: line)
        return first
    }

    private func rotateToPortrait() {
        XCUIDevice.shared.orientation = .portrait
        let upright = NSPredicate { [app] _, _ in
            let frame = app.windows.firstMatch.frame
            return frame.height > frame.width
        }
        let expectation = XCTNSPredicateExpectation(predicate: upright, object: app)
        XCTAssertEqual(XCTWaiter.wait(for: [expectation], timeout: 6), .completed)
    }

    // MARK: - Play and Edit

    private func openPlayer(_ scenario: String = "stage") throws {
        try start(scenario)
        button("home.play").tap()
        XCTAssertTrue(app.buttons["performance.edit"].waitForExistence(timeout: 20))
    }

    func testSwitchboardSharesSelectionAndDefersMixChangesUntilRecall() throws {
        app.launchEnvironment["KEYFRAME_UI_APPEARANCE"] = "Dark"
        try openPlayer("switchboard")
        button("performance.edit").tap()
        XCTAssertTrue(button("setup.board").isSelected)
        XCTAssertTrue(button("preset.3").isSelected)
        snap("setup-board")
        try inspectAccessibility("Board")
        button("setup.runSheet").tap()
        XCTAssertTrue(button("setup.runSheet").isSelected)
        XCTAssertTrue(button("preset.3").isSelected)
        snap("setup-run")
        try inspectAccessibility("Run sheet")
        button("setup.grid").tap()
        XCTAssertTrue(button("setup.grid").isSelected)
        XCTAssertTrue(button("preset.3").isSelected)
        snap("setup-grid")
        try inspectAccessibility("Grid")
        let cell = button("setup.cell.3.1")
        let original = cell.value as? String
        XCTAssertEqual(original, "82%")
        cell.tap()
        app.switches["mix.1.mute"].tap()
        button("editor.cancel").tap()
        XCTAssertEqual(cell.value as? String, original)
        cell.tap()
        app.switches["mix.1.mute"].tap()
        button("editor.done").tap()
        XCTAssertEqual(button("setup.cell.3.1").value as? String, "Off")
        button("setup.board").tap()
        XCTAssertFalse(button("preset.3").isSelected)
        XCTAssertEqual(button("preset.3").value as? String, "Tap to apply")
        button("edit.perform").tap()
        XCTAssertEqual(button("channel.1.mute").value as? String, "Unmuted")
        button("preset.3").tap()
        XCTAssertEqual(button("channel.1.mute").value as? String, "Muted")
        button("performance.edit").tap()
        button("setup.grid").tap()
        button("edit.perform").tap()
        button("performance.edit").tap()
        XCTAssertTrue(button("setup.grid").isSelected)
    }

    func testSwitchboardSavedFaderOnlyReachesTheStageOnApply() throws {
        try openPlayer("switchboard")
        let live = app.descendants(matching: .any)["channel.1.level"]
        let original = try XCTUnwrap(live.value as? String)
        XCTAssertEqual(original, "82%")
        button("performance.edit").tap()
        app.sliders["setup.level.1"].adjust(toNormalizedSliderPosition: 0.31)
        let saved = try XCTUnwrap(button("setup.mix.1").value as? String)
        XCTAssertNotEqual(saved, original)
        XCTAssertEqual(button("preset.3").value as? String, "Tap to apply")
        button("setup.grid").tap()
        XCTAssertEqual(button("setup.cell.3.1").value as? String, saved)
        button("edit.perform").tap()
        XCTAssertEqual(live.value as? String, original)
        button("performance.edit").tap()
        button("setup.board").tap()
        button("setup.recall").tap()
        XCTAssertTrue(button("preset.3").isSelected)
        button("edit.perform").tap()
        XCTAssertEqual(live.value as? String, saved)
    }

    func testSwitchboardBrowsesSongsWithoutRecallingThem() throws {
        try openPlayer("switchboard")
        button("performance.edit").tap()
        if app.buttons["setup.songs"].exists {
            button("setup.songs").tap()
            tap("All Things New")
        } else {
            button("setup.song.2").tap()
        }
        XCTAssertFalse(button("preset.5").isSelected)
        button("setup.grid").tap()
        button("setup.cell.6.1").tap()
        button("editor.cancel").tap()
        button("setup.board").tap()
        XCTAssertFalse(button("preset.6").isSelected)
        snap("setup-browse")
        button("edit.perform").tap()
        XCTAssertTrue(button("preset.3").isSelected)
        button("performance.edit").tap()
        button("setup.runSheet").tap()
        button("preset.6").tap()
        XCTAssertTrue(button("preset.6").isSelected)
        button("setup.board").tap()
        XCTAssertTrue(button("preset.6").isSelected)
        button("edit.perform").tap()
        XCTAssertTrue(button("preset.6").isSelected)
    }

    func testSwitchboardKeepsTheLastSongInView() throws {
        try openPlayer("thousand")
        button("performance.edit").tap()
        for layout in ["board", "runSheet", "grid", "runSheet"] {
            let tab = button("setup." + layout)
            if !tab.isSelected { tab.tap() }
            let selected = app.buttons["preset.1000"]
            let visible = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
                selected.exists && selected.isSelected && selected.isHittable
            }, object: selected)
            XCTAssertEqual(XCTWaiter.wait(for: [visible], timeout: 8), .completed, "Last part in \(layout)")
        }
        signal("preset")
        let first = app.buttons["preset.1"]
        let recalled = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            first.exists && first.isSelected && first.isHittable
        }, object: first)
        XCTAssertEqual(XCTWaiter.wait(for: [recalled], timeout: 8), .completed)
        button("edit.perform").tap()
        XCTAssertTrue(button("preset.1").isSelected)
    }

    func testLiveControlsAndEditingAreSeparate() throws {
        landscape = true
        try openPlayer()
        let panic = button("performance.panic")
        let panicFrame = panic.frame
        XCTAssertTrue(button("preset.3").isSelected)
        button("preset.2").tap()
        XCTAssertTrue(button("preset.2").isSelected)
        button("performance.lock").tap()
        XCTAssertFalse(app.buttons["channel.1.mute"].isEnabled)
        button("performance.lock").tap()
        button("channel.1.mute").tap()
        XCTAssertEqual(app.buttons["channel.1.mute"].value as? String, "Muted")
        button("channel.1.mute").tap()
        button("performance.mixer").tap()
        XCTAssertFalse(app.buttons["channel.1.mute"].exists)
        XCTAssertEqual(panic.frame.maxX, panicFrame.maxX, accuracy: 1)
        snap("presets-only")
        button("performance.mixer").tap()
        panic.tap()
        button("performance.edit").tap()
        button("preset.1").press(forDuration: 0.75)
        tap("Cancel")
        XCTAssertTrue(button("preset.2").isSelected, "Holding a preset must not select it")
        button("preset.4").tap()
        XCTAssertTrue(button("preset.4").isSelected)
        button("edit.home").tap()
        button("home.play").tap()
        XCTAssertTrue(button("preset.4").isSelected)
    }

    func testLiveButtonsCancelOnDragAndAcceptQuickTaps() throws {
        landscape = true
        try openPlayer()
        let mute = button("channel.1.mute")
        let level = app.descendants(matching: .any)["channel.1.level"]
        let before = level.value as? String
        let active = button("preset.3")

        func abandon(_ origin: XCUIElement, over end: XCUIElement) {
            let center = CGVector(dx: 0.5, dy: 0.5)
            origin.coordinate(withNormalizedOffset: center).press(
                forDuration: 0.14, thenDragTo: end.coordinate(withNormalizedOffset: center),
                withVelocity: .fast, thenHoldForDuration: 0.1
            )
        }
        abandon(button("preset.1"), over: button("preset.2"))
        XCTAssertTrue(active.isSelected)
        abandon(mute, over: level)
        XCTAssertEqual(level.value as? String, before)
        XCTAssertEqual(mute.value as? String, "Unmuted")

        // The second tap used to disappear inside a scroll view. A double
        // tap should return to the starting state and five should flip it.
        mute.doubleTap()
        XCTAssertEqual(mute.value as? String, "Unmuted")
        mute.tap(withNumberOfTaps: 5, numberOfTouches: 1)
        XCTAssertEqual(mute.value as? String, "Muted")
        mute.tap(withNumberOfTaps: 5, numberOfTouches: 1)
        XCTAssertEqual(mute.value as? String, "Unmuted")
        XCTAssertTrue(active.isSelected)
        XCTAssertEqual(level.value as? String, before)
    }
    func testStageAndEditors() throws {
        landscape = true
        try start()
        snap("home")
        tap("MAC SETLISTS")
        snap("mac-sync")
        tap("DONE")
        tap("PLAY")
        XCTAssertTrue(app.buttons["Edit"].waitForExistence(timeout: 20))
        snap("stage")
        button("performance.edit").tap()
        snap("edit")
        button("edit.new").tap()
        snap("new-preset")
        tap("Cancel")
        tap("Grand piano")
        snap("channel")
        tap("Change")
        snap("plugins")
        tap("Cancel")
        tap("Close")
        app.buttons["edit.settings"].tap()
        snap("settings")
        tap("Done")
        tap("Perform")
        tap("Free")
        snap("free")
        tap("Free")
        rotateToPortrait()
        snap("portrait")
    }

    // MARK: - Channels, routing and controller learning

    private func openChannel() throws {
        try openPlayer()
        button("channel.1.edit").tap()
        button("channel.instrument")
    }

    func testChannelSetup() throws {
        try openChannel()
        snap("live-channel")
        button("channel.routing").tap()
        XCTAssertTrue(button("tab.MIDI").isSelected)
        snap("channel-midi")
        button("picker.MIDI input").tap()
        snap("channel-input")
        button("option.None").tap()
        button("tab.Sound").tap()
        XCTAssertTrue(button("channel.routing").label.contains("MIDI input off"))
        button("tab.MIDI").tap()
        button("picker.MIDI input").tap()
        button("option.All sources").tap()
        button("picker.MIDI channel").tap()
        button("option.Channel 2").tap()
        button("picker.Controller").tap()
        button("option.All sources").tap()
        XCTAssertEqual(button("picker.Controller").value as? String, "All sources")
        button("channel.learnCC").tap()
        XCTAssertTrue(button("channel.learnCC").label.contains("Stop"))
        button("channel.learnNote").tap()
        XCTAssertFalse(button("channel.learnCC").label.contains("Stop"))
        button("tab.Sound").tap()
        button("tab.MIDI").tap()
        XCTAssertFalse(button("channel.learnNote").label.contains("Stop"))
        button("editor.done").tap()
        button("channel.1.edit").tap()
        button("channel.routing").tap()
        XCTAssertEqual(button("picker.MIDI channel").value as? String, "Channel 2")
    }

    func testDisconnectedEquipmentKeepsSavedNames() throws {
        try openPlayer("offline")
        XCTAssertEqual(button("channel.1.edit").value as? String, "MIDI input offline")
        XCTAssertEqual(button("channel.2.edit").value as? String, "Audio input offline")
        snap("offline-stage")
        button("performance.edit").tap()
        let keyboard = button("edit.channel.1")
        let input = button("edit.channel.2")
        XCTAssertTrue((keyboard.value as? String ?? "").contains("MIDI input offline"))
        XCTAssertTrue((input.value as? String ?? "").contains("Audio input offline"))
        snap("offline")
        keyboard.tap()
        XCTAssertTrue(button("channel.routing").label.contains("MIDI input offline"))
        button("channel.routing").tap()
        let source = button("picker.MIDI input")
        XCTAssertEqual(source.value as? String, "Tour keyboard (offline)")
        snap("offline-midi")
        source.tap()
        XCTAssertTrue(button("option.Tour keyboard (offline)").isSelected)
        button("option.Tour keyboard (offline)").tap()
        XCTAssertEqual(button("picker.Controller").value as? String, "Stage pedals (offline)")
        XCTAssertEqual(button("picker.Control channel").value as? String, "Channel 3")
        button("editor.done").tap()
        input.tap()
        XCTAssertEqual(button("picker.Audio input").value as? String, "Studio interface (offline)")
        snap("offline-audio")
        button("picker.Audio input").tap()
        button("option.Studio interface (offline)").tap()
        XCTAssertEqual(button("picker.Audio input").value as? String, "Studio interface (offline)")
        button("editor.done").tap()
        button("preset.2.edit").tap()
        button("tab.MIDI").tap()
        XCTAssertEqual(button("picker.Trigger source").value as? String, "Stage pedals (offline)")
        button("editor.cancel").tap()
        XCTAssertTrue((keyboard.value as? String ?? "").contains("MIDI input offline"))
        keyboard.tap()
        button("tab.MIDI").tap()
        XCTAssertEqual(button("picker.MIDI input").value as? String, "Tour keyboard (offline)")
    }

    func testLearnedMIDIControlsReachTheStage() throws {
        try openPlayer("controller")
        button("channel.1.edit").tap()
        button("tab.MIDI").tap()
        button("channel.learnCC").tap()
        signal("cc")
        let controller = button("picker.Controller")
        expect(controller, "value == %@", "Foot controller")
        XCTAssertEqual(button("picker.Control channel").value as? String, "Channel 3")
        button("channel.learnNote").tap()
        signal("note")
        XCTAssertTrue(app.buttons["Clear Note"].waitForExistence(timeout: 4))
        snap("learned-controls")
        button("editor.done").tap()
        let level = app.descendants(matching: .any)["channel.1.level"]
        let activity = app.descendants(matching: .any)["performance.midi"]
        XCTAssertEqual(activity.label, "2 MIDI inputs")
        // XCTest polls predicates once per second. Send a short stream so
        // the one-second activity light is still on when the first poll lands.
        signal("cc")
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { self.signal("cc") }
        expect(activity, "value == %@", "Receiving")
        XCTAssertEqual(level.value as? String, "31%")
        signal("note")
        expect(level, "value == %@", "59%")
        expect(activity, "value == %@", "Idle")

        button("channel.1.edit").tap()
        button("tab.MIDI").tap()
        app.buttons["Clear Control change"].tap()
        XCTAssertEqual(button("picker.Control channel").value as? String, "Channel 3")
        button("editor.done").tap()

        button("performance.edit").tap()
        button("preset.2.edit").tap()
        button("tab.MIDI").tap()
        button("song.learn").tap()
        signal("preset")
        XCTAssertTrue(app.staticTexts["Note 36"].waitForExistence(timeout: 4))
        XCTAssertEqual(button("picker.Trigger source").value as? String, "Foot controller")
        XCTAssertEqual(button("picker.Trigger channel").value as? String, "Channel 3")
        snap("learned-preset")
        button("editor.done").tap()
        button("edit.perform").tap()
        XCTAssertTrue(button("preset.3").isSelected)
        signal("preset")
        let recalled = button("preset.2")
        let matched = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in recalled.isSelected }, object: recalled)
        XCTAssertEqual(XCTWaiter.wait(for: [matched], timeout: 4), .completed)
        snap("controller-recall")
    }

    func testToggleRowTapsDragsAndScrolling() throws {
        try openPlayer("settings")
        button("channel.2.edit").tap()
        let mute = app.switches["channel.mute"]
        XCTAssertTrue(mute.waitForExistence(timeout: 4))
        if !mute.isHittable { app.swipeUp() }
        XCTAssertTrue(mute.isHittable)
        let frame = mute.frame
        XCTAssertGreaterThanOrEqual(frame.height, 44)
        XCTAssertEqual(mute.value as? String, "0")

        // Include the switch, its label, the gap and both edges of the row.
        let thumbX = 1 - 24 / frame.width
        for (index, point) in [
            CGVector(dx: 0.5, dy: 0.5), CGVector(dx: thumbX, dy: 0.5),
            CGVector(dx: 0.12, dy: 0.5), CGVector(dx: 0.5, dy: 0.15),
            CGVector(dx: thumbX, dy: 0.93), CGVector(dx: 0.5, dy: 0.92),
            CGVector(dx: 0.12, dy: 0.05), CGVector(dx: thumbX, dy: 0.05)
        ].enumerated() {
            mute.coordinate(withNormalizedOffset: point).tap()
            XCTAssertEqual(mute.value as? String, index.isMultiple(of: 2) ? "1" : "0", "Tap at \(point)")
        }

        let edge = mute.coordinate(withNormalizedOffset: CGVector(dx: 1, dy: 0.5))
        let left = edge.withOffset(CGVector(dx: -48, dy: 0))
        let right = edge.withOffset(CGVector(dx: -14, dy: 0))
        left.press(forDuration: 0.1, thenDragTo: right)
        XCTAssertEqual(mute.value as? String, "1")
        let center = mute.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
        center.press(forDuration: 0.12, thenDragTo: center.withOffset(CGVector(dx: 2, dy: -140)))
        XCTAssertEqual(mute.value as? String, "1", "Scrolling over a row must not switch it")
        button("editor.done").tap()
        XCTAssertEqual(button("channel.2.mute").value as? String, "Muted")
    }

    func testChannelEditsReachTheStage() throws {
        try openPlayer("settings")
        button("channel.2.edit").tap()
        let name = app.textFields["channel.name"]
        XCTAssertTrue(name.waitForExistence(timeout: 3))
        focusField(name)
        name.typeText(" layer\n")
        // Wait for the sheet to settle before XCTest computes the slider's track.
        XCTAssertTrue(app.keyboards.firstMatch.waitForNonExistence(timeout: 5))
        let level = app.sliders["channel.volume"]
        level.adjust(toNormalizedSliderPosition: 0.3)
        let chosen = try XCTUnwrap(Int((level.value as? String ?? "").prefix { $0.isNumber }))
        snap("edited-level")
        let mute = app.switches["channel.mute"]
        XCTAssertEqual(mute.value as? String, "0")
        mute.tap()
        XCTAssertEqual(mute.value as? String, "1")
        button("tab.MIDI").tap()
        button("picker.MIDI input").tap()
        button("option.Stage keys").tap()
        for label in ["Scale filter", "ChordPad target", "Single note target"] {
            app.switches[label].tap()
        }
        button("picker.Octave shift").tap()
        button("option.+2").tap()
        button("picker.Controller").tap()
        button("option.Foot controller").tap()
        button("editor.done").tap()
        let liveLevel = app.descendants(matching: .any)["channel.2.level"]
        let amount = try XCTUnwrap(Int((liveLevel.value as? String ?? "").prefix { $0.isNumber }))
        snap("edited-stage")
        XCTAssertTrue((20...40).contains(chosen), "Chosen level \(chosen)")
        XCTAssertEqual(amount, chosen, accuracy: 1)
        XCTAssertTrue(button("channel.2.edit").label.lowercased().contains("layer"))
        XCTAssertEqual(button("channel.2.mute").value as? String, "Muted")
        button("channel.2.edit").tap()
        button("tab.MIDI").tap()
        XCTAssertEqual(button("picker.MIDI input").value as? String, "Stage keys")
        XCTAssertEqual(button("picker.Octave shift").value as? String, "+2")
        XCTAssertEqual(button("picker.Controller").value as? String, "Foot controller")
        XCTAssertEqual(app.switches["Scale filter"].value as? String, "0")
        XCTAssertEqual(app.switches["ChordPad target"].value as? String, "1")
        XCTAssertEqual(app.switches["Single note target"].value as? String, "1")
        snap("edited-routing")
    }

    func testMasterScaleAndPitchBend() throws {
        try openSettings()
        settings("Audio")
        let master = app.sliders["audio.master"]
        master.adjust(toNormalizedSliderPosition: 0.62)
        let adjusted = try XCTUnwrap(master.value as? String)
        XCTAssertTrue((56...68).contains(Int(adjusted.prefix { $0.isNumber }) ?? -1))
        settings("Scale & ChordPad")
        app.switches["settings.scaleFilter"].tap()
        XCTAssertEqual(app.switches["settings.scaleFilter"].value as? String, "0")
        button("picker.Chord channel").tap()
        button("option.Channel 8").tap()
        button("picker.Single note channel").tap()
        button("option.Channel 12").tap()
        settings("Expression")
        button("tab.3").tap()
        app.switches["Enabled"].tap()
        let pitch = app.switches["expression.pitch"]
        pitch.tap()
        XCTAssertEqual(pitch.value as? String, "1")
        let bend = app.switches["Bend down (vibrato)"]
        bend.tap()
        app.sliders["Bend range"].adjust(toNormalizedSliderPosition: 0.5)
        snap("pitch-bend")
        button("tab.4").tap()
        XCTAssertEqual(pitch.value as? String, "0")
        XCTAssertFalse(bend.exists)
        button("tab.3").tap()
        XCTAssertEqual(bend.value as? String, "1")
        settings("Audio")
        XCTAssertEqual(master.value as? String, adjusted)
        settings("Scale & ChordPad")
        XCTAssertEqual(button("picker.Chord channel").value as? String, "Channel 8")
        XCTAssertEqual(button("picker.Single note channel").value as? String, "Channel 12")
        button("editor.done").tap()
        let current = app.descendants(matching: .any)["performance.current"]
        XCTAssertTrue(current.label.contains("Off"), current.label)
    }

    // MARK: - Plugins, parameter mapping and load recovery

    func testMapParameter() throws {
        try openChannel()
        button("tab.Mapping").tap()
        button("mapping.add").tap()
        button("mapping.cc.74")
        snap("parameter-picker")
        if app.windows.firstMatch.frame.width < 690 {
            let strip = app.scrollViews.containing(.button, identifier: "mapping.cc.74").firstMatch
            let point = strip.coordinate(withNormalizedOffset: CGVector(dx: 0.12, dy: 0.5))
            point.press(forDuration: 0.01, thenDragTo: strip.coordinate(withNormalizedOffset: CGVector(dx: 0.6, dy: 0.5)))
        }
        button("mapping.cc.11").tap()
        let parameter = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH 'parameter.'")).firstMatch
        XCTAssertTrue(parameter.waitForExistence(timeout: 4))
        parameter.tap()
        button("mapping.remove.11")
        XCTAssertFalse(app.buttons["mapping.remove.74"].exists)
        snap("parameter-map")
        button("mapping.remove.11").tap()
        XCTAssertFalse(app.buttons["mapping.remove.11"].exists)
    }

    func testSameNameEffectsKeepTheirType() throws {
        try openPlayer("variants")
        button("channel.1.edit").tap()
        let openPicker = {
            self.button("channel.addEffect").tap()
            let field = self.app.textFields["search.query"]
            self.focusField(field)
            field.typeText("twin delays\n")
        }
        openPicker()
        let audio = app.buttons["Twin delays · Audio effect, Keyframe Test"]
        let music = app.buttons["Twin delays · Music effect, Keyframe Test"]
        XCTAssertTrue(audio.waitForExistence(timeout: 5))
        XCTAssertTrue(music.exists)
        XCTAssertNotEqual(audio.identifier, music.identifier)
        snap("effect-variants")
        music.tap()
        let first = button("effect.2.bypass")
        XCTAssertEqual(first.label, "Bypass Twin delays · Music effect")
        openPicker()
        audio.tap()
        let second = button("effect.3.bypass")
        XCTAssertEqual(second.label, "Bypass Twin delays · Audio effect")
        first.tap()
        XCTAssertEqual(first.value as? String, "Bypassed")
        XCTAssertEqual(second.value as? String, "On")
        button("effect.3.remove").tap()
        XCTAssertTrue(app.alerts.staticTexts.matching(NSPredicate(format: "label CONTAINS 'Twin delays · Audio effect'")).firstMatch.exists)
        app.alerts.buttons["Remove"].tap()
        XCTAssertTrue(second.waitForNonExistence(timeout: 4))
        XCTAssertEqual(first.value as? String, "Bypassed")
    }

    func testPluginAndEffects() throws {
        try openChannel()
        button("channel.instrument").tap()
        let field = app.textFields["search.query"]
        focusField(field)
        field.typeText("Apple")
        button("search.clear").tap()
        field.typeText("NoMatchingInstrument\n")
        XCTAssertTrue(button("plugins.clear").isEnabled)
        snap("plugins-filtered")
        button("plugins.clear").tap()
        let plugin = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH 'plugin.'")).firstMatch
        XCTAssertTrue(plugin.waitForExistence(timeout: 3))
        tap("Cancel")
        let bypass = button("effect.1.bypass")
        bypass.tap()
        XCTAssertEqual(bypass.value as? String, "Bypassed")
        bypass.tap()
        button("effect.1.remove").tap()
        app.alerts.buttons["Cancel"].tap()
        button("effect.1.controls").tap()
        snap("effect-controls")
        button("effect.learn").tap()
        XCTAssertEqual(button("effect.learn").label, "Stop listening")
        button("effect.learn").tap()
        button("editor.cancel").tap()
        button("channel.addEffect").tap()
        snap("effects")
        XCTAssertTrue(plugin.waitForExistence(timeout: 4))
        plugin.tap()
        XCTAssertTrue(app.buttons["effect.2.remove"].waitForExistence(timeout: 8))
        button("effect.2.remove").tap()
        app.alerts.buttons["Remove"].tap()
        XCTAssertFalse(app.buttons["effect.2.remove"].exists)
    }

    func testSkipStalledPluginAndRetryFromStage() throws {
        try start("slow")
        button("home.play").tap()
        let skip = button("loading.skip")
        snap("loading")
        skip.tap()
        let warning = button("channel.retry")
        XCTAssertTrue(warning.label.contains("Delay"))
        snap("stage-retry")
        warning.tap()
        XCTAssertTrue(warning.waitForNonExistence(timeout: 6))
        button("channel.1.edit").tap()
        XCTAssertEqual(button("effect.1.bypass").value as? String, "On")
        XCTAssertFalse(app.buttons["plugin.retry"].exists)
    }

    func testFailedPluginAndRetryInChannel() throws {
        try openPlayer("missing")
        button("channel.retry")
        button("channel.1.edit").tap()
        let retry = button("plugin.retry")
        snap("channel-retry")
        retry.tap()
        XCTAssertTrue(retry.waitForNonExistence(timeout: 6))
        button("effect.1.bypass").tap()
        XCTAssertEqual(button("effect.1.bypass").value as? String, "Bypassed")
        button("editor.done").tap()
        button("performance.edit")
        XCTAssertFalse(app.buttons["channel.retry"].exists)
    }

    func testUnreadableSoundCanBeReplaced() throws {
        try openPlayer("unreadable")
        snap("stage-default")
        button("channel.1.edit").tap()
        let replace = button("plugin.useCurrent")
        snap("plugin-default")
        replace.tap()
        XCTAssertTrue(replace.waitForNonExistence(timeout: 5))
        button("editor.done").tap()
        button("channel.1.edit").tap()
        button("channel.instrument")
        XCTAssertFalse(app.buttons["plugin.useCurrent"].exists)
    }

    func testChoosingAnotherInstrumentWhileTheFirstLoads() throws {
        try openPlayer("replace")
        button("channel.1.edit").tap()
        button("channel.instrument").tap()
        tap("AUMIDISynth")
        let pending = app.descendants(matching: .any)["instrument.loading"]
        XCTAssertTrue(pending.waitForExistence(timeout: 3))
        XCTAssertTrue(pending.label.contains("AUMIDISynth"))
        snap("instrument-pending")
        button("channel.instrument").tap()
        tap("AUSampler")
        XCTAssertTrue(pending.waitForNonExistence(timeout: 8))
        XCTAssertTrue(button("channel.instrumentEditor").label.contains("AUSampler"))
        signal("finish-synth")
        XCTAssertFalse(app.alerts["Plugin"].waitForExistence(timeout: 3),
                       "A superseded request must not report a failure for the new instrument.")
        button("editor.done").tap()
        button("channel.1.edit").tap()
        XCTAssertTrue(button("channel.instrumentEditor").label.contains("AUSampler"))
        XCTAssertEqual(button("effect.1.bypass").value as? String, "On")
    }

    func testFailedInstrumentChangeKeepsThePreviousSound() throws {
        try openPlayer("replace")
        button("channel.1.edit").tap()
        let editor = button("channel.instrumentEditor")
        let previous = editor.label
        button("channel.instrument").tap()
        tap("AUMIDISynth")
        XCTAssertTrue(app.descendants(matching: .any)["instrument.loading"].waitForExistence(timeout: 4))
        signal("finish-synth")
        let warning = app.alerts["Plugin"]
        XCTAssertTrue(warning.waitForExistence(timeout: 5))
        XCTAssertTrue(warning.staticTexts.matching(NSPredicate(format: "label CONTAINS 'AUMIDISynth'")).firstMatch.exists)
        XCTAssertTrue(warning.staticTexts.matching(NSPredicate(format: "label CONTAINS 'Sampler is still selected'")).firstMatch.exists)
        snap("instrument-failed")
        warning.buttons["OK"].tap()
        XCTAssertTrue(editor.isEnabled)
        XCTAssertEqual(editor.label, previous)
        button("editor.done").tap()
        button("channel.1.edit").tap()
        XCTAssertEqual(editor.label, previous)
    }

    func testPendingInsert() throws {
        try openPlayer("insert")
        button("channel.1.edit").tap()
        button("channel.addEffect").tap()
        let plugin = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH 'plugin.'")).firstMatch
        XCTAssertTrue(plugin.waitForExistence(timeout: 4))
        plugin.tap()
        let pending = app.descendants(matching: .any)["effect.loading"]
        XCTAssertTrue(pending.waitForExistence(timeout: 3))
        snap("insert")
        XCTAssertTrue(app.buttons["effect.1.remove"].waitForExistence(timeout: 10))
        XCTAssertFalse(pending.exists)
    }

    func testCancelStalledPluginEditor() throws {
        try openPlayer("stalled-editor")
        button("channel.1.edit").tap()
        let editor = button("channel.instrumentEditor")
        editor.tap()
        XCTAssertTrue(editor.label.contains("Cancel"))
        snap("cancel-editor")
        editor.tap()
        XCTAssertTrue(editor.label.hasPrefix("Open"))
        signal("editor-unavailable")
        XCTAssertFalse(app.alerts["Plugin"].waitForExistence(timeout: 0.7))

        editor.tap()
        button("tab.MIDI").tap()
        button("tab.Sound").tap()
        XCTAssertTrue(editor.label.hasPrefix("Open"))
        signal("editor-unavailable")
        XCTAssertFalse(app.alerts["Plugin"].waitForExistence(timeout: 0.7))

        editor.tap()
        XCTAssertTrue(editor.label.contains("Cancel"))
        signal("editor-unavailable")
        XCTAssertTrue(app.alerts["Plugin"].waitForExistence(timeout: 3))
        XCTAssertTrue(app.alerts.staticTexts.matching(NSPredicate(format: "label CONTAINS 'custom editor'")).firstMatch.exists)
        snap("plugin-no-editor")
        app.alerts.buttons["OK"].tap()
        XCTAssertTrue(editor.label.hasPrefix("Open"))
        button("editor.done").tap()
        XCTAssertTrue(button("performance.panic").isHittable)
    }

    func testPluginEditorAndSavedControls() throws {
        try openChannel()
        button("channel.instrumentEditor").tap()
        if app.alerts["Plugin"].waitForExistence(timeout: 3) {
            XCTAssertTrue(app.alerts.staticTexts.matching(NSPredicate(format: "label CONTAINS 'custom editor'")).firstMatch.exists)
            snap("plugin-no-editor")
            app.alerts.buttons["OK"].tap()
        } else {
            XCTAssertTrue(app.staticTexts["Sampler"].waitForExistence(timeout: 5))
            snap("plugin-editor")
            button("editor.done").tap()
        }
        button("effect.1.controls").tap()
        button("picker.Effect parameter").tap()
        button("option.None").tap()
        XCTAssertFalse(button("editor.done").isEnabled)
        let bypass = app.switches["effect.controlBypass"]
        XCTAssertTrue(bypass.waitForExistence(timeout: 3))
        bypass.tap()
        button("editor.done").tap()
        button("effect.1.controls").tap()
        app.swipeUp()
        let remove = button("effect.deleteBinding")
        XCTAssertTrue(remove.label.contains("Delay"))
        snap("saved-controls")
        remove.tap()
        app.alerts.buttons["Cancel"].tap()
        remove.tap()
        app.alerts.buttons["Delete"].tap()
        XCTAssertTrue(remove.waitForNonExistence(timeout: 4))
        button("editor.cancel").tap()
    }

    // MARK: - Preset editing and recall

    func testLiveValuesStayUntilRecall() throws {
        try openPlayer()
        let banner = app.descendants(matching: .any)["performance.current"]
        XCTAssertTrue(banner.label.contains("E flat Major") && banner.label.contains("82"), banner.label)
        button("performance.edit").tap()
        button("preset.3.edit").tap()
        button("song.key.G").tap()
        if !app.buttons["song.tempo.100"].exists { app.swipeUp(velocity: .slow) }
        button("song.tempo.100").tap()
        button("tab.Mix").tap()
        app.switches["mix.1.recall"].tap()
        app.switches["mix.1.mute"].tap()
        button("editor.done").tap()
        XCTAssertTrue(banner.label.contains("E flat Major") && banner.label.contains("82"), banner.label)
        XCTAssertTrue(banner.label.contains("Tap a preset"), banner.label)
        let pad = button("preset.3")
        XCTAssertFalse(pad.isSelected)
        XCTAssertEqual(pad.value as? String, "Tap to apply")
        XCTAssertTrue(pad.label.contains("100 BPM"))
        button("edit.perform").tap()
        XCTAssertEqual(button("channel.1.mute").value as? String, "Unmuted")
        snap("pending-recall")
        pad.tap()
        XCTAssertTrue(pad.isSelected)
        XCTAssertTrue(banner.label.contains("G") && banner.label.contains("100"), banner.label)
        XCTAssertFalse(banner.label.contains("Tap a preset"))
        XCTAssertEqual(button("channel.1.mute").value as? String, "Muted")
        snap("applied-recall")
    }

    func testPresetAndMixRecall() throws {
        try openPlayer("settings")
        button("performance.edit").tap()
        button("preset.1.edit").tap()
        button("song.key.G").tap()
        button("song.scale.Minor").tap()
        app.switches["song.transpose"].tap()
        XCTAssertEqual(button("song.play.D♭").label, "Play in D flat")
        button("song.play.D").tap()
        if !app.buttons["song.filter.Block"].exists { app.swipeUp(velocity: .slow) }
        button("song.filter.Block").tap()
        if !app.buttons["song.tempo.100"].exists { app.swipeUp(velocity: .slow) }
        button("song.tempo.100").tap()
        button("song.bpm.up").tap()
        snap("preset")
        button("tab.ChordPad").tap()
        button("song.chordMode.Strum").tap()
        button("song.noteCount.5").tap()
        app.sliders["song.strum"].adjust(toNormalizedSliderPosition: 0.7)
        snap("preset-strum")
        button("song.chordMode.Arp").tap()
        button("song.rate.1/16").tap()
        button("picker.Pattern").tap()
        button("option.Down").tap()
        snap("preset-arp")
        button("tab.Mix").tap()
        app.switches["mix.1.recall"].tap()
        app.sliders["mix.1.level"].adjust(toNormalizedSliderPosition: 0.4)
        app.switches["mix.1.mute"].tap()
        app.switches["mix.1.effect.1"].tap()
        snap("preset-mix")
        button("editor.done").tap()
        XCTAssertTrue(button("preset.3").isSelected)
        button("edit.perform").tap()
        XCTAssertEqual(button("channel.1.mute").value as? String, "Unmuted")
        button("preset.1").tap()
        XCTAssertEqual(button("channel.1.mute").value as? String, "Muted")
        XCTAssertTrue(button("preset.1").label.contains("101 BPM"))
        snap("preset-recalled")
        button("channel.1.edit").tap()
        XCTAssertEqual(button("effect.1.bypass").value as? String, "Bypassed")
        button("editor.done").tap()
        button("performance.edit").tap()
        button("preset.1.edit").tap()
        XCTAssertTrue(button("song.key.G").isSelected)
        if !app.buttons["song.play.D"].exists { app.swipeUp(velocity: .slow) }
        XCTAssertTrue(button("song.play.D").isSelected)
        button("tab.ChordPad").tap()
        XCTAssertEqual(button("picker.Pattern").value as? String, "Down")
    }

    func testExternalMIDIEditor() throws {
        try openPlayer("settings")
        button("performance.edit").tap()
        button("preset.2.edit").tap()
        button("tab.MIDI").tap()
        button("picker.Trigger source").tap()
        button("option.Foot controller").tap()
        button("picker.Trigger channel").tap()
        snap("trigger-channel")
        button("option.Channel 4").tap()
        button("song.learn").tap()
        snap("preset-midi-learn")
        button("song.addMessage").tap()
        XCTAssertTrue(button("message.type.Program change").isSelected)
        XCTAssertFalse(app.sliders["message.data2"].exists)
        button("message.data1.up").tap()
        button("message.type.Note on").tap()
        button("message.data2.down").tap()
        snap("message-note")
        button("message.type.Note off").tap()
        button("message.type.Control change").tap()
        button("message.preset.6").tap()
        snap("message-helix")
        button("editor.done").tap()
        XCTAssertTrue(button("song.message.1").label.contains("CC 69 = 5"))
        XCTAssertEqual(button("song.learn").label, "Learn note")
        button("song.message.1").tap()
        app.buttons["message.stomp.FS3"].tap()
        button("editor.done").tap()
        XCTAssertTrue(button("song.message.1").label.contains("CC 51 = 127"))
        snap("preset-midi")
        button("editor.done").tap()
        button("preset.2.edit").tap()
        button("tab.MIDI").tap()
        XCTAssertEqual(button("picker.Trigger channel").value as? String, "Channel 4")
        button("song.removeMessage.1").tap()
        XCTAssertFalse(app.buttons["song.message.1"].exists)
        button("editor.cancel").tap()
        button("preset.2.edit").tap()
        button("tab.MIDI").tap()
        XCTAssertTrue(button("song.message.1").label.contains("CC 51 = 127"))
    }

    func testDefaultNameAndBlankNameWhenCreatingAPreset() throws {
        try openPlayer("empty")
        button("performance.addSounds").tap()
        button("edit.new").tap()
        let field = app.textFields["song.name"]
        XCTAssertTrue(field.waitForExistence(timeout: 4))
        XCTAssertEqual(field.placeholderValue, "New Preset")
        XCTAssertTrue(button("editor.done").isEnabled)
        button("editor.done").tap()
        XCTAssertTrue(button("preset.2").label.contains("New Preset"))
        button("preset.2.edit").tap()
        XCTAssertEqual(field.value as? String, "New Preset")
        button("editor.cancel").tap()
        button("edit.new").tap()
        focusField(field)
        XCTAssertEqual(field.placeholderValue, "New Preset")
        XCTAssertTrue(button("editor.done").isEnabled)
        field.typeText(" ")
        XCTAssertFalse(button("editor.done").isEnabled)
        button("editor.cancel").tap()
        XCTAssertFalse(app.buttons["preset.3"].exists)
    }

    func testCreateCancelAndDeletePreset() throws {
        try openPlayer("empty")
        button("performance.addSounds").tap()
        button("edit.new").tap()
        let name = app.textFields["song.name"]
        focusField(name)
        name.typeText("Encore\n")
        // The return key advances to Song name, even if the keyboard covered it.
        app.textFields["song.title"].typeText("River\n")
        XCTAssertTrue(app.keyboards.firstMatch.waitForNonExistence(timeout: 4))
        XCTAssertEqual(button("song.key.E♭").label, "Sounding key E flat")
        button("song.key.E♭").tap()
        let tempo = app.switches["song.tempo"]
        tempo.tap()
        XCTAssertEqual(tempo.value as? String, "1")
        button("song.tempo.80").tap()
        button("tab.Mix").tap()
        snap("preset-empty-mix")
        button("editor.done").tap()
        let pad = button("preset.2")
        XCTAssertEqual(pad.label, "River, Encore, E flat Major, 80 BPM")
        button("preset.2.edit").tap()
        button("song.delete").tap()
        app.alerts.buttons["Cancel"].tap()
        button("song.delete").tap()
        app.alerts.buttons["Delete preset"].tap()
        XCTAssertFalse(app.buttons["preset.2"].exists)
    }

    // MARK: - Mac setlists and delivery

    func testMacSoundChecksAreOptInForOneVisit() throws {
        try start("paired")
        button("home.sync").tap()
        button("sync.sounds").tap()
        let toggle = app.switches["sounds.checks"]
        XCTAssertTrue(toggle.waitForExistence(timeout: 12))
        XCTAssertEqual(toggle.value as? String, "0")
        XCTAssertTrue(button("sounds.scan").exists)
        toggle.coordinate(withNormalizedOffset: CGVector(dx: 0.95, dy: 0.5)).tap()
        XCTAssertTrue(app.buttons["sounds.scan"].waitForNonExistence(timeout: 4))
        XCTAssertEqual(toggle.value as? String, "1")
        snap("paired-sound-check")
        toggle.tap()
        XCTAssertTrue(app.buttons["sounds.scan"].waitForExistence(timeout: 4))
        XCTAssertEqual(toggle.value as? String, "0")
        toggle.tap()
        XCTAssertTrue(app.buttons["sounds.scan"].waitForNonExistence(timeout: 4))
        button("editor.done").tap()
        button("sync.sounds").tap()
        XCTAssertTrue(toggle.waitForExistence(timeout: 6))
        XCTAssertEqual(toggle.value as? String, "0")
        XCTAssertTrue(button("sounds.scan").isEnabled)
        button("editor.done").tap()
        button("editor.done").tap()
        XCTAssertTrue(button("home.sync").isHittable)
    }

    func testPairAndCancel() throws {
        try start("empty")
        button("home.sync").tap()
        button("sync.pair").tap()
        XCTAssertTrue(app.staticTexts["sync.code"].exists)
        button("sync.copy").tap()
        XCTAssertEqual(button("sync.copy").label, "Copied")
        button("sync.cancel").tap()
        XCTAssertFalse(app.staticTexts["sync.code"].exists)
        button("sync.pair").tap()
        button("editor.done").tap()
        button("home.sync").tap()
        XCTAssertTrue(button("sync.pair").isEnabled)
    }

    func testForgetMac() throws {
        try start("paired")
        button("home.sync").tap()
        let studio = app.buttons["Forget Studio Mac"]
        XCTAssertTrue(studio.waitForExistence(timeout: 5))
        snap("paired")
        studio.tap()
        app.alerts.buttons["Cancel"].tap()
        XCTAssertTrue(studio.exists)
        studio.tap()
        snap("forget")
        app.alerts.buttons["Forget"].tap()
        XCTAssertTrue(studio.waitForNonExistence(timeout: 4))
        button("editor.done").tap()
        button("home.sync").tap()
        XCTAssertTrue(app.buttons["Forget Stage Mac"].waitForExistence(timeout: 5))
        XCTAssertFalse(studio.exists)
    }

    func testDeliveryKeepsLiveControlsInPlace() throws {
        app.launchArguments += ["-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityL"]
        try openPlayer("delivery")
        let panic = button("performance.panic")
        let fader = app.descendants(matching: .any)["channel.1.level"]
        let initial = (panic.frame, fader.frame)
        let saved = try XCTUnwrap(fader.value as? String)
        signal("deliver")
        let notice = app.staticTexts["sync.arrival"]
        XCTAssertTrue(notice.waitForExistence(timeout: 6))
        snap("delivery")
        XCTAssertTrue(notice.label.contains("Candlelight"), notice.label)
        XCTAssertTrue(button("preset.3").isSelected)
        XCTAssertEqual(fader.value as? String, saved)
        XCTAssertEqual(panic.frame, initial.0)
        XCTAssertEqual(fader.frame, initial.1)
        button("performance.edit").tap()
        button("edit.settings").tap()
        settings("Mac setlists")
        let open = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH 'sync.open.'")).firstMatch
        XCTAssertTrue(open.waitForExistence(timeout: 6))
        open.tap()
        snap("keep-current-set")
        XCTAssertTrue(app.alerts.buttons["Cancel"].isHittable)
        XCTAssertTrue(app.alerts.buttons["Open setlist"].isHittable)
        app.alerts.buttons["Cancel"].tap()
        button("editor.done").tap()
        button("edit.perform").tap()
        XCTAssertFalse(notice.exists)
        XCTAssertTrue(button("preset.3").isSelected)
        XCTAssertEqual(fader.value as? String, saved)
    }

    func testShowPreparedOnMacReachesTheStage() throws {
        // Saved by the Mac CLI against this scenario's actual AU inventory.
        // Keep the transport in a temporary folder instead of a user's iCloud account.
        app.launchEnvironment["KEYFRAME_UI_LIBRARY"] = UUID().uuidString
        let fixture = try XCTUnwrap(Bundle(for: Self.self).url(forResource: "FridaySoundcheck", withExtension: "json"))
        app.launchEnvironment["KEYFRAME_UI_PACKAGE"] = try String(contentsOf: fixture, encoding: .utf8)
        try start("mac-show")
        XCTAssertTrue(button("home.play").label.contains("Sunday morning"))
        button("home.sync").tap()
        let open = app.buttons["Open Friday soundcheck"]
        XCTAssertTrue(open.waitForExistence(timeout: 12), app.debugDescription)
        snap("friday-received")
        open.tap()
        app.alerts.buttons["Open setlist"].tap()
        XCTAssertTrue(app.buttons["performance.edit"].waitForExistence(timeout: 20))
        let level = app.descendants(matching: .any)["channel.1.level"]
        let intro = button("preset.1")
        let chorus = button("preset.2")
        let refrain = button("preset.3")
        if UIDevice.current.userInterfaceIdiom == .pad {
            let split = app.descendants(matching: .any)["performance.split"].frame
            if split.height >= 400 {
                let bank = intro.frame.union(chorus.frame).union(refrain.frame)
                XCTAssertEqual(bank.midY, split.midY, accuracy: 1, "A short set should sit beside the mixer")
                XCTAssertLessThanOrEqual(bank.maxX, split.minX + 1)
                XCTAssertTrue(intro.isHittable && chorus.isHittable && refrain.isHittable)
            }
        }
        XCTAssertTrue(intro.isSelected && intro.label.contains("River") && intro.label.contains("Intro"), intro.label)
        XCTAssertTrue(chorus.label.contains("Chorus") && chorus.label.contains("68 BPM"), chorus.label)
        XCTAssertTrue(refrain.label.contains("Skylark") && refrain.label.contains("112 BPM") && refrain.label.contains("D flat Major, play in C Major"), refrain.label)
        XCTAssertEqual(level.value as? String, "50%")
        XCTAssertEqual(button("channel.2.mute").value as? String, "Muted")
        XCTAssertTrue(app.buttons["channel.3.edit"].label.contains("Sampler"))
        XCTAssertEqual(app.buttons["channel.3.mute"].value as? String, "Muted")

        func hit() throws -> Float {
            signal("keys-on")
            let output = try peak()
            signal("keys-up")
            _ = try peak()
            XCTAssertLessThan(try peak(), 0.0001)
            return output
        }
        let soft = try hit()
        XCTAssertGreaterThan(soft, 0.01)

        chorus.tap()
        XCTAssertEqual(level.value as? String, "90%")
        let loud = try hit()
        XCTAssertGreaterThan(loud, soft * 2)
        refrain.tap()
        XCTAssertTrue(refrain.isSelected)
        XCTAssertEqual(button("channel.1.mute").value as? String, "Muted")
        XCTAssertEqual(app.buttons["channel.3.mute"].value as? String, "Unmuted")
        XCTAssertEqual(app.descendants(matching: .any)["channel.3.level"].value as? String, "75%")
        let solo = try hit()
        XCTAssertGreaterThan(solo, 0.01)
        print("Mac package peaks. Intro \(soft), Chorus \(loud), Refrain \(solo)")
        intro.tap()
        XCTAssertEqual(level.value as? String, "50%")
        XCTAssertEqual(app.buttons["channel.3.mute"].value as? String, "Muted")
        XCTAssertEqual(try hit(), soft, accuracy: 0.01)

        // Rehearse the same show without any further connection or package.
        // This launch reads the files created by the importer above.
        sendToBackground()
        app.terminate()
        app.launchEnvironment.removeValue(forKey: "KEYFRAME_UI_PACKAGE")
        app.launchEnvironment["KEYFRAME_UI_PROBE"] = "keyboard"
        try start("restore")
        XCTAssertTrue(button("home.play").label.contains("Friday soundcheck"))
        button("home.play").tap()
        XCTAssertTrue(app.buttons["performance.edit"].waitForExistence(timeout: 20))
        XCTAssertTrue(button("preset.1").isSelected)
        XCTAssertEqual(level.value as? String, "50%")
        XCTAssertEqual(try hit(), soft, accuracy: 0.01)
        snap("friday-reopened")
        button("preset.3").tap()
        XCTAssertTrue(button("preset.3").isSelected)
        XCTAssertEqual(button("channel.1.mute").value as? String, "Muted")
        XCTAssertEqual(app.buttons["channel.3.mute"].value as? String, "Unmuted")
        XCTAssertEqual(try hit(), solo, accuracy: 0.01)
        snap("friday-refrain")
    }

    func testReceiveAndOpen() throws {
        try start("sync")
        XCTAssertTrue(app.buttons["home.sync"].waitForExistence(timeout: 5))
        XCTAssertTrue(button("home.play").label.contains("Sunday morning"))
        button("home.sync").tap()
        let open = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH 'sync.open.'")).firstMatch
        XCTAssertTrue(open.waitForExistence(timeout: 6))
        snap("received")
        open.tap()
        snap("open-setlist")
        let confirm = app.alerts.buttons["Open setlist"]
        XCTAssertTrue(confirm.isHittable)
        confirm.tap()
        XCTAssertTrue(app.buttons["performance.edit"].waitForExistence(timeout: 8))
        XCTAssertTrue(button("preset.1").label.contains("River"))
        snap("imported")
    }

    // MARK: - Startup, recovery and device changes

    func testBackgroundAndRelaunchKeepTheShow() throws {
        app.launchEnvironment["KEYFRAME_UI_LIBRARY"] = UUID().uuidString
        try openPlayer()
        button("preset.2").tap()
        let level = app.descendants(matching: .any)["channel.1.level"]
        let mute = button("channel.1.mute")
        level.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.6)).tap()
        let savedLevel = try XCTUnwrap(level.value as? String)
        XCTAssertNotEqual(savedLevel, "82%")
        mute.tap()
        XCTAssertEqual(mute.value as? String, "Muted")
        button("performance.free").tap()
        button("performance.raise").tap()
        button("performance.mixer").tap()
        let current = app.descendants(matching: .any)["performance.current"]
        let header = current.label
        XCTAssertTrue(header.contains("Verse 1") && header.contains("Free"), header)

        sendToBackground()
        app.activate()
        XCTAssertEqual(current.label, header)
        XCTAssertFalse(app.buttons["channel.1.mute"].exists)
        app.terminate()

        // The second process reads the actual files from the first. It creates no presets.
        try start("restore")
        XCTAssertTrue(button("home.play").label.contains("Sunday morning"))
        button("home.play").tap()
        XCTAssertTrue(app.buttons["performance.edit"].waitForExistence(timeout: 20))
        XCTAssertTrue(button("preset.2").isSelected)
        XCTAssertEqual(current.label, header)
        XCTAssertFalse(app.buttons["channel.1.mute"].exists)
        button("performance.mixer").tap()
        XCTAssertEqual(button("channel.1.mute").value as? String, "Muted")
        XCTAssertEqual(level.value as? String, savedLevel)
        XCTAssertTrue(button("channel.1.edit").label.contains("Grand piano"))
        snap("relaunched")
    }

    func testRecoverLastReadableShow() throws {
        try start("recovery")
        XCTAssertTrue(button("home.play").label.contains("Recovered show"))
        button("home.play").tap()
        let notice = app.alerts["Session Recovery"]
        XCTAssertTrue(notice.waitForExistence(timeout: 8))
        XCTAssertTrue(notice.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", "previous version was restored")).firstMatch.exists)
        snap("recovery")
        notice.buttons["OK"].tap()
        XCTAssertTrue(button("performance.edit").isHittable)
        XCTAssertTrue(button("preset.1").isSelected)
        button("performance.panic").tap()
        XCTAssertFalse(app.alerts.firstMatch.exists)
    }

    func testSlowAudioStartCanReturnHomeBeforeTheOutputIsReady() throws {
        try start("slow-start")
        button("home.play").tap()
        let back = button("startup.back")
        snap("starting-audio")
        back.tap()
        let play = button("home.play")
        signal("output-ready")
        button("home.sync").tap()
        button("editor.done").tap()
        XCTAssertFalse(app.buttons["performance.edit"].exists)
        play.tap()
        XCTAssertTrue(back.waitForExistence(timeout: 4), "An abandoned startup must not open the player")
        signal("output-ready")
        XCTAssertTrue(app.buttons["performance.edit"].waitForExistence(timeout: 10))
        XCTAssertTrue(button("preset.3").isSelected)
        button("performance.panic").tap()
    }

    func testMIDIStartupFailureIsNotAnEmptyDeviceList() throws {
        try openPlayer("midi-unavailable")
        let status = app.descendants(matching: .any)["performance.midi"]
        XCTAssertEqual(status.label, "MIDI unavailable")
        button("preset.2").tap()
        XCTAssertTrue(button("preset.2").isSelected)
        button("performance.panic").tap()
        button("channel.1.mute").tap()
        XCTAssertEqual(button("channel.1.mute").value as? String, "Muted")
        snap("midi-unavailable")

        func checkWarning(_ control: String) {
            let error = app.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", "(-304)")).firstMatch
            XCTAssertTrue(error.waitForExistence(timeout: 4))
            XCTAssertFalse(button(control).isEnabled)
        }
        button("channel.1.edit").tap()
        button("channel.routing").tap()
        checkWarning("channel.learnCC")
        XCTAssertFalse(button("channel.learnNote").isEnabled)
        button("editor.done").tap()
        button("performance.edit").tap()
        button("preset.2.edit").tap()
        button("tab.MIDI").tap()
        checkWarning("song.learn")
        button("editor.done").tap()
        button("edit.settings").tap()
        settings("MIDI input")
        checkWarning("settings.learn")
        XCTAssertTrue(button("settings.panic").isEnabled)
        snap("midi-failure-input")
        settings("MIDI output")
        checkWarning("output.scan")
        snap("midi-failure-output")
    }

    func testMicrophoneAccessDoesNotBlockTheMixer() throws {
        try openPlayer("routes")
        let channel = button("channel.2.edit")
        let track = app.descendants(matching: .any)["channel.2.level"]
        let before = track.frame
        let value = try XCTUnwrap(track.value as? String)
        let notice = app.descendants(matching: .any)["audio.permission"]
        let feedback = app.descendants(matching: .any)["audio.feedback"]
        signal("no-mic")
        XCTAssertTrue(notice.waitForExistence(timeout: 4))
        XCTAssertTrue(notice.label.contains("Privacy & Security"))
        XCTAssertEqual(channel.value as? String, "Mic access off")
        XCTAssertEqual(track.frame, before)
        XCTAssertEqual(button("channel.2.mute").value as? String, "Unmuted")
        snap("access-play")
        try inspectAccessibility("microphone access")
        let first = button("channel.1.mute")
        first.tap()
        XCTAssertEqual(first.value as? String, "Muted")
        first.tap()
        button("performance.panic").tap()
        channel.tap()
        let help = app.descendants(matching: .any)["channel.inputWarning"]
        XCTAssertTrue(help.waitForExistence(timeout: 3))
        XCTAssertTrue(help.label.contains("Microphone access is off"))
        snap("access-channel")
        button("editor.done").tap()
        button("performance.edit").tap()
        XCTAssertTrue((button("edit.channel.2").value as? String)?.contains("Mic access off") == true)
        button("edit.settings").tap()
        settings("Audio")
        let status = app.descendants(matching: .any)["settings.inputWarning"]
        XCTAssertTrue(status.waitForExistence(timeout: 3))
        XCTAssertTrue(status.label.contains("Privacy & Security"))
        snap("access-settings")
        button("editor.done").tap()
        button("edit.perform").tap()
        // Approval alone does not defeat the feedback guard on a speaker route.
        signal("speaker")
        XCTAssertTrue(notice.exists)
        signal("allow-mic")
        XCTAssertTrue(feedback.waitForExistence(timeout: 4))
        XCTAssertFalse(notice.exists)
        signal("headphones")
        XCTAssertTrue(feedback.waitForNonExistence(timeout: 4))
        XCTAssertEqual(track.frame, before)
        XCTAssertEqual(track.value as? String, value)
        XCTAssertEqual(channel.value as? String, "Audio input")
        XCTAssertEqual(button("channel.2.mute").value as? String, "Unmuted")
        XCTAssertTrue(button("preset.3").isSelected)
    }

    func testAudioWarningsAndRecovery() throws {
        try openPlayer("routes")
        let status = app.descendants(matching: .any)["audio.status"]
        let notice = app.descendants(matching: .any)["audio.feedback"]
        let track = app.descendants(matching: .any)["channel.2.level"]
        let frame = track.frame
        let panic = button("performance.panic").frame
        signal("speaker")
        XCTAssertTrue(notice.waitForExistence(timeout: 4))
        XCTAssertEqual(track.frame, frame)
        XCTAssertEqual(button("channel.2.mute").value as? String, "Unmuted")
        snap("feedback-route")
        try inspectAccessibility("feedback warning")
        signal("headphones")
        XCTAssertTrue(notice.waitForNonExistence(timeout: 3))

        for (event, reason, action) in [("unplug", "Stage interface disconnected", "Resume"),
                                        ("interrupt", "Audio interrupted", "Resume"),
                                        ("failed", "Audio couldn’t start", "Retry")] {
            signal(event)
            XCTAssertTrue(status.waitForExistence(timeout: 3))
            XCTAssertTrue(status.label.contains(reason), status.label)
            if event == "unplug" { XCTAssertTrue(status.label.contains("Main Output")) }
            XCTAssertEqual(button("performance.panic").frame, panic)
            XCTAssertEqual(button("audio.resume").label, action)
            snap("audio-" + event)
            if event == "failed" {
                button("performance.edit").tap()
                button("edit.settings").tap()
                settings("Audio")
                XCTAssertTrue(app.staticTexts["No audio output available"].waitForExistence(timeout: 3))
                snap("audio-failure-detail")
                button("editor.done").tap()
                button("edit.perform").tap()
            }
            button("audio.resume").tap()
            XCTAssertTrue(status.waitForNonExistence(timeout: 4))
            XCTAssertEqual(track.frame, frame)
            XCTAssertTrue(button("preset.3").isSelected)
        }
    }

    func testResume() throws {
        try openPlayer()
        button("performance.edit").tap()
        button("edit.power").tap()
        XCTAssertTrue(button("audio.resume").isEnabled)
        snap("stopped")
        button("audio.resume").tap()
        XCTAssertFalse(app.buttons["audio.resume"].exists)
        XCTAssertEqual(button("edit.power").label, "Stop audio")
    }

    // MARK: - AI setup with local responses

    private func prepareAI(_ scenario: String) throws {
        try openPlayer(scenario)
        button("performance.edit").tap()
        if app.buttons["edit.addChannel"].exists { button("edit.addChannel").tap() }
        button("edit.ai").tap()
        button("ai.scan")
        snap("ai-empty")
        button("ai.scan").tap()
        XCTAssertTrue(app.buttons["ai.generate"].waitForExistence(timeout: 30))
        if !scenario.hasPrefix("ai-") {
            XCTAssertTrue(app.buttons["ai.configure"].waitForExistence(timeout: 30))
            XCTAssertFalse(app.buttons["ai.generate"].isEnabled)
            snap("ai-prompt")
            button("ai.configure").tap()
            button("picker.Provider")
            snap("ai-settings")
            button("picker.Provider").tap()
            tap("OpenAI")
            let key = app.secureTextFields["ai.key"]
            focusField(key)
            key.typeText("offline-fixture-only\n")
            button("editor.done").tap()
        }
        button("ai.example.1").tap()
        XCTAssertTrue(button("ai.generate").isEnabled)
        snap("ai-example")
        button("ai.generate").tap()
    }

    func testAIProviderChangeKeepsExistingKeyPrivate() throws {
        try openPlayer("ai-error")
        button("performance.edit").tap()
        if app.buttons["edit.addChannel"].exists { button("edit.addChannel").tap() }
        button("edit.ai").tap()
        button("ai.scan").tap()
        XCTAssertTrue(app.buttons["ai.generate"].waitForExistence(timeout: 30))
        let prompt = app.descendants(matching: .any)["ai.prompt"]
        focusField(prompt)
        prompt.typeText("A bright piano")
        XCTAssertTrue(button("ai.generate").isEnabled)
        button("editor.done").tap()
        button("ai.rescan").tap()
        XCTAssertTrue(app.buttons["ai.rescan"].waitForExistence(timeout: 30))
        let provider = button("picker.Provider")
        let saved = provider.value as? String
        provider.tap()
        tap("OpenAI")
        let save = app.buttons.matching(NSPredicate(format: "identifier == 'editor.done' AND label == 'Save'")).firstMatch
        XCTAssertFalse(save.isEnabled)
        snap("ai-provider")
        let key = app.secureTextFields["ai.key"]
        focusField(key)
        key.typeText("new-fixture-only\n")
        XCTAssertTrue(save.isEnabled)
        button("editor.cancel").tap()
        XCTAssertTrue(app.keyboards.firstMatch.waitForNonExistence(timeout: 4))
        XCTAssertEqual(prompt.value as? String, "A bright piano")
        button("editor.done").tap()
        XCTAssertEqual(button("picker.Provider").value as? String, saved)
        XCTAssertTrue(save.isEnabled)
    }

    func testAISetup() throws {
        try prepareAI("empty")
        button("ai.apply")
        snap("ai-review")
        button("ai.restart").tap()
        button("ai.example.3").tap()
        button("ai.generate").tap()
        button("picker.MIDI input").tap()
        button("option.All sources").tap()
        button("ai.apply").tap()
        XCTAssertTrue(app.buttons["edit.channel.1"].waitForExistence(timeout: 30))
        XCTAssertTrue(button("edit.channel.1").label.contains("Echo keys"))
        snap("ai-applied")
        button("edit.channel.1").tap()
        button("effect.1.bypass")
        button("channel.routing").tap()
        XCTAssertEqual(button("picker.MIDI input").value as? String, "All sources")
    }

    func testAIPartialSetupShowsExactlyWhatWasAdded() throws {
        try prepareAI("ai-partial")
        button("ai.apply").tap()
        let warning = app.alerts.firstMatch
        XCTAssertTrue(warning.waitForExistence(timeout: 20))
        XCTAssertTrue(warning.staticTexts.matching(NSPredicate(format: "label CONTAINS '1 of 2'")).firstMatch.exists)
        snap("ai-partial")
        warning.buttons["OK"].tap()
        button("editor.cancel").tap()
        XCTAssertTrue(button("edit.channel.5").label.contains("Echo keys"))
        XCTAssertFalse(app.buttons["edit.channel.6"].exists)
    }

    func testAIMissingInstrumentLeavesTheSessionAlone() throws {
        try prepareAI("ai-missing")
        button("ai.apply").tap()
        let warning = app.alerts.firstMatch
        XCTAssertTrue(warning.waitForExistence(timeout: 20))
        XCTAssertTrue(warning.staticTexts.matching(NSPredicate(format: "label CONTAINS 'No channels'")).firstMatch.exists)
        snap("ai-missing")
        warning.buttons["OK"].tap()
        button("editor.cancel").tap()
        XCTAssertTrue(button("edit.channel.1").label.contains("Grand piano"))
        XCTAssertFalse(app.buttons["edit.channel.5"].exists)
        XCTAssertTrue(button("preset.3").isSelected)
    }

    func testAIGenerationFailure() throws {
        try prepareAI("ai-error")
        XCTAssertTrue(app.alerts.firstMatch.waitForExistence(timeout: 5))
        snap("ai-failed")
        app.alerts.buttons["OK"].tap()
        button("editor.cancel").tap()
        XCTAssertTrue(button("edit.channel.1").label.contains("Grand piano"))
    }

    // MARK: - Settings and saved shows

    private func openSettings(_ scenario: String = "settings") throws {
        try openPlayer(scenario)
        button("performance.edit").tap()
        button("edit.settings").tap()
        button("settings.Session")
    }

    private func settings(_ name: String) {
        if app.buttons["editor.back"].exists { button("editor.back").tap() }
        button("settings.\(name)").tap()
    }

    // Use the names and stable IDs exposed by the chooser, so a new theme
    // gets a walkthrough even when its display name differs from its ID.
    func testThemeGallery() throws {
        landscape = true
        try start()
        let home = button("home.appearance")
        XCTAssertEqual(home.value as? String, "Studio, Auto")
        home.tap()
        XCTAssertTrue(button("theme.studio").isSelected)
        XCTAssertTrue(button("appearance.Auto").isSelected)
        snap("appearance")
        let prefix = "theme."
        let previews = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@", prefix))
        let bank = previews.allElementsBoundByIndex.map {
            (id: String($0.identifier.dropFirst(prefix.count)), name: $0.label)
        }
        let ids = Set(bank.map(\.id))
        let shipped: Set<String> = ["studio", "tape", "cobalt", "terminal", "orchid", "field", "ice", "mono"]
        XCTAssertTrue(shipped.isSubset(of: ids), "Missing previews \(shipped.subtracting(ids))")
        XCTAssertEqual(bank.count, ids.count)
        let studio = try XCTUnwrap(bank.first { $0.id == "studio" })
        button("editor.done").tap()
        button("home.play").tap()
        button("performance.edit")
        let current = app.descendants(matching: .any)["performance.current"]
        let level = app.descendants(matching: .any)["channel.1.level"]
        let savedLevel = try XCTUnwrap(level.value as? String)
        let song = current.label
        // Finish on the original choice so Studio must repaint too.
        for (id, name) in bank.filter({ $0.id != studio.id }) + [studio] {
            button("performance.edit").tap()
            button("edit.settings").tap()
            settings("Appearance")
            let choice = button(prefix + id)
            choice.tap()
            XCTAssertTrue(choice.isSelected)
            XCTAssertEqual(app.staticTexts["appearance.current"].label, name)
            if id == "tape" { snap("settings-appearance") }
            button("editor.done").tap()
            button("edit.perform").tap()
            button("performance.panic")
            XCTAssertEqual(level.value as? String, savedLevel)
            XCTAssertEqual(current.label, song)
            snap("theme-" + id)
        }
    }

    func testAppearanceSurvivesRelaunchAndKeepsTheMix() throws {
        app.launchEnvironment["KEYFRAME_UI_LIBRARY"] = UUID().uuidString
        try openPlayer()
        button("preset.2").tap()
        let level = app.descendants(matching: .any)["channel.1.level"]
        level.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.6)).tap()
        let savedLevel = try XCTUnwrap(level.value as? String)
        XCTAssertNotEqual(savedLevel, "82%")
        let mute = button("channel.1.mute")
        mute.tap()
        XCTAssertEqual(mute.value as? String, "Muted")
        button("performance.edit").tap()
        button("edit.settings").tap()
        settings("Appearance")
        button("appearance.Dark").tap()
        XCTAssertTrue(button("appearance.Dark").isSelected)
        button("theme.terminal").tap()
        button("editor.done").tap()
        snap("edit-dark")
        button("edit.perform").tap()
        XCTAssertTrue(button("preset.2").isSelected)
        XCTAssertEqual(level.value as? String, savedLevel)
        XCTAssertEqual(mute.value as? String, "Muted")
        sendToBackground()
        app.terminate()
        try start("restore")
        let home = button("home.appearance")
        XCTAssertEqual(home.value as? String, "Terminal, Dark")
        home.tap()
        XCTAssertTrue(button("appearance.Dark").isSelected)
        XCTAssertTrue(button("theme.terminal").isSelected)
        button("appearance.Light").tap()
        button("theme.cobalt").tap()
        button("editor.done").tap()
        XCTAssertEqual(home.value as? String, "Cobalt, Light")
        snap("home-light")
        button("home.play").tap()
        button("performance.edit")
        XCTAssertTrue(button("preset.2").isSelected)
        XCTAssertEqual(level.value as? String, savedLevel)
        XCTAssertEqual(mute.value as? String, "Muted")
        snap("play-light")
        button("channel.1.edit").tap()
        snap("channel-light")
        button("editor.done").tap()
    }

    func testAppearanceAtLargestText() throws {
        app.launchArguments += ["-UIPreferredContentSizeCategoryName", UIContentSizeCategory.accessibilityExtraExtraExtraLarge.rawValue]
        try start()
        let home = button("home.appearance")
        home.tap()
        let display = button("appearance.Dark")
        XCTAssertGreaterThanOrEqual(display.frame.height, 44)
        display.tap()
        snap("appearance-large")
        let choice = button("theme.terminal")
        choice.tap()
        XCTAssertTrue(choice.isSelected)
        button("editor.done").tap()
        XCTAssertEqual(home.value as? String, "Terminal, Dark")
        snap("home-large-theme")
        button("home.play").tap()
        XCTAssertTrue(button("performance.panic").isHittable)

        // The longest single words in Settings should still fit on one
        // line with the monospaced panel face at the largest text size.
        if UIDevice.current.userInterfaceIdiom == .pad { rotateToPortrait() }
        button("performance.edit").tap()
        button("edit.settings").tap()
        let rowHeight = button("settings.Session").frame.height
        for page in ["Expression", "Appearance"] {
            XCTAssertLessThanOrEqual(button("settings.\(page)").frame.height, rowHeight + 1, page)
        }
        settings("Appearance")
        XCTAssertTrue(button("theme.terminal").isSelected)
        XCTAssertTrue(button("appearance.Dark").isSelected)
    }

    func testSettingsPages() throws {
        try openSettings()
        for (name, screen) in [
            ("Session", "session"), ("Mac setlists", "mac"), ("Audio", "audio"),
            ("MIDI input", "midi"), ("MIDI output", "output"), ("Scale & ChordPad", "scale"),
            ("Expression", "expression"), ("Plugins", "plugins"), ("Screen", "screen"), ("About", "about")
        ] {
            settings(name)
            snap("settings-\(screen)")
            if name == "MIDI input" {
                button("settings.panic").tap()
                button("settings.learn").tap()
                XCTAssertEqual(button("settings.learn").label, "Stop listening")
            }
            if name == "Plugins" { button("plugins.rescan").tap() }
        }
        settings("MIDI input")
        XCTAssertEqual(button("settings.learn").label, "Learn MIDI CC")
        button("editor.done").tap()
        button("edit.perform")
    }

    func testSavedSessions() throws {
        try openSettings()
        settings("Session")
        button("session.save").tap()
        button("session.saveAs").tap()
        let field = app.textFields["session.name"]
        XCTAssertTrue(field.waitForExistence(timeout: 3))
        snap("session-copy")
        let saveCopy = app.buttons.matching(NSPredicate(format: "identifier == 'editor.done' AND label == 'Save'")).firstMatch
        XCTAssertFalse(saveCopy.isEnabled)
        focusField(field)
        field.typeText("Tour")
        XCTAssertTrue(saveCopy.isEnabled)
        if UIDevice.current.userInterfaceIdiom == .pad {
            // Exercise the keyboard's Done action as well as the toolbar's Save.
            field.typeText("\n")
        } else {
            saveCopy.tap()
        }
        XCTAssertTrue(app.staticTexts["Tour"].waitForExistence(timeout: 4))
        button("session.load").tap()
        button("session.load.Tour")
        snap("sessions")
        button("session.delete.Tour").tap()
        snap("session-delete")
        app.alerts.buttons["Cancel"].tap()
        button("session.delete.Tour").tap()
        app.alerts.buttons["Delete"].tap()
        XCTAssertFalse(app.buttons["session.delete.Tour"].exists)
        button("session.load.Rehearsal").tap()
        XCTAssertTrue(app.buttons["edit.perform"].waitForExistence(timeout: 6))
        XCTAssertTrue(app.staticTexts["Rehearsal"].exists)
        snap("session-loaded")
    }

    func testUnwrittenSessionNeverShowsSuccessAndCanRetry() throws {
        app.launchEnvironment["KEYFRAME_UI_LIBRARY"] = UUID().uuidString
        try openSettings("save-failure")
        settings("Session")
        let save = button("session.save")
        let success = app.staticTexts["Session saved"]
        let error = app.descendants(matching: .any)["session.unsaved"]
        save.tap()
        snap("save-failure")
        XCTAssertFalse(success.exists, "Saving a copy is asynchronous. It must reach disk before we say it succeeded.")
        XCTAssertTrue(error.waitForExistence(timeout: 4))
        save.tap()
        XCTAssertTrue(error.exists, "The warning must survive repeated failures")
        XCTAssertFalse(success.exists)
        signal("storage-ready")
        save.tap()
        XCTAssertTrue(success.waitForExistence(timeout: 4))
        XCTAssertTrue(error.waitForNonExistence(timeout: 4))
        button("editor.done").tap()
        button("edit.perform")
        XCTAssertFalse(app.alerts["Session Recovery"].exists)
        app.terminate()
        try openSettings("restore")
        settings("Session")
        button("session.load").tap()
        button("session.load.Sunday morning")
        snap("saved-retry")
    }

    func testResetAndAdd() throws {
        try openSettings()
        settings("Session")
        button("session.resetChannels").tap()
        app.alerts.buttons["Cancel"].tap()
        button("session.resetPresets").tap()
        app.alerts.buttons["Reset presets"].tap()
        button("session.resetChannels").tap()
        app.alerts.buttons["Reset channels"].tap()
        button("editor.done").tap()
        XCTAssertFalse(app.buttons["edit.channel.1"].exists)
        XCTAssertFalse(app.buttons["preset.2"].exists)
        snap("reset")
        if app.buttons["edit.addChannel"].exists { button("edit.addChannel").tap() }
        button("edit.instrument").tap()
        button("edit.channel.1").tap()
        snap("instrument-empty")
        button("channel.instrument").tap()
        tap("AUSampler")
        XCTAssertTrue(app.buttons["tab.Mapping"].waitForExistence(timeout: 6))
        button("channel.routing").tap()
        XCTAssertEqual(button("picker.MIDI input").value as? String, "None")
        button("editor.done").tap()
        if app.buttons["edit.addChannel"].exists { button("edit.addChannel").tap() }
        button("edit.audio").tap()
        button("edit.channel.2").tap()
        snap("audio-channel")
        button("picker.Audio input").tap()
        snap("audio-picker")
        tap("Current ·")
        button("channel.delete").tap()
        app.alerts.buttons["Cancel"].tap()
        button("channel.delete").tap()
        app.alerts.buttons["Delete channel"].tap()
        XCTAssertFalse(app.buttons["edit.channel.2"].exists)
        snap("after-delete")
        button("edit.channel.1")
    }

    func testChordPadAndDirectKeyboardRoutesAreDistinct() throws {
        try openPlayer("settings")
        let channel = button("channel.2.edit")
        channel.tap()
        button("tab.MIDI").tap()
        button("picker.MIDI input").tap()
        button("option.Stage keys").tap()
        button("tab.Sound").tap()
        XCTAssertTrue(button("channel.routing").label.contains("Reserved for ChordPad"))
        snap("pad-reserved")
        button("channel.routing").tap()
        app.switches["Single note target"].tap()
        button("tab.Sound").tap()
        XCTAssertTrue(button("channel.routing").label.contains("secondary zone"))
        button("tab.MIDI").tap()
        app.switches["ChordPad target"].tap()
        button("picker.MIDI input").tap()
        button("option.None").tap()
        button("tab.Sound").tap()
        let summary = button("channel.routing").label
        XCTAssertTrue(summary.contains("ChordPad only") && summary.contains("Stage keys"), summary)
        button("editor.done").tap()
        XCTAssertEqual(channel.value as? String, "ChordPad only")
        snap("pad-only")
        button("performance.edit").tap()
        button("edit.settings").tap()
        settings("Scale & ChordPad")
        button("picker.ChordPad source").tap()
        button("option.None").tap()
        button("editor.done").tap()
        button("edit.perform").tap()
        XCTAssertEqual(channel.value as? String, "Set up ChordPad")
        channel.tap()
        XCTAssertTrue(button("channel.routing").label.contains("Choose a source"))
        snap("pad-setup")
    }

    func testChordMap() throws {
        try openSettings()
        settings("Scale & ChordPad")
        button("settings.map").tap()
        let initial = button("map.chord.1").value as? String
        XCTAssertTrue(initial?.contains("C2") == true)
        snap("chords")
        button("map.chord.1").tap()
        XCTAssertEqual(button("map.chord.1").value as? String, "Listening")
        button("map.stop").tap()
        button("map.clear.chord.1").tap()
        XCTAssertEqual(button("map.chord.1").value as? String, "Unassigned")
        button("editor.cancel").tap()
        button("settings.map").tap()
        XCTAssertEqual(button("map.chord.1").value as? String, initial)
        button("picker.Chord octave").tap()
        button("option.3").tap()
        app.switches["map.secondary"].tap()
        XCTAssertEqual(app.switches["map.secondary"].value as? String, "1")
        if !app.buttons["map.note.2"].exists { app.swipeUp() }
        button("map.note.2").tap()
        XCTAssertEqual(button("map.note.2").value as? String, "Listening")
        snap("chords-secondary")
        button("map.note.2").tap()
        button("editor.done").tap()
        button("settings.map").tap()
        XCTAssertEqual(button("map.chord.1").value as? String, initial)
        XCTAssertEqual(button("picker.Chord octave").value as? String, "3")
        if !app.buttons["map.note.2"].exists { app.swipeUp() }
        XCTAssertTrue(app.buttons["map.note.2"].exists)
        if !app.buttons["map.chord.1"].isHittable { app.swipeDown() }
        button("map.clearChords").tap()
        app.alerts.buttons["Clear zone"].tap()
        XCTAssertEqual(button("map.chord.1").value as? String, "Unassigned")
    }

    func testBluetoothPanel() throws {
        try openSettings("empty")
        settings("MIDI output")
        button("output.bluetooth").tap()
        XCTAssertTrue(app.staticTexts["Bluetooth MIDI"].waitForExistence(timeout: 5))
        snap("bluetooth")
        button("editor.done").tap()
        button("output.scan").tap()
        settings("MIDI input")
        snap("no-midi")
        settings("Scale & ChordPad")
        snap("no-chord-source")
        settings("Expression")
        snap("no-expression-source")
    }

    func testRememberedOutputCanReconnectOrBeCleared() throws {
        try openSettings("offline")
        settings("MIDI output")
        let destination = button("picker.Send to")
        XCTAssertEqual(destination.value as? String, "Tour rack (offline)")
        XCTAssertFalse(app.buttons["picker.Output channel"].exists)
        snap("offline-output")
        destination.tap()
        XCTAssertTrue(button("option.Tour rack (offline)").isSelected)
        button("option.Tour rack (offline)").tap()
        XCTAssertEqual(destination.value as? String, "Tour rack (offline)")
        button("output.scan").tap()
        XCTAssertEqual(destination.value as? String, "Tour rack")
        XCTAssertTrue(button("picker.Output channel").isEnabled)
        destination.tap()
        button("option.None").tap()
        button("output.scan").tap()
        XCTAssertEqual(destination.value as? String, "None")
        XCTAssertFalse(app.buttons["picker.Output channel"].exists)
    }

    func testExpressionAndOutput() throws {
        try openSettings()
        settings("MIDI output")
        button("picker.Output channel").tap()
        button("option.Channel 3").tap()
        XCTAssertEqual(button("picker.Output channel").value as? String, "Channel 3")
        button("picker.Tap tempo CC").tap()
        button("option.CC 10").tap()
        XCTAssertEqual(button("picker.Tap tempo CC").value as? String, "CC 10")
        settings("Expression")
        for axis in 1...4 {
            button("tab.\(axis)").tap()
            XCTAssertTrue(button("tab.\(axis)").isSelected)
            button("settings.learn").tap()
            XCTAssertEqual(button("settings.learn").label, "Stop listening")
            snap("expression-\(axis)")
        }
        button("expression.add").tap()
        XCTAssertTrue(button("tab.5").isSelected)
        button("picker.Input CC").tap()
        button("option.CC 11 · Expression").tap()
        button("tab.1").tap()
        button("tab.5").tap()
        XCTAssertEqual(button("picker.Input CC").value as? String, "CC 11 · Expression")
        snap("expression-5")
        app.buttons["expression.remove"].tap()
        app.alerts.buttons["Remove"].tap()
        XCTAssertFalse(app.buttons["tab.5"].exists)
    }

    // MARK: - Remote control and connection recovery

    func testRemote() throws {
        landscape = true
        try start("remote")
        button("home.remote").tap()
        XCTAssertTrue(button("remote.preset.3").isSelected)
        XCTAssertTrue(button("remote.layer.1.mute").isEnabled)
        snap("remote")
        rotateToPortrait()
        snap("remote-portrait")
        let window = app.windows.firstMatch
        if UIDevice.current.userInterfaceIdiom == .phone && window.frame.width >= 375 {
            let all = app.descendants(matching: .any)
            let master = all["remote.master"]
            let original = master.frame
            let limit = original.minX
            let levels = (1...4).map { all["remote.layer.\($0).level"] }
            for level in levels.prefix(3) {
                XCTAssertTrue(level.isHittable)
                XCTAssertLessThan(level.frame.maxX, limit, "Reserve the full width of each visible channel")
            }
            let last = try XCTUnwrap(levels.last)
            if last.frame.maxX > limit {
                let start = window.coordinate(withNormalizedOffset: .zero)
                let from = start.withOffset(CGVector(dx: limit - 42, dy: levels[1].frame.midY))
                let to = start.withOffset(CGVector(dx: 20, dy: levels[1].frame.midY))
                from.press(forDuration: 0.08, thenDragTo: to, withVelocity: .fast, thenHoldForDuration: 0)
            }
            XCTAssertTrue(last.isHittable && last.frame.maxX < limit)
            XCTAssertEqual(master.frame, original)
            XCTAssertEqual(levels.map { $0.value as? String }, ["82%", "55%", "36%", "72%"])
        }
        button("remote.exit").tap()
        XCTAssertTrue(button("home.play").isEnabled)
    }

    func testSixChannelsAndPinnedMasterFitTheIPad() throws {
        landscape = true
        try start("remote-six")
        button("home.remote").tap()
        button("remote.preset.3")
        let window = app.windows.firstMatch.frame
        let controls = app.descendants(matching: .any)
        let master = controls["remote.master"]
        XCTAssertTrue(master.isHittable)
        XCTAssertTrue(window.contains(master.frame))
        let firstPad = button("remote.preset.1")
        XCTAssertGreaterThanOrEqual(firstPad.frame.width, 134)
        if window.width >= 1_050 {
            for channel in 1...6 {
                let level = controls["remote.layer.\(channel).level"]
                let mute = button("remote.layer.\(channel).mute")
                XCTAssertTrue(level.isHittable && mute.isHittable)
                XCTAssertGreaterThanOrEqual(level.frame.width, 60)
                XCTAssertGreaterThanOrEqual(mute.frame.height, 44)
                XCTAssertLessThan(mute.frame.maxX, master.frame.minX)
                XCTAssertTrue(window.contains(mute.frame))
                XCTAssertGreaterThan(mute.frame.minX, firstPad.frame.maxX)
            }
            if window.width >= 1_300 {
                let last = button("remote.preset.24")
                XCTAssertTrue(window.contains(last.frame), "\(last.frame) in \(window)")
                XCTAssertGreaterThanOrEqual(last.frame.height, 96)
            }
        }
        snap("remote-six")
    }

    func testRemoteStates() throws {
        for state in ["master", "empty", "connecting", "failed"] {
            try start("remote-\(state)")
            button("home.remote").tap()
            button("remote.exit")
            snap("remote-\(state)")
            if state == "failed" {
                button("remote.search").tap()
                XCTAssertTrue(app.staticTexts["Looking for Keyframe"].waitForExistence(timeout: 4))
                snap("remote-search")
            }
            button("remote.exit").tap()
            XCTAssertTrue(button("home.play").isEnabled)
        }
    }

    private func connectToLoopback(_ host: LoopbackHost) throws {
        let ready = expectation(description: "Loopback ready")
        host.start(ready)
        wait(for: [ready], timeout: 6)
        let port = try XCTUnwrap(host.port)
        app.launchEnvironment["KEYFRAME_UI_PORT"] = String(port)
        try start("remote-loopback")
        button("home.remote").tap()
        button("remote.host.fixture")
    }

    func testRemoteControlsChangeThePlayersStereoOutput() throws {
        try openPlayer("probe")
        let full = try peak()
        XCTAssertGreaterThan(full, 0.1)
        button("performance.edit").tap()
        button("edit.home").tap()
        button("home.remote").tap()
        button("remote.host.fixture").tap()
        XCTAssertTrue(button("remote.preset.1").isSelected)
        let all = app.descendants(matching: .any)
        let level = all["remote.layer.1.level"]
        let mute = button("remote.layer.1.mute")
        func measure() throws -> [Float] {
            let render = button("probe.render")
            render.tap()
            let value = try XCTUnwrap(render.value as? String)
            let stereo = value.split(separator: ",").compactMap { Float($0) }
            return try XCTUnwrap(stereo.count == 2 ? stereo : nil, "Expected a pair of stereo peaks, got \(value)")
        }
        func midpoint(_ element: XCUIElement) {
            element.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
        }

        // The controls update optimistically. Only a trip through the TCP host
        // and performance coordinator changes the samples on the audio graph.
        button("remote.preset.2").tap()
        expect(level, "value == %@", "50%")
        let half = try measure()
        XCTAssertEqual(half[0] / full, pow(Float(0.5), 2.2), accuracy: 0.01)
        XCTAssertEqual(half[1], half[0], accuracy: 0.001)
        mute.tap()
        let muted = try measure()
        XCTAssertLessThan(max(muted[0], muted[1]), 0.0001)
        mute.tap()
        XCTAssertEqual(try measure()[0], half[0], accuracy: 0.001)
        button("remote.preset.1").tap()
        expect(level, "value == %@", "100%")
        XCTAssertEqual(try measure()[0], full, accuracy: 0.001)
        midpoint(level)
        let channel = try measure()
        XCTAssertEqual(channel[0], half[0], accuracy: 0.006)
        midpoint(all["remote.master"])
        let master = try measure()
        XCTAssertEqual(master[0] / channel[0], 0.5, accuracy: 0.02)

        let pan = app.sliders["remote.layer.1.pan"]
        pan.adjust(toNormalizedSliderPosition: 0.98)
        let right = try measure()
        XCTAssertGreaterThan(right[1], 2 * right[0])
        pan.adjust(toNormalizedSliderPosition: 0.02)
        let left = try measure()
        XCTAssertGreaterThan(left[0], 2 * left[1])
        let displayed = level.value as? String
        button("remote.exit").tap()
        button("home.play").tap()
        XCTAssertTrue(button("preset.1").isSelected)
        XCTAssertEqual(all["channel.1.level"].value as? String, displayed)
        XCTAssertEqual(try peak(), max(left[0], left[1]), accuracy: 0.001)
        print("Remote output. Full \(full), recall \(half), mute \(muted), channel \(channel), master \(master), right \(right), left \(left)")
    }

    func testRemoteCommandsReachHost() throws {
        let host = try LoopbackHost()
        defer { host.stop() }
        try connectToLoopback(host)
        snap("remote-found")
        button("remote.host.fixture").tap()
        XCTAssertTrue(button("remote.preset.1").isSelected)
        XCTAssertTrue(button("remote.preset.1").label.contains("D flat Major"))
        XCTAssertTrue(button("remote.preset.2").label.contains("A flat Harmonic Minor"))
        snap("remote-mac")
        button("remote.preset.2").tap(withNumberOfTaps: 5, numberOfTouches: 1)
        XCTAssertTrue(button("remote.preset.2").isSelected)
        button("remote.layer.1.mute").tap(withNumberOfTaps: 5, numberOfTouches: 1)
        XCTAssertEqual(button("remote.layer.1.mute").value as? String, "Muted")
        let controls = app.descendants(matching: .any)
        controls["remote.master"].coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
        controls["remote.layer.1.level"].coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
        app.sliders["remote.layer.1.pan"].adjust(toNormalizedSliderPosition: 0.85)
        wait(for: host.expected, timeout: 6)
        // The fader and pan messages follow the taps on the same ordered connection.
        XCTAssertEqual(host.recalls, [1, 1, 1, 1, 1])
        XCTAssertEqual(host.mutes, [true, false, true, false, true])
        let master = controls["remote.master"]
        let first = controls["remote.layer.1.level"]
        let last = app.buttons["remote.layer.12.mute"]
        let masterPosition = master.frame
        let original = first.value as? String
        let center = first.frame.midY
        let origin = app.windows.firstMatch.coordinate(withNormalizedOffset: .zero)
        let from = origin.withOffset(CGVector(dx: first.frame.midX + 104, dy: center))
        let to = origin.withOffset(CGVector(dx: first.frame.minX - 5, dy: center + 2))
        for _ in 0..<14 {
            if !last.frame.isEmpty && last.frame.maxX <= masterPosition.minX { break }
            from.press(forDuration: 0.04, thenDragTo: to, withVelocity: .fast, thenHoldForDuration: 0)
        }
        snap("remote-bank")
        XCTAssertLessThanOrEqual(last.frame.maxX, masterPosition.minX)
        XCTAssertEqual(master.frame, masterPosition, "The master should stay pinned during a swipe")
        XCTAssertEqual(first.value as? String, original)
        last.tap()
        wait(for: [host.mutedLastChannel], timeout: 4)
        XCTAssertEqual(last.value as? String, "Muted")
        button("remote.exit").tap()
        XCTAssertTrue(button("home.play").isEnabled)
    }

    func testRemoteRecoversFromDroppedConnection() throws {
        let host = try LoopbackHost()
        defer { host.stop() }
        try connectToLoopback(host)
        button("remote.host.fixture").tap()
        XCTAssertTrue(button("remote.preset.1").isSelected)
        button("remote.preset.2").tap()
        XCTAssertTrue(button("remote.preset.2").isSelected)
        host.dropPeer()
        XCTAssertTrue(app.buttons["remote.search"].waitForExistence(timeout: 3))
        XCTAssertFalse(app.buttons["remote.preset.2"].exists)
        snap("remote-dropped")
        // Automatic retry should return to discovery, ready to select the host again.
        button("remote.host.fixture").tap()
        XCTAssertTrue(button("remote.preset.1").isSelected)
        XCTAssertFalse(button("remote.preset.2").isSelected)
        XCTAssertTrue(button("remote.layer.1.mute").isHittable)
        host.replaceShowWithoutSelection()
        expect(button("remote.preset.1"), "label CONTAINS %@", "Overture")
        XCTAssertFalse(button("remote.preset.1").isSelected)
        snap("remote-new-show")
        button("remote.exit").tap()
        XCTAssertTrue(button("home.play").isEnabled)
    }

    // MARK: - First instrument, save and relaunch

    private func addFirstSampler() {
        button("performance.addSounds").tap()
        if app.buttons["edit.addChannel"].exists { button("edit.addChannel").tap() }
        button("edit.instrument").tap()
        button("edit.channel.1").tap()
        button("channel.instrument").tap()
        tap("AUSampler")
        XCTAssertTrue(app.buttons["tab.Mapping"].waitForExistence(timeout: 8))
        XCTAssertTrue(button("channel.routing").label.contains("MIDI input off"))
    }

    private func createAndRecallQuietPreset() {
        button("edit.new").tap()
        let name = app.textFields["song.name"]
        focusField(name)
        name.typeText("Quiet\n")
        app.textFields["song.title"].typeText("Opening\n")
        button("tab.Mix").tap()
        app.switches["mix.1.recall"].tap()
        app.sliders["mix.1.level"].adjust(toNormalizedSliderPosition: 0.5)
        button("editor.done").tap()
        button("edit.perform").tap()
        let quiet = button("preset.2")
        XCTAssertTrue(quiet.label.contains("Opening, Quiet"), quiet.label)
        quiet.tap()
    }

    func testFirstInstrumentFromBlankLibraryToRelaunch() throws {
        // Begin with the shipping empty session. Only the keyboard, rendering
        // device and storage locations are supplied by the simulator fixture.
        app.launchEnvironment["KEYFRAME_UI_LIBRARY"] = UUID().uuidString
        app.launchEnvironment["KEYFRAME_UI_PROBE"] = "keyboard"
        try openPlayer("empty")
        func playAndRelease() throws -> Float {
            signal("keys-on")
            let value = try peak()
            signal("keys-up")
            _ = try peak()
            XCTAssertLessThan(try peak(), 0.0001)
            return value
        }

        addFirstSampler()
        button("editor.done").tap()
        button("edit.perform").tap()
        let silent = try playAndRelease()
        XCTAssertLessThan(silent, 0.0001)
        XCTAssertEqual(button("channel.1.edit").value as? String, "MIDI input off")
        snap("first-off")

        button("channel.1.edit").tap()
        button("channel.routing").tap()
        XCTAssertEqual(button("picker.MIDI input").value as? String, "None")
        button("picker.MIDI input").tap()
        button("option.Stage keys").tap()
        XCTAssertEqual(button("picker.MIDI input").value as? String, "Stage keys")
        snap("first-keyboard")
        button("editor.done").tap()
        let full = try playAndRelease()
        XCTAssertGreaterThan(full, 0.01)

        // Dropping the source must release its sustained note, leave the fader
        // where it was and preserve the route for the returning keyboard.
        let strip = button("channel.1.edit")
        let fader = app.descendants(matching: .any)["channel.1.level"]
        let track = fader.frame
        XCTAssertEqual(strip.value as? String, "Instrument")
        signal("keys-on")
        XCTAssertGreaterThan(try peak(), 0.01)
        signal("pedal-down")
        _ = try peak()
        signal("keys-up")
        XCTAssertGreaterThan(try peak(), 0.01)
        signal("keys-unplug")
        expect(strip, "value == %@", "MIDI input offline")
        _ = try peak()
        XCTAssertLessThan(try peak(), 0.0001)
        XCTAssertEqual(fader.frame, track)
        snap("first-unplugged")
        signal("keys-reconnect")
        expect(strip, "value == %@", "Instrument")
        XCTAssertEqual(fader.frame, track)
        XCTAssertEqual(try playAndRelease(), full, accuracy: 0.01)

        button("performance.edit").tap()
        createAndRecallQuietPreset()
        let attenuated = try playAndRelease()
        XCTAssertGreaterThan(attenuated, 0.005)
        XCTAssertLessThan(attenuated, full * 0.4)
        let level = app.descendants(matching: .any)["channel.1.level"]
        let saved = try XCTUnwrap(level.value as? String)

        sendToBackground()
        app.terminate()
        try openPlayer("restore")
        XCTAssertTrue(button("preset.2").isSelected)
        XCTAssertTrue(button("preset.2").label.contains("Opening, Quiet"))
        XCTAssertEqual(level.value as? String, saved)
        let reopened = try playAndRelease()
        XCTAssertEqual(reopened, attenuated, accuracy: 0.006)
        XCTAssertGreaterThan(reopened, 0.005)
        print("First instrument. Off \(silent), routed \(full), preset \(attenuated), after relaunch \(reopened)")
        snap("first-reopened")
    }

    // MARK: - Performance controls and rendered signal

    func testEmpty() throws {
        try start("empty")
        tap("Play")
        XCTAssertTrue(app.buttons["Edit"].waitForExistence(timeout: 20))
        snap("empty")
    }

    func testFreeKeyAndReturnToPreset() throws {
        landscape = true
        try openPlayer()
        let current = app.descendants(matching: .any)["performance.current"]
        let panic = button("performance.panic").frame
        button("performance.free").tap()
        button("performance.raise").tap()
        XCTAssertTrue(current.label.contains("Free") && current.label.contains("E"), current.label)
        XCTAssertTrue(button("preset.3").label.contains("Free key E"))
        button("performance.lower").tap()
        button("performance.lower").tap()
        XCTAssertTrue(button("preset.3").label.contains("Free key D"))
        XCTAssertEqual(button("performance.panic").frame.maxX, panic.maxX, accuracy: 1)
        snap("free-shifted")
        button("performance.edit").tap()
        XCTAssertTrue(current.label.contains("Off"), current.label)
        button("edit.perform").tap()
        button("preset.2").tap()
        XCTAssertEqual(button("performance.free").value as? String, "Off")
        XCTAssertFalse(app.buttons["performance.lower"].exists)
        XCTAssertTrue(current.label.contains("E flat Major"), current.label)
    }

    private func peak() throws -> Float {
        let measure = button("probe.render")
        measure.tap()
        return try XCTUnwrap(Float(measure.value as? String ?? ""))
    }

    func testPanicReleasesTheSamplerAndLeavesItPlayable() throws {
        try openPlayer("keys")
        XCTAssertLessThan(try peak(), 0.0001)
        signal("keys-on")
        let playing = try peak()
        XCTAssertGreaterThan(playing, 0.01)
        signal("pedal-down")
        _ = try peak()
        signal("keys-up")
        let sustained = try peak()
        XCTAssertGreaterThan(sustained, 0.01)
        button("performance.lock").tap()
        button("performance.panic").tap()
        _ = try peak()
        let afterPanic = try peak()
        XCTAssertLessThan(afterPanic, 0.0001)
        XCTAssertTrue(button("preset.3").isSelected)
        XCTAssertEqual(button("channel.1.mute").value as? String, "Unmuted")
        signal("keys-on")
        let next = try peak()
        XCTAssertGreaterThan(next, 0.01)
        signal("keys-up")
        _ = try peak()
        XCTAssertLessThan(try peak(), 0.0001)
        print("Live Panic button. Note \(playing), sustain \(sustained), after panic \(afterPanic), next \(next)")

        button("performance.lock").tap()
        button("channel.1.edit").tap()
        button("tab.MIDI").tap()
        button("picker.MIDI input").tap()
        button("option.None").tap()
        button("editor.done").tap()
        signal("keys-on")
        XCTAssertLessThan(try peak(), 0.0001, "Turning off the channel input should stop new notes")
        signal("keys-up")
    }

    func testRenderedOutputFollowsLiveControls() throws {
        try openPlayer("probe")
        let full = try peak()
        XCTAssertGreaterThan(full, 0.1)
        let feedback = app.descendants(matching: .any)["audio.feedback"]
        let panic = button("performance.panic").frame
        let level = app.descendants(matching: .any)["channel.1.level"]
        let track = level.frame
        let mute = button("channel.1.mute").frame
        signal("speaker")
        XCTAssertTrue(feedback.waitForExistence(timeout: 4))
        XCTAssertTrue(feedback.label.contains("headphones"))
        XCTAssertFalse(app.buttons["audio.resume"].exists)
        XCTAssertEqual(button("performance.panic").frame, panic)
        XCTAssertEqual(level.frame, track, "Losing headphones moved the fader during playback")
        XCTAssertEqual(button("channel.1.mute").frame, mute)
        XCTAssertEqual(button("channel.1.mute").value as? String, "Unmuted")
        XCTAssertLessThan(try peak(), 0.0001)
        signal("headphones")
        XCTAssertTrue(feedback.waitForNonExistence(timeout: 4))
        XCTAssertEqual(try peak(), full, accuracy: 0.001)
        button("preset.2").tap()
        let half = try peak()
        // The channel tapers audio gain by the 2.2 power of the displayed level.
        XCTAssertEqual(half / full, pow(Float(0.5), 2.2), accuracy: 0.01)
        button("channel.1.mute").tap()
        let muted = try peak()
        XCTAssertLessThan(muted, 0.0001)
        button("channel.1.mute").tap()
        XCTAssertEqual(try peak(), half, accuracy: 0.001)
        level.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.25)).tap()
        let moved = try peak()
        XCTAssertGreaterThan(moved, half)
        XCTAssertLessThan(moved, full)
        button("performance.lock").tap()
        level.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.8)).tap()
        XCTAssertEqual(try peak(), moved, accuracy: 0.001)
        button("preset.3").tap()
        XCTAssertLessThan(try peak(), 0.0001)
        button("preset.1").tap()
        let restored = try peak()
        XCTAssertEqual(restored, full, accuracy: 0.001)

        button("performance.edit").tap()
        button("edit.settings").tap()
        settings("Audio")
        let master = app.sliders["audio.master"]
        master.adjust(toNormalizedSliderPosition: 0.6)
        let percent = try XCTUnwrap(Int((master.value as? String ?? "").prefix(while: { $0.isNumber })))
        button("editor.done").tap()
        button("edit.perform").tap()
        let quieter = try peak()
        XCTAssertEqual(quieter / full, Float(percent) / 100, accuracy: 0.01)
        XCTAssertLessThan(quieter, full)
        print("Offline output peaks. Full \(full), half \(half), muted \(muted), moved \(moved), restored \(restored), master at \(percent)% \(quieter)")
    }

    // MARK: - Mixing, scrolling and reordering

    func testFourChannelPortraitMixFits() throws {
        try openPlayer()
        if app.windows.firstMatch.frame.width > app.windows.firstMatch.frame.height {
            rotateToPortrait()
        }
        let window = app.windows.firstMatch.frame
        for index in 1...4 {
            let slider = app.descendants(matching: .any)["channel.\(index).level"]
            let mute = button("channel.\(index).mute")
            XCTAssertTrue(slider.isHittable)
            XCTAssertTrue(mute.isHittable)
            XCTAssertTrue(window.contains(mute.frame), "Mute \(index) \(mute.frame) exceeds \(window)")
            XCTAssertGreaterThanOrEqual(slider.frame.width, 44)
            XCTAssertGreaterThanOrEqual(slider.frame.height, 44)
        }
        snap("four-channels")
        button("channel.4.mute").tap()
        XCTAssertEqual(button("channel.4.mute").value as? String, "Muted")
        XCTAssertTrue(button("channel.1.mute").isHittable)
    }

    func testMixAndResize() throws {
        landscape = true
        try openPlayer()
        let all = app.descendants(matching: .any)
        let split = all["performance.split"]
        let level = all["channel.1.level"]
        func drag(_ element: XCUIElement, dx: CGFloat, dy: CGFloat) {
            let point = element.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
            point.press(forDuration: 0.08, thenDragTo: point.withOffset(CGVector(dx: dx, dy: dy)))
        }
        func volume() -> Int? {
            Int((level.value as? String ?? "").prefix(while: { $0.isNumber }))
        }
        XCTAssertEqual(volume(), 82)
        // The Duo's outer window can stay upright when XCTest rotates the
        // device. Exercise the divider that is actually on screen.
        let stacked = split.frame.width > split.frame.height
        if stacked {
            let original = split.frame.midY
            drag(split, dx: 0, dy: -45)
            XCTAssertLessThan(split.frame.midY, original - 25)
            drag(split, dx: 0, dy: 45)
            XCTAssertEqual(split.frame.midY, original, accuracy: 8)
        } else {
            let original = split.frame.midX
            drag(split, dx: -90, dy: 0)
            XCTAssertLessThan(split.frame.midX, original - 50)
        }
        XCTAssertEqual(volume(), 82)
        drag(level, dx: 0, dy: level.frame.height * 0.2)
        let lowered = try XCTUnwrap(volume())
        XCTAssertTrue((10...45).contains(lowered), "Volume after drag \(lowered)")

        // A very slow adjustment can reach UIKit's pan threshold at a
        // reported translation of zero. Keep the track responsive there.
        let point = level.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
        func fineDrag(dx: CGFloat, dy: CGFloat) {
            point.press(forDuration: 0.08, thenDragTo: point.withOffset(CGVector(dx: dx, dy: dy)),
                        withVelocity: XCUIGestureVelocity(rawValue: 42), thenHoldForDuration: 0)
        }
        fineDrag(dx: 0, dy: -22)
        let changed = try XCTUnwrap(volume())
        XCTAssertGreaterThan(changed, 50, "Slow vertical moves should raise the fader")
        fineDrag(dx: 25, dy: 0)
        XCTAssertEqual(volume(), changed, "A slow horizontal move should leave the level alone")
        drag(level, dx: 70, dy: 2)
        XCTAssertEqual(volume(), changed, "A horizontal scroll must leave levels alone")
        button("performance.lock").tap()
        drag(level, dx: 0, dy: -30)
        XCTAssertEqual(volume(), changed, "Faders must stay locked")
        button("performance.lock").tap()
        snap("mixer-resized")
        rotateToPortrait()
        let start = split.frame.midY
        // Moving down first can hit the minimum mixer height on a small phone.
        drag(split, dx: 0, dy: -45)
        let moved = split.frame.midY
        XCTAssertLessThan(moved, start - 25)
        drag(split, dx: 0, dy: 60)
        XCTAssertGreaterThan(split.frame.midY, moved + 25)
        XCTAssertGreaterThanOrEqual(level.frame.height, 44)
        XCTAssertEqual(volume(), changed)
    }

    func testScrollMixerAcrossFaders() throws {
        landscape = true
        try openPlayer("band")
        let all = app.descendants(matching: .any)
        let first = all["channel.1.level"]
        let last = app.buttons["channel.12.mute"]
        XCTAssertTrue(first.isHittable)
        let window = app.windows.firstMatch
        let start = window.coordinate(withNormalizedOffset: .zero)
        // Use the mixer bounds for both a side-by-side and a stacked bank.
        let viewport = app.scrollViews.containing(.button, identifier: "channel.1.mute").firstMatch.frame
        // UIKit sometimes treats a hittability query for an offscreen button as
        // a test failure. Check the viewport first.
        func visible() -> Bool {
            let frame = last.frame
            return !frame.isEmpty && frame.minX >= viewport.minX && frame.maxX <= viewport.maxX
        }
        // A partial strip invites a bad touch beside the divider. Check
        // the actual controls at both edges of the scrolling bank.
        func checkVisibleStrips(file: StaticString = #filePath, line: UInt = #line) {
            let leading = viewport.minX
            let trailing = viewport.maxX
            var count = 0
            for number in 1...12 {
                let frame = app.buttons["channel.\(number).mute"].frame
                guard !frame.isEmpty, frame.maxX > leading, frame.minX < trailing else { continue }
                XCTAssertGreaterThanOrEqual(frame.minX, leading, "Channel \(number)", file: file, line: line)
                XCTAssertLessThanOrEqual(frame.maxX, trailing, "Channel \(number)", file: file, line: line)
                count += 1
            }
            XCTAssertGreaterThanOrEqual(count, 2, file: file, line: line)
        }
        XCTAssertFalse(visible())
        checkVisibleStrips()
        let y = first.frame.midY
        let startX = min(viewport.maxX - 26, viewport.minX + 257)
        let from = start.withOffset(CGVector(dx: startX, dy: y))
        let to = start.withOffset(CGVector(dx: viewport.minX + 4, dy: y + 3))
        for _ in 0..<10 {
            if visible() { break }
            from.press(forDuration: 0.04, thenDragTo: to, withVelocity: .fast, thenHoldForDuration: 0)
        }
        snap("band-scrolled")
        checkVisibleStrips()
        XCTAssertTrue(visible() && last.isHittable, "Scroll from a fader to reach the end of the mixer")
        last.tap()
        for index in 1...12 {
            XCTAssertEqual(all["channel.\(index).level"].value as? String, ["82%", "55%", "36%", "72%"][(index - 1) % 4])
        }
        snap("band")
    }

    func testNewItemsStayInReach() throws {
        try openPlayer("band")
        button("performance.edit").tap()
        if app.buttons["edit.addChannel"].exists { button("edit.addChannel").tap() }
        button("edit.instrument").tap()
        let added = app.buttons["edit.channel.13"]
        XCTAssertTrue(added.waitForExistence(timeout: 4))
        snap("added-channel")
        XCTAssertLessThanOrEqual(added.frame.maxX, app.windows.firstMatch.frame.maxX)
        XCTAssertTrue(added.isHittable)
        button("edit.new").tap()
        let name = app.textFields["song.name"]
        focusField(name)
        XCTAssertTrue(button("editor.done").isEnabled)
        name.typeText("Encore\n")
        button("editor.done").tap()
        let pad = app.buttons["preset.73"]
        snap("added-preset")
        XCTAssertTrue(pad.waitForExistence(timeout: 4))
        XCTAssertTrue(pad.isHittable && pad.label.contains("Encore"))
        XCTAssertFalse(pad.isSelected)
    }

    func testReorderKeepsPlayingPreset() throws {
        landscape = true
        try openPlayer()
        if app.windows.firstMatch.frame.height < 500 { rotateToPortrait() }
        button("preset.1").tap()
        button("performance.edit").tap()
        XCTAssertEqual(button("preset.1.edit").label, "Edit Intro in Open Skies")
        button("edit.reorder").tap()
        let all = app.descendants(matching: .any)
        let first = all["reorder.1"]
        let second = all["reorder.2"]
        XCTAssertTrue(first.waitForExistence(timeout: 4))
        XCTAssertEqual(first.label, "Move Intro in Open Skies")
        if !second.isHittable { first.swipeUp(velocity: .slow) }
        // Give UIKit time to lift the drag preview and enter the next pad.
        // On a narrow phone a quick drag can end during the lift animation.
        first.press(forDuration: 1.1, thenDragTo: second, withVelocity: .slow, thenHoldForDuration: 0.6)
        XCTAssertTrue(second.wait(for: \.label, toEqual: "Move Intro in Open Skies", timeout: 5))
        snap("reordering")
        button("edit.reorder").tap()
        XCTAssertTrue(button("preset.2").isSelected)
        XCTAssertTrue(button("preset.2").label.contains("Intro"))
        XCTAssertTrue(button("preset.1").label.contains("Verse 1"))
        button("edit.perform").tap()
        XCTAssertTrue(button("preset.2").isSelected)
    }

    // MARK: - Text sizes and large libraries

    func testRetryAndRemoteAtLargestTextSize() throws {
        app.launchArguments += ["-UIPreferredContentSizeCategoryName", UIContentSizeCategory.accessibilityExtraExtraExtraLarge.rawValue]
        landscape = true
        try openPlayer("missing")
        let controls = app.descendants(matching: .any)
        func checkColumn(_ ids: [String]) {
            let window = app.windows.firstMatch.frame
            var edge = window.minY
            for id in ids {
                let item = controls[id]
                let frame = item.frame
                XCTAssertTrue(item.isHittable && window.contains(frame), "\(id) \(frame)")
                XCTAssertGreaterThanOrEqual(frame.width, 44 - 0.001, id)
                // The system slider reports the inner track in accessibility.
                // Check the space reserved for its full touch area as well.
                let slider = id.hasSuffix(".pan")
                XCTAssertGreaterThanOrEqual(frame.height, (slider ? 31 : 44) - 0.001, id)
                let height = slider ? max(44, frame.height) : frame.height
                XCTAssertGreaterThanOrEqual(frame.midY - height / 2, edge - 0.5, "\(id) \(frame) overlaps preceding control at \(edge)")
                edge = frame.midY + height / 2
            }
        }

        button("performance.free").tap()
        let retry = button("channel.retry")
        XCTAssertTrue(retry.label.contains("Delay"))
        snap("largest-retry")
        checkColumn(["channel.1.edit", "channel.retry", "channel.1.level", "channel.1.mute"])
        let footer = min(controls["performance.midi"].frame.minY, app.staticTexts["Audio on"].frame.minY)
        XCTAssertLessThanOrEqual(button("channel.1.mute").frame.maxY, footer - 9, "Mute extends into the status bar")
        XCTAssertGreaterThanOrEqual(button("channel.1.edit").frame.minY, button("performance.raise").frame.maxY + 7.9, "Channel extends into Free controls")
        retry.tap()
        XCTAssertTrue(retry.waitForNonExistence(timeout: 6))
        button("performance.edit").tap()
        button("edit.home").tap()
        button("home.remote").tap()
        button("remote.exit")
        snap("largest-remote")
        checkColumn(["remote.layer.1.level", "remote.layer.1.pan", "remote.layer.1.mute"])
        checkColumn(["remote.exit", "remote.master"])
        XCTAssertLessThanOrEqual(controls["remote.layer.1.pan"].frame.maxX, controls["remote.master"].frame.minX)
        button("remote.exit").tap()
        XCTAssertTrue(button("home.play").isEnabled)
    }

    func testLargestTextKeepsPerformanceControlsAvailable() throws {
        app.launchArguments += ["-UIPreferredContentSizeCategoryName", UIContentSizeCategory.accessibilityExtraExtraExtraLarge.rawValue]
        landscape = true
        try openPlayer("stress")

        func checkTargets() {
            let window = app.windows.firstMatch.frame
            var seen: [CGRect] = []
            for name in ["free", "lower", "raise", "lock", "mixer", "edit", "panic"] {
                let control = button("performance." + name)
                let frame = control.frame
                XCTAssertTrue(control.isHittable && window.contains(frame), "\(name) \(frame) exceeds \(window)")
                // Converting a window frame after rotation can report 44 as 43.999999999999986.
                XCTAssertGreaterThanOrEqual(frame.width, 44 - 0.000_001, name)
                XCTAssertGreaterThanOrEqual(frame.height, 44 - 0.000_001, name)
                XCTAssertFalse(seen.contains { $0.intersects(frame.insetBy(dx: 0.5, dy: 0.5)) }, name)
                seen.append(frame)
            }
            let fader = app.descendants(matching: .any)["channel.1.level"]
            XCTAssertTrue(fader.isHittable)
            XCTAssertGreaterThanOrEqual(fader.frame.height, 44)
            let mute = button("channel.1.mute")
            let midi = app.descendants(matching: .any)["performance.midi"]
            XCTAssertTrue(mute.isHittable && window.contains(mute.frame))
            XCTAssertLessThanOrEqual(mute.frame.maxY, midi.frame.minY - 3, "Mute extends into the status bar")
            let name = button("channel.1.edit")
            XCTAssertTrue(name.isHittable)
            XCTAssertGreaterThanOrEqual(name.frame.minY, seen.map(\.maxY).max() ?? 0)
            XCTAssertLessThanOrEqual(fader.frame.maxY, mute.frame.minY)
        }

        button("performance.free").tap()
        button("performance.raise").tap()
        snap("largest-wide")
        checkTargets()
        button("performance.lock").tap()
        XCTAssertFalse(app.buttons["channel.1.mute"].isEnabled)
        button("performance.panic").tap()
        button("performance.lock").tap()
        rotateToPortrait()
        snap("largest-tall")
        checkTargets()
        button("performance.lower").tap()
        button("performance.free").tap()
        button("performance.edit").tap()
        button("edit.settings").tap()
        snap("largest-settings")
        settings("Session")
        XCTAssertTrue(button("editor.done").isHittable)
        button("editor.done").tap()
        button("edit.perform").tap()
        XCTAssertTrue(button("performance.panic").isHittable)
    }

    func testPanicAndFadersStayInPlace() throws {
        app.launchArguments += ["-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityL"]
        try openPlayer("stress")
        let panic = button("performance.panic")
        let fader = app.descendants(matching: .any)["channel.1.level"]
        let reference = panic.frame
        let track = fader.frame
        var positions = [(CGRect, CGRect)]()
        snap("long")
        for index in [1, 3, 5, 2, 3] {
            button("preset.\(index)").tap()
            positions.append((panic.frame, fader.frame))
            if index == 1 { snap("short") }
        }
        for (frame, level) in positions {
            XCTAssertEqual(frame.midX, reference.midX, accuracy: 1)
            XCTAssertEqual(frame.midY, reference.midY, accuracy: 1)
            XCTAssertEqual(level.minY, track.minY, accuracy: 1)
            XCTAssertEqual(level.maxY, track.maxY, accuracy: 1)
        }
    }

    func testLargeTextAndLongNames() throws {
        app.launchArguments += ["-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityL"]
        try start("stress")
        snap("expanded-home")
        button("home.play").tap()
        button("performance.edit")
        snap("expanded-stage")
        let panic = button("performance.panic")
        button("preset.1").tap()
        button("preset.3").tap()
        panic.tap()
        button("channel.1.edit").tap()
        snap("expanded-channel")
        button("tab.MIDI").tap()
        snap("expanded-input")
        button("editor.done").tap()
        button("performance.edit").tap()
        snap("expanded-edit")
        button("preset.3.edit").tap()
        snap("expanded-preset")
        button("editor.cancel").tap()
        button("edit.settings").tap()
        snap("expanded-settings")
        settings("MIDI output")
        snap("expanded-output")
        button("editor.done").tap()
        button("edit.perform").tap()
        XCTAssertTrue(button("preset.3").isSelected)
    }

    func testSinglePreset() throws {
        try openPlayer("one")
        snap("one")
        XCTAssertTrue(button("preset.1").isSelected)
        button("channel.1.mute").tap()
        XCTAssertEqual(button("channel.1.mute").value as? String, "Muted")
        button("performance.edit").tap()
        XCTAssertFalse(app.buttons["edit.reorder"].exists)
    }

    func testThousandPresets() throws {
        landscape = true
        try openPlayer("thousand")
        snap("thousand")
        let last = button("preset.1000")
        XCTAssertTrue(last.isHittable)
        XCTAssertTrue(last.isSelected)

        func jump(_ event: String, to number: Int) {
            signal(event)
            let pad = app.buttons["preset.\(number)"]
            let visible = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
                pad.exists && pad.isSelected && pad.isHittable
            }, object: pad)
            XCTAssertEqual(XCTWaiter.wait(for: [visible], timeout: 6), .completed, "Show the pad recalled by MIDI")
        }
        button("performance.lock").tap()
        jump("preset", to: 1)
        jump("note", to: 1_000)
        button("performance.lock").tap()
        button("preset.999").tap()
        XCTAssertTrue(button("preset.999").isSelected)
        button("performance.mixer").tap()
        XCTAssertTrue(button("preset.999").isHittable)
        button("performance.mixer").tap()
        rotateToPortrait()
        snap("thousand-portrait")
        let rotated = app.buttons["preset.999"]
        XCTAssertTrue(rotated.isHittable)
        let divider = app.descendants(matching: .any)["performance.split"]
        XCTAssertLessThanOrEqual(rotated.frame.maxY, divider.frame.minY + 1, "The whole current pad must stay in view")
        jump("preset", to: 1)
        jump("note", to: 1_000)
        XCTAssertLessThanOrEqual(last.frame.maxY, divider.frame.minY + 1, "The recalled pad must clear the mixer")
    }

    // MARK: - Accessibility and orientation

    private func inspectAccessibility(_ screen: String) throws {
        try XCTContext.runActivity(named: "Audit \(screen)") { _ in
            try app.performAccessibilityAudit(for: [.hitRegion, .sufficientElementDescription, .trait])
        }
    }

    func testAccessibleControls() throws {
        try start()
        try inspectAccessibility("home")
        button("home.appearance").tap()
        try inspectAccessibility("appearance chooser")
        button("editor.done").tap()
        button("home.sync").tap()
        try inspectAccessibility("sync")
        button("editor.done").tap()
        button("home.play").tap()
        button("performance.edit")
        try inspectAccessibility("stage")
        button("channel.1.edit").tap()
        try inspectAccessibility("channel")
        button("tab.MIDI").tap()
        try inspectAccessibility("routing")
        button("editor.done").tap()
        button("performance.edit").tap()
        try inspectAccessibility("edit")
        button("preset.1.edit").tap()
        try inspectAccessibility("preset")
        button("tab.MIDI").tap()
        try inspectAccessibility("messages")
        button("tab.Mix").tap()
        try inspectAccessibility("mix")
        button("editor.cancel").tap()
        button("edit.settings").tap()
        try inspectAccessibility("settings")
        for page in ["Session", "Mac setlists", "Audio", "MIDI input", "MIDI output",
                     "Scale & ChordPad", "Expression", "Plugins", "Screen", "Appearance", "About"] {
            settings(page)
            try inspectAccessibility(page)
        }
    }

    func testAccessiblePluginAndPresetEditors() throws {
        try openChannel()
        button("channel.instrument").tap()
        snap("live-browser")
        try inspectAccessibility("instrument browser")
        tap("Cancel")
        button("effect.1.controls").tap()
        try inspectAccessibility("effect controls")
        button("editor.cancel").tap()
        button("tab.Mapping").tap()
        try inspectAccessibility("mapping")
        button("mapping.add").tap()
        try inspectAccessibility("parameter picker")
        tap("Cancel")
        button("editor.done").tap()
        button("performance.edit").tap()
        button("preset.1.edit").tap()
        button("tab.ChordPad").tap()
        try inspectAccessibility("preset ChordPad")
        button("tab.MIDI").tap()
        button("song.addMessage").tap()
        try inspectAccessibility("MIDI message")
    }

    func testAccessibleSetupAndRemote() throws {
        try openSettings()
        settings("Session")
        button("session.load").tap()
        try inspectAccessibility("saved sessions")
        button("editor.done").tap()
        settings("Scale & ChordPad")
        button("settings.map").tap()
        try inspectAccessibility("chord map")
        button("editor.cancel").tap()
        button("editor.done").tap()
        if app.buttons["edit.addChannel"].exists { button("edit.addChannel").tap() }
        button("edit.ai").tap()
        try inspectAccessibility("AI setup")
        button("editor.done").tap()
        try inspectAccessibility("AI provider")
        try start("remote")
        button("home.remote").tap()
        button("remote.preset.1")
        try inspectAccessibility("remote mixer")
    }

    func testOrientationPreference() throws {
        landscape = true
        try start("locked")
        button("home.play")
        snap("locked-start")
        let first = app.windows.firstMatch.frame
        button("home.play").tap()
        button("performance.edit").tap()
        button("edit.settings").tap()
        settings("Screen")
        let lock = app.switches["settings.orientation"]
        XCTAssertEqual(lock.value as? String, "1")
        XCTAssertTrue(button("screen.Portrait").isSelected)
        snap("locked-settings")
        if UIDevice.current.userInterfaceIdiom == .pad && first.width > first.height {
            // iPadOS can reject a geometry change while the app is windowed.
            XCTAssertTrue(app.staticTexts["screen.lockUnavailable"].waitForExistence(timeout: 3))
        } else {
            XCTAssertGreaterThan(first.height, first.width, "Apply the portrait preference on launch")
        }
        button("screen.Landscape").tap()
        XCTAssertTrue(button("screen.Landscape").isSelected)
        snap("locked-landscape")
        let current = app.windows.firstMatch.frame
        XCTAssertGreaterThan(current.width, current.height, "Landscape should take effect when switching on a phone")
        lock.tap()
        XCTAssertEqual(lock.value as? String, "0")
        XCTAssertFalse(app.buttons["screen.Landscape"].exists)
        XCTAssertFalse(app.staticTexts["screen.lockUnavailable"].exists)
    }

    func testLarge() throws {
        landscape = true
        try openPlayer("large")
        snap("large")
        let last = app.buttons["preset.72"]
        // On the outer display the mixer can sit below the cues even when
        // XCTest requests landscape. Stay inside the actual cue bank.
        let bank = app.scrollViews.containing(.button, identifier: "preset.3").firstMatch
        XCTAssertTrue(bank.waitForExistence(timeout: 5))
        let frame = bank.frame
        let origin = app.coordinate(withNormalizedOffset: .zero)
        let start = origin.withOffset(CGVector(dx: frame.midX, dy: frame.maxY - 18))
        let end = origin.withOffset(CGVector(dx: frame.midX, dy: frame.minY + 18))
        for _ in 0..<36 {
            if last.exists && last.isHittable { break }
            start.press(forDuration: 0.01, thenDragTo: end, withVelocity: .fast, thenHoldForDuration: 0)
        }
        button("preset.72").tap()
        XCTAssertTrue(last.isSelected)
        XCTAssertTrue(last.label.contains("The Light on the Other Side of the Valley"))
        snap("large-last")
        button("performance.edit").tap()
        button("edit.perform").tap()
        XCTAssertTrue(button("preset.72").isSelected, "Returning from Edit should reveal the active preset")
    }
}

#if !DEBUG && targetEnvironment(simulator)
// MARK: - Release rehearsals on disposable simulators

/// Listen to the same virtual source as Keyframe. A successful notification
/// only tells us we asked the other app to move the pedal. It doesn't show
/// that iOS scheduled the background app or that CoreMIDI delivered a note.
private final class PedalMonitor: @unchecked Sendable {
    private let lock = NSLock()
    private var words: [UInt32] = []
    private var waiting: (Int, XCTestExpectation)?

    func receive(_ events: UnsafePointer<MIDIEventList>) {
        let ready: XCTestExpectation? = lock.withLock {
            for packet in events.unsafeSequence() {
                let data = UnsafeRawPointer(packet)
                    .advanced(by: MemoryLayout<MIDIEventPacket>.offset(of: \.words)!)
                    .assumingMemoryBound(to: UInt32.self)
                words.append(contentsOf: UnsafeBufferPointer(start: data, count: Int(packet.pointee.wordCount)))
            }
            guard let (count, expectation) = waiting, words.count >= count else { return nil }
            waiting = nil
            return expectation
        }
        ready?.fulfill()
    }

    func prepare(for count: Int) -> XCTestExpectation {
        lock.withLock {
            let expectation = XCTestExpectation(description: "Receive \(count) pedal words on the independent input")
            waiting = (count, expectation)
            return expectation
        }
    }

    func read() -> [UInt32] {
        lock.withLock {
            defer { words.removeAll() }
            return words
        }
    }
}

extension WalkthroughTests {
    /// Exercise the actual app container, audio device and restoration path.
    /// Opt in only on a new simulator dedicated to this rehearsal.
    func testReleaseFirstLaunchAndRecall() throws {
        guard ProcessInfo.processInfo.environment["SIMULATOR_DEVICE_NAME"] == "Keyframe Release Check" else {
            throw XCTSkip("Use a fresh simulator named Keyframe Release Check.")
        }
        continueAfterFailure = false
        XCUIDevice.shared.orientation = .landscapeLeft

        let alert = XCUIApplication(bundleIdentifier: "com.apple.springboard").alerts.firstMatch
        func decline() {
            let deny = alert.buttons.matching(NSPredicate(
                format: "label CONTAINS[c] 'Allow' AND label CONTAINS[c] 'Don'"
            )).firstMatch
            guard deny.exists else {
                snap("shipping-alert")
                XCTFail("Unexpected system prompt \(alert.label)")
                return
            }
            deny.tap()
        }

        func handlePrompts() {
            for _ in 0..<3 {
                guard alert.waitForExistence(timeout: 1.5) else { return }
                decline()
            }
        }

        func openApp(cold: Bool) {
            app.launch()
            handlePrompts()
            let play = button("home.play")
            if !cold { snap("shipping-home") }
            play.tap()
            handlePrompts()
            button("performance.edit")
            XCTAssertTrue(app.staticTexts["Audio on"].waitForExistence(timeout: 8))
            XCTAssertFalse(app.buttons["probe.render"].exists)
        }

        openApp(cold: false)
        XCTAssertTrue(app.buttons["performance.addSounds"].exists, "Use a fresh simulator.")
        XCTAssertFalse(app.buttons["preset.2"].exists)
        snap("shipping-empty")
        addFirstSampler()
        button("channel.routing").tap()
        button("picker.MIDI input").tap()
        button("option.All sources").tap()
        button("editor.done").tap()
        createAndRecallQuietPreset()
        let level = app.descendants(matching: .any)["channel.1.level"]
        let saved = try XCTUnwrap(level.value as? String)
        XCTAssertTrue((40...60).contains(Int(saved.dropLast()) ?? 0))
        snap("shipping-perform")
        button("performance.lock").tap()
        button("performance.panic").tap()
        XCTAssertFalse(button("channel.1.mute").isEnabled)
        button("performance.lock").tap()
        sendToBackground()
        app.terminate()

        openApp(cold: true)
        XCTAssertTrue(button("preset.2").isSelected)
        XCTAssertTrue(button("preset.2").label.contains("Opening, Quiet"))
        XCTAssertEqual(level.value as? String, saved)
        XCTAssertEqual(button("channel.1.edit").value as? String, "Instrument")
        rotateToPortrait()
        snap("shipping-reopened")
        button("channel.1.edit").tap()
        XCTAssertTrue(button("channel.routing").label.contains("All sources"))
        button("editor.done").tap()
        button("performance.edit").tap()
        button("edit.settings").tap()
        settings("Audio")
        snap("shipping-audio")
        button("editor.done").tap()

        // The first live input must wait for iOS. Decline access, keep the
        // channel, then make sure a cold restore never opens a blocked device.
        if app.buttons["edit.addChannel"].exists { button("edit.addChannel").tap() }
        button("edit.audio").tap()
        XCTAssertTrue(alert.waitForExistence(timeout: 8))
        let microphone = NSPredicate(format: "label CONTAINS[c] 'microphone'")
        XCTAssertTrue(alert.label.localizedCaseInsensitiveContains("microphone")
                      || alert.staticTexts.matching(microphone).firstMatch.exists)
        snap("shipping-permission")
        decline()
        let input = button("edit.channel.2")
        expect(input, "value CONTAINS %@", "Mic access off")
        button("edit.perform").tap()
        let notice = app.descendants(matching: .any)["audio.permission"]
        XCTAssertTrue(notice.waitForExistence(timeout: 5))
        XCTAssertEqual(level.value as? String, saved)
        snap("shipping-denied")
        sendToBackground()
        app.terminate()
        app.launch()
        button("home.play").tap()
        XCTAssertTrue(notice.waitForExistence(timeout: 8))
        XCTAssertFalse(alert.exists)
        XCTAssertEqual(level.value as? String, saved)
        XCTAssertTrue(button("preset.2").isSelected)
        button("performance.panic").tap()
        button("channel.2.edit").tap()
        snap("shipping-input")
        button("channel.delete").tap()
        app.alerts.buttons["Delete channel"].tap()
        XCTAssertTrue(notice.waitForNonExistence(timeout: 4))
        XCTAssertTrue(app.staticTexts["Audio on"].waitForExistence(timeout: 5))
        XCTAssertEqual(level.value as? String, saved)
        // Prove that the real preferences and the document survive together
        // after leaving the app, with no simulator fixture to seed either one.
        button("performance.edit").tap()
        button("edit.settings").tap()
        settings("Appearance")
        XCTAssertTrue(button("theme.studio").isSelected)
        XCTAssertTrue(button("appearance.Auto").isSelected)
        button("appearance.Light").tap()
        button("theme.ice").tap()
        XCTAssertTrue(button("theme.ice").isSelected)
        button("editor.done").tap()
        button("edit.perform").tap()
        XCTAssertEqual(level.value as? String, saved)
        sendToBackground()
        app.terminate()
        app.launch()
        XCTAssertEqual(button("home.appearance").value as? String, "Ice, Light")
        button("home.play").tap()
        XCTAssertTrue(app.staticTexts["Audio on"].waitForExistence(timeout: 8))
        XCTAssertTrue(button("preset.2").isSelected)
        XCTAssertEqual(level.value as? String, saved)
        XCTAssertFalse(notice.exists)
        snap("shipping-theme")
        print("Release retained Ice, Light, the active preset and saved level.")
        print("Release denied microphone access, restored the show and removed the blocked input.")
        print("Release first launch, save, Panic, relaunch and recall passed at \(saved).")
    }

    /// The separate MIDIPeer app publishes virtual ports in this simulator.
    /// Its channel, message and device choices must survive a real cold start.
    func testReleaseMIDIPedalAndRack() throws {
        guard ProcessInfo.processInfo.environment["SIMULATOR_DEVICE_NAME"] == "Keyframe MIDI Check" else {
            throw XCTSkip("Use a fresh Keyframe MIDI Check simulator with the MIDIPeer helper installed.")
        }
        continueAfterFailure = false
        XCUIDevice.shared.orientation = .landscapeLeft
        // An interrupted test can leave the peer and its ports behind. Take
        // the baseline only after that instance has left the simulator.
        let peer = XCUIApplication(bundleIdentifier: "com.keyframe.qa.MIDIPeer")
        if peer.state != .notRunning { peer.terminate() }
        addTeardownBlock { @MainActor in
            if peer.state != .notRunning { peer.terminate() }
        }

        // Observe both endpoints independently. Keeping this client alive
        // separates device removal from the simulator exiting its MIDI service
        // when both music apps have quit.
        var observer = MIDIClientRef()
        XCTAssertEqual(MIDIClientCreateWithBlock("Verify virtual ports" as CFString, &observer, nil), noErr)
        defer { MIDIClientDispose(observer) }
        let monitor = PedalMonitor()
        var port = MIDIPortRef()
        XCTAssertEqual(MIDIInputPortCreateWithProtocol(observer, "Pedal check" as CFString, ._1_0, &port) { events, _ in
            monitor.receive(events)
        }, noErr)
        defer { MIDIPortDispose(port) }
        let initialSources = MIDIGetNumberOfSources()
        let initialDestinations = MIDIGetNumberOfDestinations()
        app.launch()
        button("home.play").tap()
        XCTAssertTrue(app.buttons["performance.addSounds"].waitForExistence(timeout: 8), "Use an empty simulator.")
        addFirstSampler()
        button("editor.done").tap()
        createAndRecallQuietPreset()
        // No keyboard notes should reach the speakers during this check.
        XCTAssertEqual(button("channel.1.edit").value as? String, "MIDI input off")

        let pedal = "Soundcheck pedal"
        let rack = "Soundcheck rack"
        peer.launchEnvironment["KEYFRAME_PEDAL_ID"] = signalID
        let activity = app.descendants(matching: .any)["performance.midi"]
        let level = app.descendants(matching: .any)["channel.1.level"]
        let pad = app.buttons["preset.2"]

        func send(_ command: String, _ words: [UInt32], line: UInt = #line) {
            let arrived = monitor.prepare(for: words.count)
            signal(command)
            let result = XCTWaiter.wait(for: [arrived], timeout: 4)
            let received = monitor.read()
            print("Independent MIDI input \(command): \(received.map { String($0, radix: 16) })")
            if result != .completed || words != received {
                print("Before waking peer: \(peer.state.rawValue)")
                peer.activate()
                snap("wire-peer-diagnostic")
                XCTFail("Independent CoreMIDI input expected \(words) but got \(received) for \(command). \(peer.debugDescription)", line: line)
            }
        }

        func connect() {
            peer.launch()
            XCTAssertTrue(peer.staticTexts["Ready"].waitForExistence(timeout: 5), peer.debugDescription)
            XCTAssertEqual(peer.staticTexts["rack.messages"].label, "No messages")
            app.activate()
            expect(activity, "label == %@", "1 MIDI input")
            XCTAssertEqual(MIDIGetNumberOfSources(), initialSources + 1)
            XCTAssertEqual(MIDIGetNumberOfDestinations(), initialDestinations + 1)
            let sources = (0..<MIDIGetNumberOfSources()).map { MIDIGetSource($0) }.filter { source in
                var name: Unmanaged<CFString>?
                guard MIDIObjectGetStringProperty(source, kMIDIPropertyName, &name) == noErr else { return false }
                return name?.takeRetainedValue() as String? == pedal
            }
            XCTAssertEqual(sources.count, 1)
            if let source = sources.first {
                XCTAssertEqual(MIDIPortConnectSource(port, source, nil), noErr)
            }
        }

        func recallAndReadRack(_ capture: String) {
            button("preset.1").tap()
            XCTAssertFalse(pad.isSelected)
            send("note", [0x2092_2464, 0x2082_2400])
            let selected = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in pad.isSelected }, object: pad)
            XCTAssertEqual(XCTWaiter.wait(for: [selected], timeout: 4), .completed)
            snap("wire-" + capture)
            peer.activate()
            let messages = peer.staticTexts["rack.messages"]
            // The peer lists every packet. A second copy or a different
            // output channel must fail this check too.
            expect(messages, "label == %@", "Channel 4 · CC 69 = 5")
            snap("rack-" + capture)
            XCTAssertEqual(messages.label, "Channel 4 · CC 69 = 5")
            app.activate()
        }

        connect()
        defer { peer.terminate() }
        button("channel.1.edit").tap()
        button("tab.MIDI").tap()
        button("channel.learnCC").tap()
        send("learn", [0x20B2_0B28])
        let controller = button("picker.Controller")
        expect(controller, "value == %@", pedal)
        XCTAssertEqual(button("picker.Control channel").value as? String, "Channel 3")
        snap("wire-controller")
        button("editor.done").tap()
        send("learn", [0x20B2_0B28])
        expect(level, "value == %@", "31%")
        send("move", [0x20B2_0B4B])
        expect(level, "value == %@", "59%")
        snap("wire-level")
        button("performance.edit").tap()
        button("edit.settings").tap()
        settings("MIDI output")
        button("output.scan").tap()
        let destination = button("picker.Send to")
        destination.tap()
        button("option.\(rack)").tap()
        button("picker.Output channel").tap()
        button("option.Channel 4").tap()
        snap("wire-output")
        button("editor.done").tap()

        peer.activate()
        XCTAssertEqual(peer.staticTexts["rack.messages"].label, "No messages")
        app.activate()
        button("preset.2.edit").tap()
        button("tab.MIDI").tap()
        button("song.learn").tap()
        send("note", [0x2092_2464, 0x2082_2400])
        XCTAssertTrue(app.staticTexts["Note 36"].waitForExistence(timeout: 4))
        XCTAssertEqual(button("picker.Trigger source").value as? String, pedal)
        XCTAssertEqual(button("picker.Trigger channel").value as? String, "Channel 3")
        button("song.addMessage").tap()
        button("message.type.Control change").tap()
        button("message.preset.6").tap()
        button("editor.done").tap()
        XCTAssertTrue(button("song.message.1").label.contains("CC 69 = 5"))
        snap("wire-preset")
        button("editor.done").tap()
        button("edit.perform").tap()
        recallAndReadRack("recalled")

        peer.terminate()
        expect(activity, "label == %@", "0 MIDI inputs")
        XCTAssertEqual(MIDIGetNumberOfSources(), initialSources)
        XCTAssertEqual(MIDIGetNumberOfDestinations(), initialDestinations)
        sendToBackground()
        app.terminate()
        app.launch()
        button("home.play").tap()
        button("channel.1.edit").tap()
        button("tab.MIDI").tap()
        XCTAssertEqual(controller.value as? String, "\(pedal) (offline)")
        snap("wire-offline")
        button("editor.done").tap()
        button("performance.edit").tap()
        button("edit.settings").tap()
        settings("MIDI output")
        XCTAssertEqual(destination.value as? String, "\(rack) (offline)")
        button("editor.done").tap()
        button("edit.perform").tap()

        connect()
        send("learn", [0x20B2_0B28])
        expect(level, "value == %@", "31%")
        send("move", [0x20B2_0B4B])
        expect(level, "value == %@", "59%")
        recallAndReadRack("reconnected")
        print("CoreMIDI before and after reconnect. CC 11 moved to 31% and 59%. Note 36 recalled Quiet. One CC 69 value 5 on channel 4.")
    }
}
#endif

/// This test peer never advertises or accepts a connection from outside the simulator.
/// Assert the actual commands and channel IDs in addition to the local optimistic updates.
private final class LoopbackHost: @unchecked Sendable {
    private let listener: NWListener
    private let queue = DispatchQueue(label: "test.remote.peer")
    private var peer: NWConnection?
    private let channelIDs = (0..<12).map { _ in UUID().uuidString }
    let mutedLastChannel = XCTestExpectation(description: "Mute the last channel by ID")
    private var received = Set<String>()
    private var presetTaps: [Int] = []
    private var muteTaps: [Bool] = []
    var recalls: [Int] { queue.sync { presetTaps } }
    var mutes: [Bool] { queue.sync { muteTaps } }
    let expected = ["selectPreset", "setChannelMuted", "setMasterVolume", "setChannelVolume", "setChannelPan"]
        .map { XCTestExpectation(description: $0) }

    var port: UInt16? { listener.port?.rawValue }

    init() throws {
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: .any)
        listener = try NWListener(using: parameters)
    }

    func start(_ ready: XCTestExpectation) {
        listener.stateUpdateHandler = { state in
            if case .ready = state { ready.fulfill() }
        }
        listener.newConnectionHandler = { [weak self] connection in
            guard let self else { return }
            self.peer = connection
            connection.start(queue: self.queue)
            self.read()
        }
        listener.start(queue: queue)
    }

    func dropPeer() {
        queue.sync {
            peer?.cancel()
            peer = nil
        }
    }

    func stop() {
        queue.sync {
            peer?.cancel()
            listener.cancel()
        }
    }

    func replaceShowWithoutSelection() {
        queue.sync {
            send(["presets": [["name": "Overture", "id": UUID().uuidString, "order": 0]],
                  "channels": [], "masterVolume": 0.9])
        }
    }

    private func send(_ state: [String: Any]) {
        guard let bytes = try? JSONSerialization.data(withJSONObject: state) else { return }
        var size = UInt32(bytes.count).bigEndian
        var packet = Data(bytes: &size, count: 4)
        packet.append(bytes)
        peer?.send(content: packet, completion: .idempotent)
    }

    private func read() {
        peer?.receive(minimumIncompleteLength: 4, maximumLength: 4) { [weak self] data, _, _, _ in
            guard let data, data.count == 4 else { return }
            let length = Int(data.withUnsafeBytes { $0.loadUnaligned(as: UInt32.self).bigEndian })
            guard 0 < length && length < 8_192 else { return }
            self?.peer?.receive(minimumIncompleteLength: length, maximumLength: length) { [weak self] bytes, _, _, _ in
                guard let bytes, let command = try? JSONSerialization.jsonObject(with: bytes) as? [String: Any] else { return }
                self?.handle(command)
                self?.read()
            }
        }
    }

    private func handle(_ message: [String: Any]) {
        guard let command = message["command"] as? String else { return }
        if command == "requestPresets" {
            let state: [String: Any] = [
                // Mac hosts send sections with the parent song’s key as text.
                "presets": [
                    ["id": UUID().uuidString, "name": "Intro", "order": 0, "songName": "Morning",
                     "rootNote": "Db", "scale": "Major", "bpm": 84],
                    ["id": UUID().uuidString, "name": "Verse", "order": 1, "songName": "River",
                     "rootNote": "Ab", "scale": "Harmonic Minor", "bpm": 108]
                ],
                "activePresetIndex": 0, "masterVolume": 1.0,
                "channels": channelIDs.enumerated().map {
                    ["id": $0.element, "name": $0.offset == 0 ? "Piano" : "Layer \($0.offset + 1)",
                     "volume": 0.8, "order": $0.offset] as [String: Any]
                }
            ]
            send(state)
            return
        }
        if command == "setChannelMuted", message["channelID"] as? String == channelIDs.last, message["value"] as? Bool == true {
            mutedLastChannel.fulfill()
            return
        }
        if command.hasPrefix("setChannel"), message["channelID"] as? String != channelIDs.first { return }
        if command == "selectPreset", let index = message["index"] as? Int { presetTaps.append(index) }
        if command == "setChannelMuted", let muted = message["value"] as? Bool { muteTaps.append(muted) }
        let value = message["value"] as? Double ?? -1
        switch command {
        case "selectPreset": guard message["index"] as? Int == 1 else { return }
        case "setChannelMuted": guard message["value"] as? Bool == true else { return }
        case "setChannelVolume", "setMasterVolume": guard (0.40...0.60).contains(value) else { return }
        case "setChannelPan": guard value > 0.2 else { return }
        default: return
        }
        if received.insert(command).inserted {
            expected.first { $0.expectationDescription == command }?.fulfill()
        }
    }
}

extension WalkthroughTests {
    func testScanAndMakePortablePreviewsAwayFromStage() throws {
        // mac-show creates its own exchange folder. No iCloud or third-party
        // AU is needed to test preview consent, scanning and navigation.
        app.launchEnvironment["KEYFRAME_UI_LIBRARY"] = UUID().uuidString
        try start("mac-show")
        button("home.sync").tap()
        button("sync.sounds").tap()
        let search = app.textFields["sounds.search"]
        XCTAssertTrue(search.waitForExistence(timeout: 10))
        search.tap()
        search.typeText("sampler")
        button("sounds.unit.aumu/samp/appl").tap()
        let listen = app.buttons["sounds.listen.Warm pad"]
        XCTAssertFalse(listen.exists)
        button("sounds.preview").tap()
        app.alerts.buttons["Cancel"].tap()
        XCTAssertFalse(listen.exists)
        button("sounds.preview").tap()
        app.alerts.buttons["Make previews"].tap()
        XCTAssertTrue(listen.waitForExistence(timeout: 22))
        // This only reappears once all the sampler voices, including those
        // after the first visible result, have rendered and finished saving.
        XCTAssertTrue(app.buttons["sounds.preview"].waitForExistence(timeout: 90))
        XCTAssertTrue(listen.isEnabled)
        snap("sampler-previews")
        button("sounds.back").tap()
        XCTAssertTrue(app.buttons["sounds.unit.aumu/samp/appl"].exists)
        button("editor.done").tap()
        XCTAssertTrue(button("sync.sounds").isHittable)
        XCTAssertFalse(app.buttons["performance.edit"].exists)
    }
}

extension WalkthroughTests {
    private func requireBloom() throws {
        func code(_ text: String) -> OSType { text.utf8.reduce(0) { ($0 << 8) | UInt32($1) } }
        let bloom = AudioComponentDescription(componentType: kAudioUnitType_Effect, componentSubType: code("blm1"),
                                              componentManufacturer: code("Blom"), componentFlags: 0, componentFlagsMask: 0)
        try XCTSkipIf(AVAudioUnitComponentManager.shared().components(matching: bloom).isEmpty,
                      "Install Bloom on the simulator to test the live guitar rig.")
        app.launchEnvironment["KEYFRAME_UI_PROBE"] = "guitar"
    }

    func testAcousticSetupExplainsMissingBloomBeforeCreate() throws {
        app.launchEnvironment["KEYFRAME_UI_MISSING_BLOOM"] = "1"
        try openPlayer("empty")
        button("performance.edit").tap()
        button("edit.acoustic").tap()
        let retry = button("acoustic.retry")
        XCTAssertTrue(retry.isHittable)
        XCTAssertTrue(app.staticTexts["acoustic.error"].label.contains("Bloom"))
        XCTAssertFalse(button("editor.done").isEnabled)
        snap("AcousticMissing")
        retry.tap()
        XCTAssertTrue(button("acoustic.retry").isHittable)
        XCTAssertFalse(button("editor.done").isEnabled)
        button("editor.cancel").tap()
        XCTAssertTrue(button("edit.acoustic").isEnabled)
        XCTAssertEqual(button("edit.power").label, "Stop audio")
    }

    func testSaveAcousticSessionWithoutChangingTheOpenShow() throws {
        try requireBloom()
        app.launchEnvironment["KEYFRAME_UI_LIBRARY"] = UUID().uuidString
        try openPlayer("probe")
        let dry = try peak()
        XCTAssertGreaterThan(dry, 0.01)
        button("performance.edit").tap()
        XCTAssertFalse(app.buttons["edit.acoustic"].exists)
        button("edit.settings").tap()
        settings("Session")
        button("session.acoustic").tap()
        let save = app.buttons.matching(NSPredicate(format: "identifier == 'editor.done' AND label == 'Save'")).firstMatch
        XCTAssertTrue(save.wait(for: \.isEnabled, toEqual: true, timeout: 24))
        button("acoustic.key.D").tap()
        snap("SaveAcoustic")
        save.tap()
        XCTAssertTrue(app.staticTexts["session.acousticSaved"].waitForExistence(timeout: 10))
        XCTAssertTrue(app.staticTexts["Sound check"].exists)
        snap("SeparateAcoustic")
        button("editor.done").tap()
        XCTAssertEqual(button("edit.power").label, "Stop audio")
        button("edit.perform").tap()
        XCTAssertTrue(button("preset.1").isSelected)
        XCTAssertEqual(try peak(), dry, accuracy: 0.002)
        XCTAssertFalse(app.buttons["bloom.arm"].exists)
        button("performance.edit").tap()
        button("edit.power").tap()
        button("edit.settings").tap()
        settings("Session")
        button("session.load").tap()
        button("session.load.Acoustic").tap()
        XCTAssertTrue(app.buttons["edit.channel.1"].waitForExistence(timeout: 60))
        XCTAssertEqual(button("edit.power").label, "Start audio")
        button("audio.resume").tap()
        button("edit.perform").tap()
        XCTAssertEqual(button("bloom.arm").value as? String, "Off, guitar only")
        XCTAssertTrue(button("preset.1").label.contains("D Major"))
        XCTAssertGreaterThan(try peak(), 0.01)
    }

    func testBuildAcousticRigWithoutMacAndReopenItDisarmed() throws {
        try requireBloom()
        app.launchEnvironment["KEYFRAME_UI_LIBRARY"] = UUID().uuidString
        try openPlayer("empty")
        button("performance.edit").tap()
        button("edit.acoustic").tap()
        let create = button("editor.done")
        XCTAssertTrue(create.wait(for: \.isEnabled, toEqual: true, timeout: 30))
        XCTAssertTrue(button("acoustic.key.G").isSelected)
        button("acoustic.key.D").tap()
        button("acoustic.scale.Minor").tap()
        button("acoustic.bpm.up").tap()
        XCTAssertTrue(button("acoustic.key.D").isSelected)
        XCTAssertTrue(button("acoustic.scale.Minor").isSelected)
        snap("AcousticSetup")
        button("editor.cancel").tap()
        XCTAssertEqual(button("edit.power").label, "Stop audio")
        button("edit.acoustic").tap()
        XCTAssertTrue(create.wait(for: \.isEnabled, toEqual: true, timeout: 30))
        button("acoustic.key.D").tap()
        button("acoustic.scale.Minor").tap()
        button("acoustic.bpm.up").tap()
        create.tap()
        XCTAssertTrue(app.buttons["edit.channel.1"].waitForExistence(timeout: 60))
        XCTAssertTrue(app.buttons["edit.channel.1"].isHittable)
        XCTAssertFalse(app.buttons["edit.acoustic"].exists)
        XCTAssertEqual(button("edit.power").label, "Start audio")
        snap("AcousticReady")
        button("audio.resume").tap()
        button("edit.perform").tap()
        let arm = button("bloom.arm")
        XCTAssertTrue(arm.isEnabled)
        XCTAssertEqual(arm.value as? String, "Off, guitar only")
        let level = app.descendants(matching: .any)["channel.1.level"]
        XCTAssertEqual(level.value as? String, "74%")
        let dry = try peak()
        XCTAssertGreaterThan(dry, 0.01)
        let chorus = button("preset.3")
        chorus.tap()
        XCTAssertTrue(chorus.isSelected)
        XCTAssertTrue(chorus.label.contains("D Minor"), chorus.label)
        XCTAssertTrue(chorus.label.contains("87"), chorus.label)
        XCTAssertEqual(level.value as? String, "74%")
        arm.tap()
        expect(arm, "value == %@", "On")
        snap("AcousticPlaying")
        sendToBackground()
        app.terminate()
        try openPlayer("restore")
        XCTAssertTrue(chorus.isSelected)
        XCTAssertEqual(arm.value as? String, "Off, guitar only")
        XCTAssertEqual(try peak(), dry, accuracy: 0.002)
        snap("AcousticRestored")
    }

    func testBloomDisconnectClosesEditorAndKeepsTheLiveMix() throws {
        try requireBloom()
        try start("duo-guitar")
        button("home.play").tap()
        XCTAssertTrue(app.buttons["bloom.arm"].waitForExistence(timeout: 60))
        button("bloom.next").tap()
        let cue = app.buttons["preset.2"]
        XCTAssertTrue(cue.wait(for: \.isSelected, toEqual: true, timeout: 5))
        let dry = try peak()
        XCTAssertGreaterThan(dry, 0.01)
        let arm = button("bloom.arm")
        arm.tap()
        expect(arm, "value == %@", "On")
        button("channel.1.edit").tap()
        let editor = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH 'effect.editor.'")).firstMatch
        XCTAssertTrue(editor.waitForExistence(timeout: 8))
        if !editor.isHittable { app.swipeUp() }
        editor.tap()
        let done = app.buttons.matching(NSPredicate(format: "identifier == 'editor.done' AND label == 'Done'")).firstMatch
        XCTAssertTrue(done.waitForExistence(timeout: 20))
        snap("BloomEditorLive")
        if ProcessInfo.processInfo.environment["KEYFRAME_UI_EXPECT_BLOOM_EXIT"] == "1" {
            // An external simulator rehearsal can end the extension process here.
            print("Keyframe is ready for the Bloom extension to exit.")
        } else {
            signal("bloom-disconnected")
        }
        XCTAssertTrue(done.waitForNonExistence(timeout: 45))
        XCTAssertTrue(app.buttons["plugin.retry"].waitForExistence(timeout: 10))
        XCTAssertTrue(app.buttons["plugin.retry"].wait(for: \.isHittable, toEqual: true, timeout: 5))
        snap("BloomDisconnected")
        button("editor.done").tap()
        XCTAssertTrue(cue.isSelected)
        XCTAssertEqual(try peak(), dry, accuracy: 0.002)
        let retry = button("bloom.retry")
        XCTAssertTrue(retry.isHittable)
        snap("BloomStageRecovery")
        retry.tap()
        XCTAssertTrue(arm.waitForExistence(timeout: 40))
        XCTAssertEqual(arm.value as? String, "Off, guitar only")
        XCTAssertEqual(try peak(), dry, accuracy: 0.002)
        XCTAssertTrue(cue.isSelected)
        arm.tap()
        expect(arm, "value == %@", "On")
        button("performance.panic").tap()
        XCTAssertEqual(try peak(), dry, accuracy: 0.002)
        snap("BloomResumed")
    }

    /// A real Bloom AU, four independent sampler strips, and a simulated MIDI foot controller.
    func testGuitarFootswitchesAndPanicKeepDryAudioLive() throws {
        try requireBloom()
        app.launchEnvironment["KEYFRAME_UI_RETRY_BLOOM"] = "1"
        try start("duo-guitar")
        button("home.play").tap()
        XCTAssertTrue(app.buttons["performance.edit"].waitForExistence(timeout: 60))
        XCTAssertTrue(button("bloom.retry").isEnabled)
        let level = app.descendants(matching: .any)["channel.1.level"]
        let initial = try XCTUnwrap(level.value as? String)
        let dry = try peak()
        XCTAssertGreaterThan(dry, 0.01)
        button("performance.mixer").tap()
        XCTAssertFalse(level.exists)
        snap("GuitarRetryWithoutMixer")
        button("bloom.retry").tap()
        let arm = app.buttons["bloom.arm"]
        XCTAssertTrue(arm.waitForExistence(timeout: 40))
        XCTAssertTrue(arm.isEnabled)
        XCTAssertEqual(arm.value as? String, "Off, guitar only")
        XCTAssertEqual(try peak(), dry, accuracy: 0.002)
        button("performance.mixer").tap()
        XCTAssertEqual(level.value as? String, initial)
        button("performance.lock").tap()
        XCTAssertEqual(level.value as? String, initial + ", locked")
        XCTAssertFalse(app.buttons["channel.1.mute"].isEnabled)
        button("bloom.next").tap()
        XCTAssertTrue(app.buttons["preset.2"].wait(for: \.isSelected, toEqual: true, timeout: 6))
        signal("next")
        XCTAssertTrue(app.buttons["preset.3"].wait(for: \.isSelected, toEqual: true, timeout: 6))
        let cue = app.buttons["preset.3"]
        let actionable = app.buttons["performance.panic"]
        for orientation: UIDeviceOrientation in [.landscapeLeft, .portrait] {
            XCUIDevice.shared.orientation = orientation
            XCTAssertTrue(cue.wait(for: \.isHittable, toEqual: true, timeout: 8))
            XCTAssertTrue(cue.isSelected)
            XCTAssertTrue(actionable.isHittable)
            XCTAssertTrue(arm.isHittable)
            XCTAssertGreaterThanOrEqual(arm.frame.height, 44)
            XCTAssertEqual(level.value as? String, initial + ", locked")
        }
        signal("bloom")
        expect(arm, "value == %@", "On")
        XCTAssertGreaterThan(try peak(), 0.01)
        button("performance.mixer").tap()
        XCTAssertFalse(level.exists)
        signal("previous")
        XCTAssertTrue(app.buttons["preset.2"].wait(for: \.isSelected, toEqual: true, timeout: 6))
        XCTAssertEqual(arm.value as? String, "On")
        XCTAssertGreaterThan(try peak(), 0.01)
        signal("panic")
        expect(arm, "value == %@", "Off, guitar only")
        button("performance.mixer").tap()
        XCTAssertEqual(level.value as? String, initial + ", locked")
        XCTAssertFalse(app.buttons["channel.1.mute"].isEnabled)
        XCTAssertEqual(try peak(), dry, accuracy: 0.002)
        arm.tap()
        expect(arm, "value == %@", "On")
        button("performance.panic").tap()
        expect(arm, "value == %@", "Off, guitar only")
        XCTAssertEqual(try peak(), dry, accuracy: 0.002)
        snap("GuitarOnlyAfterPanic")
    }

    func testMonoJackOnlyChangesAtSoundcheckAndFeedsBothSides() throws {
        app.launchEnvironment["KEYFRAME_UI_PROBE"] = "stereo"
        try openPlayer("probe")
        func peaks() throws -> [Float] {
            let measure = button("probe.render")
            measure.tap()
            let value = try XCTUnwrap(measure.value as? String)
            let pair = value.split(separator: ",").compactMap { Float($0) }
            return try XCTUnwrap(pair.count == 2 ? pair : nil, "Expected two peaks, got \(value)")
        }
        let stereo = try peaks()
        XCTAssertGreaterThan(stereo[0], 0.1)
        XCTAssertEqual(stereo[1], stereo[0] / 4, accuracy: 0.002)
        button("channel.1.edit").tap()
        let jack = button("picker.Input jack")
        XCTAssertFalse(jack.isEnabled)
        XCTAssertEqual(jack.value as? String, "Full input")
        button("editor.done").tap()
        button("performance.edit").tap()
        button("edit.power").tap()
        button("edit.channel.1").tap()
        XCTAssertTrue(button("picker.Input jack").isEnabled)
        button("picker.Input jack").tap()
        snap("JackSelection")
        button("option.Input 2 · Mono").tap()
        XCTAssertEqual(button("picker.Input jack").value as? String, "Input 2 · Mono")
        snap("MonoInput")
        button("editor.done").tap()
        button("audio.resume").tap()
        button("edit.perform").tap()
        for value in try peaks() { XCTAssertEqual(value, stereo[1], accuracy: 0.002) }
        signal("fallback-mic")
        let warning = app.descendants(matching: .any)["audio.jack"]
        XCTAssertTrue(warning.waitForExistence(timeout: 5))
        for value in try peaks() { XCTAssertLessThan(value, 0.0001) }
        XCTAssertEqual(button("channel.1.mute").value as? String, "Unmuted")
        snap("JackOffline")
        button("performance.edit").tap()
        button("edit.power").tap()
        button("audio.resume").tap()
        button("edit.perform").tap()
        XCTAssertTrue(warning.waitForNonExistence(timeout: 5))
        for value in try peaks() { XCTAssertEqual(value, stereo[1], accuracy: 0.002) }
    }

    func testBufferCanOnlyBeAdjustedAtSoundcheck() throws {
        try openSettings("probe")
        settings("Audio")
        let control = app.switches["audio.shortBuffer"]
        XCTAssertTrue(control.waitForExistence(timeout: 5))
        XCTAssertFalse(control.isEnabled)
        XCTAssertEqual(control.value as? String, "0")
        button("editor.done").tap()
        button("edit.power").tap()
        button("edit.settings").tap()
        settings("Audio")
        XCTAssertTrue(control.isEnabled)
        if !control.isHittable { app.swipeUp() }
        control.tap()
        XCTAssertEqual(control.value as? String, "1")
        snap("ShortBuffer")
        button("editor.done").tap()
        button("audio.resume").tap()
        button("edit.settings").tap()
        settings("Audio")
        XCTAssertFalse(control.isEnabled)
        XCTAssertEqual(control.value as? String, "1")
        button("editor.done").tap()
        button("edit.perform").tap()
        XCTAssertGreaterThan(try peak(), 0.01)
    }
}

extension WalkthroughTests {
    func testSwitchboardRestoresLayoutAndSavedMixAfterRelaunch() throws {
        app.launchEnvironment["KEYFRAME_UI_LIBRARY"] = UUID().uuidString
        try openPlayer("switchboard")
        button("performance.edit").tap()
        XCTAssertTrue(button("setup.board").isSelected)
        button("setup.runSheet").tap()
        button("preset.6").tap()
        button("setup.grid").tap()
        let cell = button("setup.cell.6.2")
        XCTAssertEqual(cell.value as? String, "55%")
        cell.tap()
        app.switches["mix.2.mute"].tap()
        button("editor.done").tap()
        XCTAssertEqual(cell.value as? String, "Off")
        button("preset.6").tap()
        XCTAssertTrue(button("preset.6").isSelected)
        button("edit.perform").tap()
        XCTAssertEqual(button("channel.2.mute").value as? String, "Muted")
        sendToBackground()
        app.terminate()

        // The second process has no test set to import. Read the saved document
        // and the per-device layout preference from the previous launch.
        try openPlayer("restore")
        XCTAssertTrue(button("preset.6").isSelected)
        XCTAssertEqual(button("channel.2.mute").value as? String, "Muted")
        button("performance.edit").tap()
        XCTAssertTrue(button("setup.grid").isSelected)
        XCTAssertTrue(button("preset.6").isSelected)
        XCTAssertEqual(button("setup.cell.6.2").value as? String, "Off")
        button("setup.board").tap()
        XCTAssertEqual(button("setup.mix.2").value as? String, "Off")
    }
}
