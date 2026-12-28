import XCTest
import AVFoundation
import KeyframeKit
@testable import KeyframePlayback

final class RehearsalTests: XCTestCase {
    func testPortableProgramLoads() async throws {
        let unit = try await InstrumentPatch.sampler(.init(voice: .halo))
        XCTAssertEqual(unit.auAudioUnit.componentDescription.componentSubType, kAudioUnitSubType_Sampler)
    }

    private func cue(part: BloomPart? = nil, style: BloomStyle = .simple, voice: SoundPatch.Voice = .halo,
                     bpm: Double = 96) throws -> StudioScore.Cue {
        var entry = StudioEntry(title: "Test")
        entry.song.key = try MusicalKey("A")
        entry.bpm = bpm
        entry.song.addSection("First")
        var layer = KeyframeKit.Element.instrument(SoundPatch.samplerID, name: "One", patch: .init(voice: voice))
        layer.setPart(part)
        if part != nil { layer.bloomStyle = style }
        try entry.song.addLayer(layer, in: 0)
        let draft = StudioDraft(name: "Stage", entries: [entry])
        return try XCTUnwrap(StudioScore(draft).cues.first)
    }

    func testAllBloomRolesAndStylesProducePlayedNotes() throws {
        for role: BloomPart in [.pad, .strings, .steel, .bass, .synth] {
            var element = KeyframeKit.Element.existingChannel("Test")
            element.setPart(role)
            for style in element.availableStyles {
                let cue = try cue(part: role, style: style)
                let phrase = StudioPhrase(cue: cue, layer: cue.layers[0])
                let events = try SoundCheck.events(for: phrase)
                let attacks = events.filter { $0.bytes[0] == 0x90 && $0.bytes[2] > 0 }
                XCTAssertFalse(attacks.isEmpty, "\(role) \(style)")
                XCTAssertTrue(events.allSatisfy { $0.frame >= 0 && $0.frame < phrase.frames })
                XCTAssertEqual(events.map(\.frame), events.map(\.frame).sorted())
                if style == .eighths { XCTAssertGreaterThan(Set(attacks.map(\.frame)).count, 3) }
                if role == .bass {
                    let degrees = Set(attacks.map { ($0.bytes[1] + 12 - 9) % 12 })
                    let arpeggio = style == .arpeggio || style == .fastArpeggio
                    XCTAssertEqual(degrees, arpeggio ? [0, 7] : [0], "Root/fifth content in " + style.rawValue)
                }
                if role == .steel { XCTAssertTrue(events.contains { $0.bytes[0] == 0xE0 }) }
            }
        }
    }

    func testListenWhilePreloadingTheNextPart() async throws {
        let current = try cue(part: .pad, voice: .halo, bpm: 132)
        let next = try cue(part: .bass, voice: .bass, bpm: 148)
        let now = StudioPhrase(cue: current, layer: current.layers[0])
        let later = StudioPhrase(cue: next, layer: next.layers[0])
        // A utility preload and a foreground audition create independent graphs.
        // Repeatedly start and tear down the samplers on both paths.
        try await withThrowingTaskGroup(of: Void.self) { group in
            for foreground in [false, true] {
                group.addTask(priority: foreground ? .userInitiated : .utility) {
                    let phrase = foreground ? now : later
                    for _ in 0..<6 {
                        let unit = try await InstrumentPatch.sampler(.init(voice: foreground ? .halo : .bass))
                        let data = try SoundCheck.render(phrase, instrument: unit)
                        XCTAssertEqual(data.count, 4 * phrase.frames)
                        XCTAssertNil(unit.engine)
                        XCTAssertNil(unit.auAudioUnit.musicalContextBlock)
                        XCTAssertNil(unit.auAudioUnit.transportStateBlock)
                    }
                }
            }
            try await group.waitForAll()
        }
    }

    func testEightProgramsProduceStereoWithAudibleEnergy() async throws {
        for voice in SoundPatch.Voice.allCases {
            let role: BloomPart?
            switch voice {
            case .bass: role = .bass
            case .strings: role = .strings
            case .steel: role = .steel
            case .halo: role = .pad
            case .pulse: role = .synth
            default: role = nil
            }
            let c = try cue(part: role, voice: voice)
            let pattern = StudioPhrase(cue: c, layer: c.layers[0])
            let unit = try await InstrumentPatch.sampler(SoundPatch(voice: voice))
            let audio = try SoundCheck.render(pattern, instrument: unit)
            XCTAssertEqual(audio.count, 4 * pattern.frames)
            XCTAssertEqual(audio.prefix(4), Data(repeating: 0, count: 4))
            XCTAssertEqual(audio.suffix(4), Data(repeating: 0, count: 4))
            let peak = audio.withUnsafeBytes { $0.bindMemory(to: Int16.self).map { abs(Int($0)) }.max() ?? 0 }
            XCTAssertGreaterThan(peak, 32, voice.name)
            XCTAssertLessThan(peak, 32767, voice.name)
        }
    }

    func testOneRecipeAtDifferentSpeedsAndDifferentSettings() async throws {
        let a = try cue(part: .synth, style: .arpeggio, bpm: 80)
        let b = try cue(part: .synth, style: .arpeggio, bpm: 120)
        let first = StudioPhrase(cue: a, layer: a.layers[0])
        let second = StudioPhrase(cue: b, layer: b.layers[0])
        XCTAssertEqual(first.seconds, 3, accuracy: 0.001)
        XCTAssertEqual(second.seconds, 2, accuracy: 0.001)
        XCTAssertNotEqual(try SoundCheck.events(for: first), try SoundCheck.events(for: second))
        let dark = try await InstrumentPatch.sampler(.init(voice: .pulse, attack: 0.2, tone: 0.07))
        let bright = try await InstrumentPatch.sampler(.init(voice: .pulse, attack: 0.005, tone: 1))
        XCTAssertNotEqual(try SoundCheck.render(first, instrument: dark), try SoundCheck.render(first, instrument: bright))
    }
}
