import AudioToolbox
import SwiftUI
import XCTest

// The app sources are compiled into this bundle rather than hosted in the app, so
// tests run without launching Keyframe or touching saved sessions.
final class SmokeTests: XCTestCase {
    func testSessionRoundTrips() throws {
        let session = Session.defaultSession()
        let decoded = try JSONDecoder().decode(Session.self, from: JSONEncoder().encode(session))
        XCTAssertEqual(decoded, session)
    }
}

final class PerformanceLayoutTests: XCTestCase {
    func testPadStatusAccountsForReservedSourcesAndBothTypesOfSplitMap() {
        var strip = ChannelConfiguration(midiSourceName: "Pads")
        var mapping = ChordMapping.defaultMapping
        XCTAssertNil(strip.padRoute(source: "Other", online: true, mapping: mapping))
        XCTAssertEqual(strip.padRoute(source: "Pads", online: true, mapping: mapping), .targetNeeded)
        strip.midiSourceName = "__none__"
        strip.isSingleNoteTarget = true
        XCTAssertEqual(strip.padRoute(source: nil, online: false, mapping: mapping), .sourceNeeded)
        XCTAssertEqual(strip.padRoute(source: "Pads", online: false, mapping: mapping), .offline)
        XCTAssertEqual(strip.padRoute(source: "Pads", online: true, mapping: mapping), .mappingNeeded)
        mapping.secondaryZoneEnabled = true
        XCTAssertEqual(strip.padRoute(source: "Pads", online: true, mapping: mapping), .mappingNeeded)
        mapping.secondaryStartNote = 48
        XCTAssertEqual(strip.padRoute(source: "Pads", online: true, mapping: mapping), .ready)
        mapping.secondaryStartNote = nil
        mapping.secondaryButtonMap = [70: 1]
        XCTAssertEqual(strip.padRoute(source: "Pads", online: true, mapping: mapping), .ready)
        mapping.secondaryZoneEnabled = false
        strip.isChordPadTarget = true
        XCTAssertEqual(strip.padRoute(source: "Pads", online: true, mapping: mapping), .ready)
        mapping.buttonMap = [:]
        XCTAssertEqual(strip.padRoute(source: "Pads", online: true, mapping: mapping), .mappingNeeded)
    }

    func testInputPickerKeepsTheRouteAndDisplayNameTogether() throws {
        let channel = ChannelConfiguration(kind: .audioInput, name: "Vocal",
            audioInputPortUID: "offline", audioInputDisplayName: "Studio")
        let port = AudioRoutePort(id: "usb", name: "Stage", channelCount: 2)
        XCTAssertNil(channel.selectingAudioInput("offline", from: [port]))
        XCTAssertNil(channel.selectingAudioInput("usb", from: []))
        let selected = try XCTUnwrap(channel.selectingAudioInput("usb", from: [port]))
        XCTAssertEqual(selected.id, channel.id)
        XCTAssertEqual(selected.audioInputPortUID, "usb")
        XCTAssertEqual(selected.audioInputDisplayName, "Stage")
        let current = try XCTUnwrap(selected.selectingAudioInput(nil, from: [port]))
        XCTAssertNil(current.audioInputPortUID)
        XCTAssertNil(current.audioInputDisplayName)
    }

    func testSetupAndStageTextContrast() {
        // Color.Resolved exposes linear (already decoded) sRGB components.
        var environment = EnvironmentValues()
        func luminance(_ color: Color) -> Float {
            let c = color.resolve(in: environment)
            XCTAssertEqual(c.opacity, 1)
            return 0.2126 * c.linearRed + 0.7152 * c.linearGreen + 0.0722 * c.linearBlue
        }
        func check(_ ink: Color, on surface: Color, line: UInt = #line) {
            let a = luminance(ink), b = luminance(surface)
            let ratio = (max(a, b) + 0.05) / (min(a, b) + 0.05)
            XCTAssertGreaterThanOrEqual(ratio, 4.5, "\(ink) on \(surface)", line: line)
        }

        for surface in [ThemeColors.setup.windowBackground, ThemeColors.setup.sectionBackground] {
            for ink in [ThemeColors.setup.primaryText, ThemeColors.setup.detailText, ThemeColors.setup.secondaryText, ThemeColors.setup.success,
                        ThemeColors.setup.accentInk, ThemeColors.setup.error, ThemeColors.setup.input] {
                check(ink, on: surface)
            }
        }
        for surface in [ThemeColors.stage.windowBackground, ThemeColors.stage.sectionBackground, ThemeColors.stage.controlBackground] {
            for ink in [ThemeColors.stage.primaryText, ThemeColors.stage.secondaryText, ThemeColors.stage.accentInk, ThemeColors.stage.input,
                        ThemeColors.stage.success, ThemeColors.stage.warning, ThemeColors.stage.error] {
                check(ink, on: surface)
            }
        }
        check(ThemeColors.setup.secondaryText, on: ThemeColors.setup.disabledFill)
        for style in [ColorScheme.light, .dark] {
            environment.colorScheme = style
            let background = luminance(ThemeColors.editor.canvas)
            XCTAssertEqual(background < 0.1, style == .dark, "The channel follows the presenting screen")
            for surface in [ThemeColors.editor.canvas, ThemeColors.editor.surface, ThemeColors.editor.field] {
                for text in [ThemeColors.editor.ink, ThemeColors.editor.secondary, ThemeColors.editor.accent,
                             ThemeColors.editor.positive, ThemeColors.editor.danger] {
                    check(text, on: surface)
                }
            }
            for button in [PanelButtonStyle.Kind.primary, .secondary, .live, .lit, .panic] {
                check(button.ink, on: button.fill)
            }
            check(ThemeColors.editor.secondary, on: ThemeColors.editor.disabledFill)
        }
    }

    func testPadGridKeepsPlayableTargetsFromOneToTwoThousandPresets() {
        for size in [
            CGSize(width: 320, height: 198), CGSize(width: 430, height: 570),
            CGSize(width: 686, height: 690), CGSize(width: 1180, height: 720)
        ] {
            for count in [0, 1, 2, 3, 4, 7, 12, 72, 2_000] {
                let grid = PresetGridMetrics(count: count, size: size)
                let space = size.width - grid.inset * 2 - CGFloat(grid.columns - 1) * grid.gap
                XCTAssertGreaterThanOrEqual(grid.columns, 1)
                XCTAssertLessThanOrEqual(grid.columns, max(count, 1))
                XCTAssertGreaterThanOrEqual(space / CGFloat(grid.columns), 134)
                XCTAssertGreaterThanOrEqual(grid.cellHeight, 96)
                if count == 2_000 { XCTAssertGreaterThan(grid.cellHeight * CGFloat(count / grid.columns), size.height) }
            }
        }
    }

    func testShortSetsUseTheWidthBesideTheMixerAndStillFitOnThePhone() {
        for size in [CGSize(width: 668, height: 570), CGSize(width: 700, height: 678),
                     CGSize(width: 792, height: 850)] {
            for count in 2...3 {
                let grid = PresetGridMetrics(count: count, size: size)
                XCTAssertEqual(grid.columns, 1)
                let rows = CGFloat(count)
                XCTAssertLessThanOrEqual(rows * grid.cellHeight + (rows - 1) * grid.gap + 2 * grid.inset,
                                         size.height + 0.01)
            }
        }
        let wide = PresetGridMetrics(count: 3, size: CGSize(width: 1_158, height: 612))
        XCTAssertEqual(wide.columns, 3, "Hiding the mixer leaves room for all three pads in a row")
        let phone = PresetGridMetrics(count: 3, size: CGSize(width: 374, height: 230))
        XCTAssertEqual(phone.columns, 2)
        XCTAssertLessThanOrEqual(2 * (phone.cellHeight + phone.inset) + phone.gap, 230)
    }

    func testRemoteFitsSixStripsAndTheMasterWithoutShrinkingALargerBank() {
        for width: CGFloat in [1_133, 1_210, 1_376] {
            let bank = RemoteMixerLayout.width(available: width, channels: 6)
            let strip = RemoteMixerLayout.stripWidth(bankWidth: bank, channels: 6)
            XCTAssertGreaterThanOrEqual(strip, 78)
            XCTAssertEqual(strip * 7 + 64, bank, accuracy: 0.001)
            let grid = PresetGridMetrics(count: 24, size: CGSize(width: width - bank, height: 936))
            XCTAssertGreaterThanOrEqual(grid.columns, 3)
            if width == 1_376 {
                XCTAssertLessThanOrEqual(grid.cellHeight * 8 + grid.gap * 7 + grid.inset * 2, 936.01)
            }
            let large = RemoteMixerLayout.width(available: width, channels: 12)
            XCTAssertGreaterThanOrEqual(RemoteMixerLayout.stripWidth(bankWidth: large, channels: 12), 96)
        }
    }

    func testOnePadPerSongKeepsTheSetlistReadable() {
        let titles = PresetTitles(["River", "River", "Skylark", "Starling", nil, ""])
        XCTAssertEqual(titles.heading("Theme", in: "Skylark"), .init(primary: "Skylark", secondary: "Theme"))
        XCTAssertEqual(titles.heading("Theme", in: "Starling"), .init(primary: "Starling", secondary: "Theme"))
        XCTAssertEqual(titles.heading("Verse", in: "River"), .init(primary: "Verse", secondary: "River"))
        XCTAssertEqual(titles.heading("Bridge", in: "River"), .init(primary: "Bridge", secondary: "River"))
        XCTAssertEqual(titles.heading("Keys", in: nil), .init(primary: "Keys", secondary: nil))
        XCTAssertEqual(titles.heading("Single", in: ""), .init(primary: "Single", secondary: nil))
        XCTAssertEqual(titles.heading("River", in: "River"), .init(primary: "River", secondary: nil))
    }

    func testOnlyPairedEffectVariantsGetDifferentTitles() {
        let variants = EffectVariants([
            ("Echo", "Maker", kAudioUnitType_Effect),
            ("Echo", "Maker", kAudioUnitType_MusicEffect),
            ("Echo", "Another maker", kAudioUnitType_Effect),
            ("Reverb", "Maker", kAudioUnitType_MusicEffect)
        ])
        XCTAssertEqual(variants.title("Echo", maker: "Maker", type: kAudioUnitType_Effect), "Echo · Audio effect")
        XCTAssertEqual(variants.title("Echo", maker: "Maker", type: kAudioUnitType_MusicEffect), "Echo · Music effect")
        XCTAssertEqual(variants.title("Echo", maker: "Maker", type: kAudioUnitType_MusicDevice), "Echo")
        XCTAssertEqual(variants.title("Echo", maker: "Another maker", type: kAudioUnitType_Effect), "Echo")
        XCTAssertEqual(variants.title("Reverb", maker: "Maker", type: kAudioUnitType_MusicEffect), "Reverb")
        XCTAssertEqual(EffectVariants().title("Echo", maker: "Maker", type: kAudioUnitType_Effect), "Echo")
    }

    func testScrollingMixerUsesWholeStripsAtEverySplit() {
        for width in stride(from: 116, through: 1_376, by: 2) {
            let bank = MixerStripLayout(available: CGFloat(width), count: 58, minimum: 98, maximum: 216)
            XCTAssertGreaterThanOrEqual(bank.width, 98)
            XCTAssertGreaterThan(bank.visible, 0)
            XCTAssertEqual((bank.width + 8) * CGFloat(bank.visible) + 8, CGFloat(width), accuracy: 0.001)
        }
    }

    func testCompactRemoteFitsWholeStripsBesideTheMaster() {
        for width: CGFloat in [375, 390, 393, 414, 430] {
            let strip = RemoteMixerLayout.stripWidth(bankWidth: width, channels: 4)
            XCTAssertGreaterThanOrEqual(strip, 78)
            // Three channels, a master, three gaps and two edge insets.
            XCTAssertEqual(4 * strip + 40, width, accuracy: 0.001)
        }
    }

    func testShortIPadWindowKeepsAChannelAndTheMasterInView() {
        for width: CGFloat in [375, 390, 412, 440, 486, 613] {
            for channels in [1, 2, 4, 6, 12] {
                let bank = RemoteMixerLayout.width(available: width, channels: channels)
                let strip = RemoteMixerLayout.stripWidth(bankWidth: bank, channels: channels)
                XCTAssertGreaterThanOrEqual(strip, 78)
                XCTAssertLessThanOrEqual(2 * strip + 24, bank + 0.001)
                XCTAssertGreaterThanOrEqual(width - bank, 180)
            }
        }
    }

    func testRemoteShowsBothMacSongKeysAndIOSPresetKeys() throws {
        func decoded(_ note: Any, scale: String) throws -> RemotePreset {
            let message: [String: Any] = [
                "id": UUID().uuidString, "order": 0, "name": "Intro",
                "rootNote": note, "scale": scale, "bpm": 70
            ]
            let data = try JSONSerialization.data(withJSONObject: message)
            let json = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
            return try XCTUnwrap(RemotePreset(from: json))
        }
        for note in NoteName.allCases {
            for scale in ["Major", "Minor"] {
                let mac = try decoded(note.displayName, scale: scale)
                let tablet = try decoded(note.rawValue, scale: scale)
                XCTAssertEqual(mac.rootNote, note.rawValue)
                XCTAssertEqual(mac.musicalKey, tablet.musicalKey)
            }
        }
        XCTAssertEqual(try decoded("Db", scale: "Major").musicalKey, "D♭")
        XCTAssertEqual(try decoded("Bb", scale: "Minor").musicalKey, "B♭m")
        XCTAssertEqual(try decoded("Ab", scale: "Harmonic Minor").musicalKey, "A♭ Harmonic Minor")
        XCTAssertNil(try decoded("unknown", scale: "Minor").musicalKey)
        XCTAssertNil(try decoded(12, scale: "Major").musicalKey)
    }

    func testOnlySoundChangesAffectTheLivePresetIndicator() {
        let original = PerformanceSong(name: "Intro", rootNote: 3, bpm: 82)
        var edit = original
        edit.order = 6
        edit.name = "Introduction"
        edit.triggerChannel = 1
        edit.triggerNote = 45
        XCTAssertFalse(edit.needsRecall(after: original))
        edit.bpm = 90
        XCTAssertTrue(edit.needsRecall(after: original))
        edit = original
        edit.channelStates = [ChannelPresetState(channelId: UUID(), muted: true)]
        XCTAssertTrue(edit.needsRecall(after: original))
        edit = original
        edit.chordPadPerformanceMode = .strum
        XCTAssertTrue(edit.needsRecall(after: original))
        let replacement = PerformanceSong(name: "Intro", rootNote: 3, bpm: 82)
        XCTAssertTrue(replacement.needsRecall(after: original))
    }

    func testCompactMixerReservesFourTouchTargetsAndTheLevelReadout() {
        for height in 201..<350 {
            let space = PerformanceSplit.stripSpacing(height: CGFloat(height))
            XCTAssertGreaterThanOrEqual(space, 1)
            XCTAssertLessThanOrEqual(4 * 44 + 16 + 9 * space, CGFloat(height))
        }
        XCTAssertEqual(PerformanceSplit.stripSpacing(height: 234), 4)
        XCTAssertEqual(PerformanceSplit.stripSpacing(height: 350), 10)
    }

    @MainActor
    func testAccessibilityActionsRespectFaderLockAndDividerLimits() async throws {
        var level: Float = 0.615
        var ratio = 0.5
        let volume = Binding(get: { level }, set: { level = $0 })
        let split = Binding(get: { ratio }, set: { ratio = $0 })
        let controls = HStack {
            VerticalFader(value: volume, label: "Piano volume")
            VerticalFader(value: volume, label: "Locked piano", isLocked: true)
            DraggableDivider(splitRatio: split, stacked: false, available: 600, limits: 0.4...0.55)
        }
        .frame(width: 280, height: 440)
        .environment(\.accessibilityEnabled, true)

        // Ask UIKit for the controls exposed to assistive technology. This
        // host stays offscreen and needs no change to the device settings.
        let host = UIHostingController(rootView: controls)
        defer { withExtendedLifetime(host) {} }
        let view = try XCTUnwrap(host.view)
        view.frame = CGRect(x: 0, y: 0, width: 280, height: 440)
        view.layoutIfNeeded()
        for _ in 0..<60 {
            if view.accessibilityElementCount() == 3 { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertEqual(view.accessibilityElementCount(), 3)
        let elements = try XCTUnwrap(view.accessibilityElements as? [NSObject])
        func control(_ name: String) throws -> NSObject {
            try XCTUnwrap(elements.first { $0.accessibilityLabel == name }, name)
        }
        let piano = try control("Piano volume")
        let locked = try control("Locked piano")
        let divider = try control("Preset area")
        XCTAssertTrue(piano.accessibilityTraits.contains(.adjustable))
        XCTAssertTrue(locked.accessibilityTraits.contains(.notEnabled))
        XCTAssertTrue(locked.accessibilityValue?.contains("locked") == true)
        piano.accessibilityIncrement()
        XCTAssertEqual(level, 0.625, accuracy: 0.0001)
        locked.accessibilityDecrement()
        XCTAssertEqual(level, 0.625, accuracy: 0.0001)
        piano.accessibilityDecrement()
        XCTAssertEqual(level, 0.615, accuracy: 0.0001)
        XCTAssertTrue(divider.accessibilityTraits.contains(.adjustable))
        divider.accessibilityIncrement()
        XCTAssertEqual(ratio, 0.55, accuracy: 0.0001)
        divider.accessibilityIncrement()
        XCTAssertEqual(ratio, 0.55, accuracy: 0.0001)
        for _ in 0..<4 { divider.accessibilityDecrement() }
        XCTAssertEqual(ratio, 0.4, accuracy: 0.0001)
    }

    func testSplitReservesAnOperableFaderAndPad() {
        for length in [400.0, 620, 752, 940, 1_280] {
            for stacked in [true, false] {
                let range = PerformanceSplit.limits(available: length, stacked: stacked)
                XCTAssertGreaterThanOrEqual(range.lowerBound * length, 143.99)
                XCTAssertGreaterThanOrEqual((1 - range.upperBound) * length, stacked ? 233.99 : 115.99)
            }
        }
        XCTAssertEqual(PerformanceSplit.limits(available: 0, stacked: true), 0.5...0.5)
    }

    func testStageSplitUsesTheLocalFoldIncludingItsMargins() throws {
        let book = CGSize(width: 867, height: 493)
        let vertical = CGRect(x: 455.5, y: -110, width: 40, height: 669)
        let split = try XCTUnwrap(StageDivision(size: book, frame: vertical))
        XCTAssertFalse(split.stacked)
        XCTAssertEqual(split.start, 455.5)
        XCTAssertEqual(split.gap, 40)
        XCTAssertEqual(split.end, 371.5)

        let tall = CGSize(width: 669, height: 622)
        let horizontal = CGRect(x: 0, y: 211.5, width: 669, height: 40)
        let table = try XCTUnwrap(StageDivision(size: tall, frame: horizontal))
        XCTAssertTrue(table.stacked)
        XCTAssertEqual(table.start, 211.5)
        XCTAssertEqual(table.end, 370.5)
        // A stale region from a different orientation can't move controls offscreen.
        XCTAssertNil(StageDivision(size: book, frame: horizontal))
        XCTAssertNil(StageDivision(size: tall, frame: vertical))
        XCTAssertNil(StageDivision(size: tall, frame: .zero))
        XCTAssertNil(StageDivision(size: book, frame: vertical.offsetBy(dx: 500, dy: 0)))
    }

    func testGuitarStageFitsTheDryInputAndFourParts() {
        for size in [CGSize(width: 382, height: 431), CGSize(width: 669, height: 622)] {
            XCTAssertTrue(PerformanceSplit.stacks(size: size, guitar: true))
        }
        XCTAssertFalse(PerformanceSplit.stacks(size: CGSize(width: 867, height: 493), guitar: true))
        let ratio = PerformanceSplit.defaultRatio(available: 823, stacked: false, guitarChannels: 5)
        let widths: [CGFloat] = [382, 371.5, CGFloat(823 * (1 - ratio)), 669]
        for width in widths {
            let minimum = MixerStripLayout.stageMinimum(width: width, count: 5, compact: true, guitar: true)
            let bank = MixerStripLayout(available: width, count: 5, minimum: minimum, maximum: 216)
            XCTAssertEqual(bank.visible, 5)
            XCTAssertGreaterThanOrEqual(bank.width - 2 * 4 - 4 - 6, 44)
            XCTAssertEqual((bank.width + 8) * 5 + 8, width, accuracy: 0.01)
        }
        XCTAssertEqual(MixerStripLayout.stageMinimum(width: 350, count: 5, compact: true, guitar: true), 98)
        XCTAssertEqual(MixerStripLayout.stageMinimum(width: 382, count: 5, compact: true, guitar: false), 98)
        XCTAssertEqual(PerformanceSplit.defaultRatio(available: 823, stacked: false, guitarChannels: 0), 0.6)
    }

    func testShortGuitarBanksUseCompleteRowsOfPads() {
        for size in [CGSize(width: 382, height: 153), CGSize(width: 669, height: 211.5),
                     CGSize(width: 181, height: 219), CGSize(width: 455.5, height: 493),
                     CGSize(width: 669, height: 346.8)] {
            let grid = PresetGridMetrics(count: 12, size: size, guitar: true)
            let available = size.height - grid.inset * 2 + grid.gap
            let rows = available / (grid.cellHeight + grid.gap)
            XCTAssertGreaterThanOrEqual(grid.columns, size.width < 200 ? 1 : 2)
            XCTAssertGreaterThanOrEqual(grid.cellHeight, 66)
            XCTAssertGreaterThanOrEqual(rows, 2)
            XCTAssertEqual(rows, rows.rounded(), accuracy: 0.001)
            if size.height > 300 { XCTAssertGreaterThanOrEqual(Int(rows.rounded()) * grid.columns, 12) }
        }
    }
}

final class ChordMapEditingTests: XCTestCase {
    func testOctaveOnlyEditKeepsAllEighteenDefaultButtons() {
        var draft = ChordMapDraft(mapping: .defaultMapping)
        draft.mapping.baseOctave = 2
        XCTAssertEqual(draft.mapping.buttonMap.count, 18)
        XCTAssertEqual(draft.mapping.buttonMap, ChordMapping.defaultMapping.buttonMap)
        draft.assign(36, degree: 1, secondary: false)
        XCTAssertEqual(draft.mapping.buttonMap, ChordMapping.defaultMapping.buttonMap)
    }

    func testLearningReplacesOnlyTheChosenDegreeAndMovesNotesBetweenZones() {
        var draft = ChordMapDraft(mapping: .defaultMapping)
        draft.assign(37, degree: 5, secondary: true)
        XCTAssertEqual(draft.mapping.secondaryButtonMap, [37: 5])
        XCTAssertNil(draft.mapping.buttonMap[37])
        XCTAssertEqual(draft.mapping.buttonMap[52], 2)
        draft.assign(37, degree: 7, secondary: false)
        XCTAssertTrue(draft.mapping.secondaryButtonMap.isEmpty)
        XCTAssertEqual(draft.mapping.buttonMap[37], 7)
        XCTAssertNil(draft.mapping.buttonMap[42])
        draft.clear(1, secondary: false)
        XCTAssertNil(draft.mapping.buttonMap[36])
        XCTAssertNil(draft.mapping.buttonMap[48])
        XCTAssertEqual(draft.mapping.buttonMap[50], 6)
    }

    func testLegacySplitPreservedUntilEditedAndClearDoesNotReactivateIt() {
        let legacy = ChordMapping(secondaryZoneEnabled: true, secondaryStartNote: 48, secondaryTargetChannel: 2)
        var draft = ChordMapDraft(mapping: legacy)
        XCTAssertEqual(draft.notes(secondary: true)[54], 7)
        draft.mapping.baseOctave = 3
        XCTAssertEqual(draft.mapping.secondaryStartNote, 48)
        draft.assign(52, degree: 4, secondary: false)
        XCTAssertEqual(draft.mapping.secondaryButtonMap.count, 6)
        XCTAssertFalse(draft.mapping.isSecondaryZoneNote(52))
        draft.clear(secondary: true)
        XCTAssertFalse(draft.mapping.isSecondaryZoneNote(54))
        XCTAssertEqual(draft.mapping.buttonMap, [52: 4])
    }
}
