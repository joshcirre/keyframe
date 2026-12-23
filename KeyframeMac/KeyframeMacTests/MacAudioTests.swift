import AVFoundation
import CoreAudioKit
import XCTest

// MARK: - Test Plugins

/// A plugin that exists only in this process. It records what it is sent and plays a constant.
final class TestAudioUnit: AUAudioUnit {
    static let manufacturer: OSType = 0x4B46_5473  // "KFTs"
    static let level: Float = 0.25

    private(set) var receivedMIDI: [[UInt8]] = []
    var sound = "factory"
    var holdEditors = false
    private(set) var editorRequests: [(NSViewController?) -> Void] = []

    override func requestViewController(completionHandler: @escaping (NSViewController?) -> Void) {
        if holdEditors { editorRequests.append(completionHandler) }
        else { super.requestViewController(completionHandler: completionHandler) }
    }

    private var outputs: AUAudioUnitBusArray!
    private var inputs: AUAudioUnitBusArray!

    override init(componentDescription: AudioComponentDescription, options: AudioComponentInstantiationOptions = []) throws {
        try super.init(componentDescription: componentDescription, options: options)
        let format = AVAudioFormat(standardFormatWithSampleRate: 44_100, channels: 2)!
        outputs = AUAudioUnitBusArray(audioUnit: self, busType: .output, busses: [try AUAudioUnitBus(format: format)])
        inputs = AUAudioUnitBusArray(audioUnit: self, busType: .input, busses: [try AUAudioUnitBus(format: format)])
    }

    override var outputBusses: AUAudioUnitBusArray { outputs }
    override var inputBusses: AUAudioUnitBusArray { inputs }

    override var fullState: [String: Any]? {
        get { ["sound": sound] }
        set {
            sound = newValue?["sound"] as? String ?? "factory"
            shouldBypassEffect = false  // As a plugin that keeps bypass in its state would
        }
    }

    private var isBypassed = false
    override var shouldBypassEffect: Bool {
        get { isBypassed }
        set { isBypassed = newValue }
    }

    override var scheduleMIDIEventBlock: AUScheduleMIDIEventBlock? {
        { [weak self] _, _, count, bytes in
            self?.receivedMIDI.append(Array(UnsafeBufferPointer(start: bytes, count: count)))
        }
    }

    override var internalRenderBlock: AUInternalRenderBlock {
        { _, _, _, _, output, _, _ in
            for buffer in UnsafeMutableAudioBufferListPointer(output) {
                guard let samples = buffer.mData?.assumingMemoryBound(to: Float.self) else { continue }
                for index in 0..<Int(buffer.mDataByteSize) / MemoryLayout<Float>.size {
                    samples[index] = TestAudioUnit.level
                }
            }
            return noErr
        }
    }

    static func description(_ subType: OSType, type: OSType) -> AudioComponentDescription {
        AudioComponentDescription(
            componentType: type,
            componentSubType: subType,
            componentManufacturer: manufacturer,
            componentFlags: 0,
            componentFlagsMask: 0
        )
    }

    static func plugin(_ name: String, _ subType: OSType, type: OSType = kAudioUnitType_Effect, sound: String? = nil) -> MacPluginConfiguration {
        MacPluginConfiguration(
            name: name,
            manufacturerName: "Test",
            audioComponentDescription: description(subType, type: type),
            presetData: sound.map(savedState)
        )
    }

    static func instrument(_ name: String = "Synth", sound: String? = nil) -> MacPluginConfiguration {
        plugin(name, 1, type: kAudioUnitType_MusicDevice, sound: sound)
    }

    static func savedState(_ sound: String) -> Data {
        try! NSKeyedArchiver.archivedData(withRootObject: ["sound": sound], requiringSecureCoding: false)
    }

    static func sound(in data: Data?) throws -> String? {
        let data = try XCTUnwrap(data)
        let state = try NSKeyedUnarchiver.unarchivedObject(ofClasses: [NSDictionary.self, NSString.self], from: data)
        return (state as? [String: Any])?["sound"] as? String
    }
}

/// Decides which plugins load, and when
final class TestLoader {
    var unavailable: Set<OSType> = []
    var held: Set<OSType> = []
    private(set) var requested: [OSType] = []
    private(set) var waiting: [() -> Void] = []

    func load(_ description: AudioComponentDescription, completion: @escaping (AVAudioUnit?, Error?) -> Void) {
        requested.append(description.componentSubType)
        guard !unavailable.contains(description.componentSubType) else {
            completion(nil, NSError(domain: "TestLoader", code: 1))
            return
        }
        // Reserve subclass registration for our test components. Real Apple
        // instruments must travel through the same loader as the app.
        guard description.componentManufacturer == TestAudioUnit.manufacturer else {
            MacChannelStrip.systemLoader(description, completion)
            return
        }
        AUAudioUnit.registerSubclass(TestAudioUnit.self, as: description, name: "Keyframe Test Plugin", version: 1)
        let instantiate = { AVAudioUnit.instantiate(with: description, options: [], completionHandler: completion) }
        if held.contains(description.componentSubType) {
            waiting.append(instantiate)
        } else {
            instantiate()
        }
    }

    func releaseHeld() {
        let loads = waiting
        waiting = []
        loads.forEach { $0() }
    }
}

// MARK: - Shared Setup

/// Nothing here may touch the owner's defaults, saved shows or audio hardware.
class MacEngineTestCase: XCTestCase {
    static let format = AVAudioFormat(standardFormatWithSampleRate: 44_100, channels: 2)!

    private(set) var defaults: UserDefaults!
    private(set) var directory: URL!
    private(set) var loader: TestLoader!
    private(set) var engine: AVAudioEngine!
    private(set) var audioEngine: MacAudioEngine!
    private var suiteName = ""

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory
            .appending(path: "KeyframeMacTests.\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)

        // A path keeps the suite's file out of the owner's Preferences folder
        suiteName = directory.appending(path: "defaults").path
        defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))

        loader = TestLoader()
        engine = AVAudioEngine()
        try engine.enableManualRenderingMode(.offline, format: Self.format, maximumFrameCount: 4096)
        audioEngine = MacAudioEngine(defaults: defaults, engine: engine, loader: loader.load)
    }

    override func tearDownWithError() throws {
        audioEngine.unloadBackingTrack()
        audioEngine.stop()
        audioEngine.removeAllChannels()
        PluginWindowManager.shared.documentIsClean()
        audioEngine = nil
        engine = nil
        // This suite lives inside the disposable directory. Let cfprefsd
        // finish its queued write before removing the directory under it.
        defaults.removePersistentDomain(forName: suiteName)
        defaults.synchronize()
        defaults = nil
        try FileManager.default.removeItem(at: directory)
    }

    func makeTrack(_ name: String, level: Float, seconds: Double = 0.2, loops: Bool = false,
                   rate: Double = 44_100) throws -> BackingTrack {
        let url = directory.appending(path: "\(name).caf")
        do {
            let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: rate, channels: 2))
            let file = try AVAudioFile(forWriting: url, settings: format.settings)
            let frames = AVAudioFrameCount(seconds * rate)
            let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: frames))
            buffer.frameLength = frames
            for channel in 0..<2 {
                for frame in 0..<Int(frames) { buffer.floatChannelData![channel][frame] = level }
            }
            try file.write(from: buffer)
        }
        let bookmark = try url.bookmarkData(options: .withSecurityScope, includingResourceValuesForKeys: nil, relativeTo: nil)
        var track = BackingTrack(name: name, fileBookmark: bookmark, filePath: url.path)
        track.loopEnabled = loops
        return track
    }

    func makeStore() -> MacSessionStore {
        MacSessionStore(defaults: defaults, recovery: SessionRecovery(directory: unreadableDirectory, defaults: defaults))
    }

    var unreadableDirectory: URL { directory.appending(path: "Unreadable", directoryHint: .isDirectory) }

    func restore(_ channels: [MacChannelConfiguration]) {
        let restored = expectation(description: "restored")
        audioEngine.restoreChannels(from: channels) { restored.fulfill() }
        wait(for: [restored], timeout: 10)
    }

    /// Let work already queued on the main thread run
    func drainMainQueue(for seconds: TimeInterval = 0) {
        let drained = expectation(description: "drained")
        DispatchQueue.main.asyncAfter(deadline: .now() + seconds) { drained.fulfill() }
        wait(for: [drained], timeout: seconds + 5)
    }

    func testUnit(_ unit: AVAudioUnit?) throws -> TestAudioUnit {
        try XCTUnwrap(unit?.auAudioUnit as? TestAudioUnit)
    }

    /// A constant source makes changes in the rendered signal measurable.
    func feedInput(_ level: Float) throws {
        let input = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: Self.format, frameCapacity: 4096))
        for channel in 0..<2 {
            for frame in 0..<4096 { input.floatChannelData![channel][frame] = level }
        }
        XCTAssertTrue(engine.inputNode.setManualRenderingInputPCMFormat(Self.format) { frames in
            input.frameLength = frames
            return UnsafePointer(input.audioBufferList)
        })
    }

    /// Loudest sample over a few buffers, after gain changes have settled
    func renderedPeak(buffers: Int = 8) throws -> Float {
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: engine.manualRenderingFormat, frameCapacity: 1024))
        var peak: Float = 0
        for index in 0..<buffers {
            XCTAssertEqual(try engine.renderOffline(1024, to: buffer), .success)
            guard index >= buffers / 2 else { continue }
            let samples = UnsafeBufferPointer(start: buffer.floatChannelData![0], count: Int(buffer.frameLength))
            peak = max(peak, samples.map(abs).max() ?? 0)
        }
        return peak
    }
}

// MARK: - Audio Tests

final class MacAudioTests: MacEngineTestCase {

    func testCPUMeterCanShowLowSustainedLoadAndReturnToIdle() {
        for _ in 0..<20 { audioEngine.updateCPUUsage(4) }
        XCTAssertEqual(audioEngine.cpuUsage, 4)
        for _ in 0..<20 { audioEngine.updateCPUUsage(0) }
        XCTAssertEqual(audioEngine.cpuUsage, 0)
    }

    func testCPUMeterReleasesThreadPorts() {
        func references() -> mach_port_urefs_t {
            let thread = mach_thread_self()
            defer { mach_port_deallocate(mach_task_self_, thread) }
            var count: mach_port_urefs_t = 0
            XCTAssertEqual(mach_port_get_refs(mach_task_self_, thread, MACH_PORT_RIGHT_SEND, &count), KERN_SUCCESS)
            return count
        }

        let before = references()
        for _ in 0..<50 { _ = audioEngine.getProcessCPUUsage() }
        XCTAssertLessThan(references(), before + 10)
    }

    // MARK: - Effects

    func testEffectsKeepConfiguredOrderAndLoadOneAtATime() throws {
        loader.held = [10]
        let effects = [
            TestAudioUnit.plugin("Slow", 10, sound: "slow"),
            TestAudioUnit.plugin("Fast", 11, sound: "fast"),
        ]
        let restored = expectation(description: "restored")
        audioEngine.restoreChannels(from: [MacChannelConfiguration(effects: effects)]) { restored.fulfill() }

        drainMainQueue(for: 0.2)
        XCTAssertEqual(loader.requested, [10], "The second effect waits for the first")

        loader.releaseHeld()
        wait(for: [restored], timeout: 10)

        let strip = audioEngine.channelStrips[0]
        XCTAssertEqual(strip.effectSlots.map(\.id), effects.map(\.id))
        XCTAssertEqual(try strip.effectSlots.map { try testUnit($0.unit).sound }, ["slow", "fast"])
    }

    func testFailedEffectKeepsItsSlotAndStateStaysWithItsPlugin() throws {
        loader.unavailable = [10]
        let missing = TestAudioUnit.plugin("Missing", 10, sound: "missing")
        let present = TestAudioUnit.plugin("Present", 11, sound: "present")
        var session = MacSession()
        session.channels = [MacChannelConfiguration(effects: [missing, present])]
        restore(session.channels)

        let strip = audioEngine.channelStrips[0]
        XCTAssertEqual(strip.effectSlots.map(\.id), [missing.id, present.id])
        XCTAssertNil(strip.effectSlots[0].unit)

        try testUnit(strip.effectSlots[1].unit).sound = "edited"
        session.captureLiveState(from: audioEngine.channelStrips)

        XCTAssertEqual(session.channels[0].effects.map(\.id), [missing.id, present.id])
        XCTAssertEqual(session.channels[0].effects[0].presetData, missing.presetData)
        XCTAssertEqual(try TestAudioUnit.sound(in: session.channels[0].effects[1].presetData), "edited")
    }

    func testEffectsAddedWhileAnotherLoadsAreDeclaredInChainOrder() throws {
        var config = MacChannelConfiguration()
        let strip = audioEngine.addChannel(id: config.id)
        func add(_ plugin: MacPluginConfiguration, succeeds: Bool = true) -> XCTestExpectation {
            let finished = expectation(description: plugin.name)
            strip.addEffect(plugin) { success, _ in
                XCTAssertEqual(success, succeeds)
                if success { config.insertEffect(plugin, inOrderOf: strip.effectSlots) }
                finished.fulfill()
            }
            return finished
        }

        // Two instances of one plugin, so only their ids tell them apart
        let slow = TestAudioUnit.plugin("Slow", 10, sound: "slow")
        let fast = TestAudioUnit.plugin("Fast", 10, sound: "fast")
        loader.held = [10]
        loader.unavailable = [11]
        let slowAdded = add(slow)
        loader.held = []
        wait(for: [add(fast), add(TestAudioUnit.plugin("Broken", 11), succeeds: false)], timeout: 10)
        XCTAssertEqual(config.effects.map(\.id), [fast.id])

        loader.releaseHeld()
        wait(for: [slowAdded], timeout: 10)
        XCTAssertEqual(strip.effectSlots.map(\.id), [slow.id, fast.id])
        XCTAssertEqual(config.effects, [slow, fast])
    }

    // MARK: - Bypass

    func testBypassIsRestoredAfterStateAndSurvivesAMissingPlugin() throws {
        loader.unavailable = [11]
        var session = MacSession()
        session.channels = [MacChannelConfiguration(effects: [
            TestAudioUnit.plugin("Present", 10, sound: "saved"),
            TestAudioUnit.plugin("Missing", 11),
        ])]
        session.channels[0].effects[0].isBypassed = true
        session.channels[0].effects[1].isBypassed = true
        restore(session.channels)

        let strip = audioEngine.channelStrips[0]
        XCTAssertTrue(try testUnit(strip.effectSlots[0].unit).shouldBypassEffect)
        session.captureLiveState(from: audioEngine.channelStrips)
        XCTAssertEqual(session.channels[0].effects.map(\.isBypassed), [true, true])

        strip.setEffectBypassed(false, at: 0)
        strip.setEffectBypassed(false, at: 1)
        XCTAssertFalse(try testUnit(strip.effectSlots[0].unit).shouldBypassEffect)
        session.captureLiveState(from: audioEngine.channelStrips)
        XCTAssertEqual(session.channels[0].effects.map(\.isBypassed), [false, false])
    }

    func testASongsBypassIsHeardButNotSavedOnTheChannel() throws {
        var session = MacSession()
        session.channels = [MacChannelConfiguration(effects: [TestAudioUnit.plugin("Verb", 10)])]
        restore(session.channels)
        let strip = audioEngine.channelStrips[0]
        let unit = try testUnit(strip.effectSlots[0].unit)

        audioEngine.applyChannelStates([MacChannelPresetState(channelId: strip.id, effectBypasses: [true, true])])
        XCTAssertTrue(unit.shouldBypassEffect)
        XCTAssertTrue(strip.isEffectBypassed(at: 0))
        session.captureLiveState(from: audioEngine.channelStrips)
        XCTAssertFalse(session.channels[0].effects[0].isBypassed)

        // The user's own change wins over what the song recalled
        strip.setEffectBypassed(false, at: 0)
        XCTAssertFalse(unit.shouldBypassEffect)
    }

    // MARK: - Unavailable Plugins

    func testCaptureKeepsAnInstrumentThisMacCannotLoad() throws {
        loader.unavailable = [1]
        var session = MacSession()
        session.channels = [MacChannelConfiguration(instrument: TestAudioUnit.instrument(sound: "ipad"))]
        restore(session.channels)
        XCTAssertFalse(audioEngine.channelStrips[0].isInstrumentLoaded)

        let declared = session.channels[0].instrument
        session.captureLiveState(from: audioEngine.channelStrips)
        XCTAssertEqual(session.channels[0].instrument, declared)
    }

    func testCaptureWhileLoadingKeepsTheSavedSound() throws {
        loader.held = [1]
        var session = MacSession()
        session.channels = [MacChannelConfiguration(instrument: TestAudioUnit.instrument(sound: "saved"))]
        audioEngine.restoreChannels(from: session.channels) {}
        drainMainQueue()

        let declared = session.channels[0].instrument
        session.captureLiveState(from: audioEngine.channelStrips)
        XCTAssertEqual(session.channels[0].instrument, declared)
    }

    func testUnreadableStateIsNotReplacedByTheFactorySound() throws {
        var instrument = TestAudioUnit.instrument()
        instrument.presetData = Data("not an archive".utf8)
        var session = MacSession()
        session.channels = [MacChannelConfiguration(instrument: instrument)]
        restore(session.channels)

        XCTAssertTrue(audioEngine.channelStrips[0].hasUnreadableInstrumentState)
        session.captureLiveState(from: audioEngine.channelStrips)
        XCTAssertEqual(session.channels[0].instrument?.presetData, instrument.presetData)
    }

    func testCaptureStoresTheLiveSound() throws {
        var session = MacSession()
        session.channels = [MacChannelConfiguration(instrument: TestAudioUnit.instrument(sound: "saved"))]
        restore(session.channels)

        let unit = try testUnit(audioEngine.channelStrips[0].instrument)
        XCTAssertEqual(unit.sound, "saved")
        unit.sound = "edited"
        session.captureLiveState(from: audioEngine.channelStrips)
        XCTAssertEqual(try TestAudioUnit.sound(in: session.channels[0].instrument?.presetData), "edited")
    }

    // MARK: - Late Loads

    func testPluginsThatFinishAfterTheirChannelIsGoneAreDropped() throws {
        loader.held = [1, 10]
        let nodesBefore = engine.attachedNodes.count
        audioEngine.restoreChannels(from: [
            MacChannelConfiguration(instrument: TestAudioUnit.instrument()),
            MacChannelConfiguration(effects: [TestAudioUnit.plugin("Effect", 10)]),
        ]) { XCTFail("An abandoned show must not report that it was restored") }
        let strips = audioEngine.channelStrips

        audioEngine.removeAllChannels()
        loader.releaseHeld()
        drainMainQueue(for: 0.5)

        XCTAssertFalse(strips[0].isInstrumentLoaded)
        XCTAssertTrue(strips[1].effectSlots.isEmpty)
        XCTAssertEqual(engine.attachedNodes.count, nodesBefore)
    }

    func testReplacingAPlayingInstrumentKeepsTheOldSoundUntilSuccess() throws {
        restore([MacChannelConfiguration(instrument: TestAudioUnit.instrument("Piano", sound: "Legato"))])
        let strip = try XCTUnwrap(audioEngine.channelStrips.first)
        let original = try XCTUnwrap(strip.instrument)
        audioEngine.start()
        let level = try renderedPeak()
        XCTAssertGreaterThan(level, 0.001)
        loader.unavailable = [8]
        let rejected = expectation(description: "failed instrument")
        strip.loadInstrument(TestAudioUnit.plugin("Missing", 8, type: kAudioUnitType_MusicDevice)) { success, _ in
            XCTAssertFalse(success)
            rejected.fulfill()
        }
        wait(for: [rejected], timeout: 2)
        XCTAssertTrue(strip.instrument === original)
        XCTAssertEqual(try testUnit(strip.instrument).sound, "Legato")
        XCTAssertEqual(try renderedPeak(), level, accuracy: 0.001)

        loader.held = [9]
        let loaded = expectation(description: "replacement")
        strip.loadInstrument(TestAudioUnit.plugin("Pad", 9, type: kAudioUnitType_MusicDevice)) { success, _ in
            XCTAssertTrue(success)
            loaded.fulfill()
        }
        drainMainQueue()
        XCTAssertTrue(strip.instrument === original)
        XCTAssertTrue(strip.isLoading)
        XCTAssertEqual(try renderedPeak(), level, accuracy: 0.001)
        loader.releaseHeld()
        wait(for: [loaded], timeout: 5)
        XCTAssertFalse(strip.isLoading)
        XCTAssertFalse(strip.instrument === original)
        XCTAssertEqual(strip.instrumentInfo?.name, "Pad")
        XCTAssertGreaterThan(try renderedPeak(), 0.001)
    }

    func testContinueWithLoadedPluginsIgnoresLateInstrumentsAndEffects() throws {
        loader.held = [10, 11]
        let heldInstrument = TestAudioUnit.plugin("Slow synth", 11, type: kAudioUnitType_MusicDevice, sound: "Layer")
        let heldEffect = TestAudioUnit.plugin("Slow effect", 10, sound: "Echo")
        var session = MacSession()
        session.channels = [
            MacChannelConfiguration(instrument: TestAudioUnit.instrument(), effects: [heldEffect]),
            MacChannelConfiguration(instrument: heldInstrument)
        ]
        var completions = 0
        audioEngine.restoreChannels(from: session.channels) { completions += 1 }
        let piano = try XCTUnwrap(audioEngine.channelStrips.first)
        let pad = try XCTUnwrap(audioEngine.channelStrips.last)
        let waiting = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in piano.isInstrumentLoaded }, object: nil)
        wait(for: [waiting], timeout: 5)
        XCTAssertTrue(audioEngine.isRestoringPlugins)
        XCTAssertEqual(loader.waiting.count, 2)
        let nodes = engine.attachedNodes.count
        audioEngine.continueWithLoadedPlugins()
        audioEngine.continueWithLoadedPlugins()
        drainMainQueue()
        XCTAssertFalse(audioEngine.isRestoringPlugins)
        XCTAssertEqual(completions, 1)
        XCTAssertFalse(piano.isLoading || pad.isLoading)
        audioEngine.start()
        let playing = try renderedPeak()
        XCTAssertGreaterThan(playing, 0.001)
        loader.releaseHeld()
        drainMainQueue(for: 0.4)
        XCTAssertEqual(try renderedPeak(), playing, accuracy: 0.001)
        XCTAssertTrue(piano.isInstrumentLoaded)
        XCTAssertNil(piano.effectSlots[0].unit)
        XCTAssertNil(pad.instrument)
        XCTAssertEqual(completions, 1)
        XCTAssertEqual(engine.attachedNodes.count, nodes)
        session.captureLiveState(from: audioEngine.channelStrips)
        XCTAssertEqual(session.channels[0].effects, [heldEffect])
        XCTAssertEqual(session.channels[1].instrument, heldInstrument)
    }

    func testTheLastRequestedInstrumentWins() throws {
        loader.held = [1]
        let strip = audioEngine.addChannel()
        let first = expectation(description: "first")
        let second = expectation(description: "second")
        strip.loadInstrument(TestAudioUnit.instrument("Slow")) { success, _ in
            XCTAssertFalse(success)
            first.fulfill()
        }
        strip.loadInstrument(TestAudioUnit.plugin("Fast", 2, type: kAudioUnitType_MusicDevice)) { success, _ in
            XCTAssertTrue(success)
            second.fulfill()
        }
        wait(for: [second], timeout: 10)
        loader.releaseHeld()
        wait(for: [first], timeout: 10)
        XCTAssertEqual(strip.instrumentInfo?.name, "Fast")
    }

    // MARK: - Channel Identity

    func testStripsUseTheirConfigurationsId() {
        let channels = [MacChannelConfiguration(name: "Keys"), MacChannelConfiguration(name: "Pad")]
        restore(channels)
        XCTAssertEqual(audioEngine.channelStrips.map(\.id), channels.map(\.id))

        // A state follows its channel, never whichever channel has its old position
        audioEngine.removeChannel(at: 0)
        audioEngine.applyChannelStates([
            MacChannelState(channelId: channels[0].id, channelIndex: 0, volume: 0.1),
            MacChannelState(channelId: channels[1].id, channelIndex: 1, volume: 0.6),
        ])
        XCTAssertEqual(audioEngine.channelStrips[0].volume, 0.6)
    }

    // MARK: - Panic

    func testPanicReleasesThePedalAndEveryNoteWithoutTrackingAny() throws {
        restore([MacChannelConfiguration(instrument: TestAudioUnit.instrument())])
        audioEngine.panicAllNotesOff()

        let received = try testUnit(audioEngine.channelStrips[0].instrument).receivedMIDI
        XCTAssertEqual(received.first, [0xB0, 64, 0])
        for note in UInt8(0)...127 {
            XCTAssertTrue(received.contains([0x80, note, 0]))
        }
        XCTAssertTrue(received.contains([0xB0, 120, 0]))
        XCTAssertTrue(received.contains([0xB0, 123, 0]))
    }

    // MARK: - Solo

    func testSoloSilencesOthersWithoutChangingTheirMute() throws {
        restore((0..<3).map { _ in MacChannelConfiguration(volume: 0.5) })
        let strips = audioEngine.channelStrips
        let gain = MacChannelStrip.effectiveGain(volume: 0.5, isMuted: false, isSilencedBySolo: false)
        strips[2].isMuted = true

        strips[0].isSoloed = true
        XCTAssertEqual(strips.map { $0.outputNode.outputVolume }, [gain, 0, 0])
        XCTAssertEqual(strips.map(\.isMuted), [false, false, true])

        // Moving a silenced fader must not make it audible
        strips[1].volume = 0.5
        strips[1].volume = 1
        XCTAssertEqual(strips[1].outputNode.outputVolume, 0)

        // Muted wins over soloed
        strips[2].isSoloed = true
        XCTAssertEqual(strips[2].outputNode.outputVolume, 0)

        strips[0].isSoloed = false
        strips[2].isSoloed = false
        XCTAssertEqual(strips.map { $0.outputNode.outputVolume }, [gain, 1, 0])
    }

    func testRemovingTheSoloedChannelRestoresTheOthers() {
        restore([MacChannelConfiguration(), MacChannelConfiguration()])
        audioEngine.channelStrips[0].isSoloed = true
        XCTAssertEqual(audioEngine.channelStrips[1].outputNode.outputVolume, 0)
        audioEngine.removeChannel(at: 0)
        XCTAssertEqual(audioEngine.channelStrips[0].outputNode.outputVolume, 1)
    }

    // MARK: - Output Devices

    func testRefreshingOutputsPreservesSelection() {
        let selected = audioEngine.outputs.selection
        for _ in 0..<3 {
            audioEngine.refreshOutputDevices()
            drainMainQueue()
            let devices = audioEngine.outputs.devices
            XCTAssertEqual(devices.count, Set(devices.map(\.id)).count)
            XCTAssertTrue(devices.allSatisfy { $0.isOutput && !$0.name.isEmpty })
            XCTAssertEqual(audioEngine.outputs.selection, selected)
        }
    }

    func testOutputSwitchAndReturnToSystemDefaultAreConfirmed() {
        var requests: [AudioDeviceID?] = []
        var accepts = true
        var outputs = MacAudioOutputs(defaults: defaults) { id in
            requests.append(id)
            return accepts
        }
        let stage = AudioDeviceInfo(id: 27, name: "Stage", uid: "usb-1", isOutput: true)
        let desk = AudioDeviceInfo(id: 12, name: "Desk", uid: "usb-2", isOutput: true)
        outputs.refresh([stage, desk], restoring: true)
        XCTAssertEqual(outputs.selection, .system)
        XCTAssertTrue(requests.isEmpty)
        outputs.select(.device(27))
        XCTAssertEqual(outputs.selectedDevice?.name, "Stage")
        XCTAssertEqual(defaults.string(forKey: "mac.selectedOutputDevice"), "usb-1")

        accepts = false
        outputs.select(.device(12))
        XCTAssertTrue(outputs.problem?.contains("Desk") == true)
        outputs.select(.system)
        XCTAssertNotNil(outputs.problem)
        XCTAssertEqual(outputs.selection, .device(27))
        XCTAssertEqual(defaults.string(forKey: "mac.selectedOutputDevice"), "usb-1")
        accepts = true
        outputs.select(.system)
        XCTAssertNil(outputs.problem)
        XCTAssertEqual(outputs.selection, .system)
        XCTAssertNil(defaults.object(forKey: "mac.selectedOutputDevice"))
        XCTAssertEqual(requests, [27, 12, nil, nil])
    }

    func testOutputRestoreUsesUIDAndRefreshNeverMovesTheShow() {
        defaults.set("usb-1", forKey: "mac.selectedOutputDevice")
        var requests: [AudioDeviceID?] = []
        var outputs = MacAudioOutputs(defaults: defaults) { id in requests.append(id); return true }
        let stage = AudioDeviceInfo(id: 27, name: "Stage", uid: "usb-1", isOutput: true)
        let other = AudioDeviceInfo(id: 27, name: "Other", uid: "different", isOutput: true)
        let returned = AudioDeviceInfo(id: 98, name: "Stage", uid: "usb-1", isOutput: true)
        outputs.refresh([stage], restoring: true)
        XCTAssertEqual(outputs.selection, .device(27))
        outputs.refresh([other])
        XCTAssertEqual(outputs.selection, .unavailable)
        XCTAssertNil(outputs.selectedDevice)
        outputs.refresh([other, returned])
        XCTAssertEqual(requests, [27])
        XCTAssertEqual(outputs.selection, .unavailable)
        outputs.select(.device(98))
        XCTAssertEqual(outputs.selection, .device(98))
        XCTAssertEqual(requests, [27, 98])
        outputs.refresh([])
        outputs.select(.device(98))
        XCTAssertNotNil(outputs.problem)
        XCTAssertEqual(outputs.selection, .unavailable)
        XCTAssertEqual(requests, [27, 98])
        XCTAssertEqual(defaults.string(forKey: "mac.selectedOutputDevice"), "usb-1")
    }

    func testMissingOrRejectedInterfaceLeavesSavedOutputAvailableForRetry() {
        defaults.set("usb-1", forKey: "mac.selectedOutputDevice")
        let stage = AudioDeviceInfo(id: 98, name: "Stage", uid: "usb-1", isOutput: true)
        var outputs = MacAudioOutputs(defaults: defaults) { $0 == nil }
        outputs.refresh([], restoring: true)
        XCTAssertEqual(outputs.selection, .unavailable)
        outputs.scanFailed()
        XCTAssertNotNil(outputs.problem)
        outputs.refresh([stage], restoring: true)
        XCTAssertEqual(outputs.selection, .unavailable)
        XCTAssertNotNil(outputs.problem)
        XCTAssertEqual(defaults.string(forKey: "mac.selectedOutputDevice"), "usb-1")
        outputs.select(.system)
        XCTAssertNil(outputs.problem)
        XCTAssertNil(defaults.object(forKey: "mac.selectedOutputDevice"))
        XCTAssertEqual(outputs.selection, .system)
    }

    func testDeviceWithManyStreamsIsReadWithoutOverrunning() {
        let bufferCount = 12
        let byteSize = AudioBufferList.sizeInBytes(maximumBuffers: bufferCount)
        let channels = MacAudioEngine.channelCount(byteSize: UInt32(byteSize)) { size, memory in
            XCTAssertEqual(Int(size), byteSize)
            XCTAssertGreaterThanOrEqual(malloc_size(memory), byteSize)
            let list = memory.assumingMemoryBound(to: AudioBufferList.self)
            list.pointee.mNumberBuffers = UInt32(bufferCount)
            for buffer in UnsafeMutableAudioBufferListPointer(list).indices {
                UnsafeMutableAudioBufferListPointer(list)[buffer].mNumberChannels = 2
            }
            return noErr
        }
        XCTAssertEqual(channels, 24)
        XCTAssertEqual(MacAudioEngine.channelCount(byteSize: 8) { _, _ in -1 }, 0)
    }

    // MARK: - Audio Input

    func testEveryAudioChannelHearsTheInput() throws {
        let level: Float = 0.25
        try feedInput(level)

        restore([MacChannelConfiguration(kind: .audioInput), MacChannelConfiguration(kind: .audioInput)])
        XCTAssertEqual(engine.outputConnectionPoints(for: engine.inputNode, outputBus: 0).count, 2)

        audioEngine.start()
        XCTAssertEqual(try renderedPeak(), level * 2, accuracy: 0.02)

        // Either one alone still has the input
        audioEngine.channelStrips[0].isMuted = true
        XCTAssertEqual(try renderedPeak(), level, accuracy: 0.02)
        audioEngine.channelStrips[0].isMuted = false
        audioEngine.channelStrips[1].isMuted = true
        XCTAssertEqual(try renderedPeak(), level, accuracy: 0.02)

        audioEngine.removeChannel(at: 1)
        XCTAssertEqual(try renderedPeak(), level, accuracy: 0.02)
    }

    // MARK: - Backing Track

    func testAMissingTrackDoesNotPlayThePreviousOne() throws {
        audioEngine.start()
        audioEngine.loadAndPlayBackingTrack(try makeTrack("First", level: 0.3))
        XCTAssertTrue(audioEngine.isBackingTrackPlaying)
        XCTAssertGreaterThan(try renderedPeak(), 0.2)

        audioEngine.loadAndPlayBackingTrack(BackingTrack(name: "Missing"))
        XCTAssertFalse(audioEngine.isBackingTrackPlaying)
        XCTAssertNil(audioEngine.currentBackingTrack)

        audioEngine.toggleBackingTrackPlayback()
        XCTAssertFalse(audioEngine.isBackingTrackPlaying)
        XCTAssertLessThan(try renderedPeak(), 0.01)
    }

    func testALoopDoesNotWaitForTheMainThreadAtTheSeam() throws {
        audioEngine.start()
        audioEngine.loadAndPlayBackingTrack(try makeTrack("Loop", level: 0.3, loops: true))

        // Render across frame 8,820 before the main queue can do any work.
        // Even a single zero at this seam would put a click in the signal.
        _ = try renderedPeak(buffers: 8)
        let audio = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: engine.manualRenderingFormat, frameCapacity: 4_096))
        XCTAssertEqual(try engine.renderOffline(4_096, to: audio), .success)
        for channel in 0..<2 {
            let samples = UnsafeBufferPointer(start: audio.floatChannelData![channel], count: Int(audio.frameLength))
            XCTAssertGreaterThan(samples.min() ?? 0, 0.2)
        }
    }

    func testLongLoopWrapsWhileConvertingSampleRate() throws {
        // Too large for the short loop cache. The player must stream and convert
        // from 48 kHz to the output's 44.1 kHz, including after a seek.
        audioEngine.start()
        let song = try makeTrack("Stream", level: 0.3, seconds: 4, loops: true, rate: 48_000)
        XCTAssertTrue(audioEngine.loadBackingTrack(song))
        audioEngine.seekBackingTrack(to: 3.96)
        audioEngine.startBackingTrack()
        drainMainQueue(for: 0.05)
        XCTAssertEqual(try renderedPeak(buffers: 8), 0.3, accuracy: 0.02)
        drainMainQueue(for: 0.12)
        XCTAssertTrue(audioEngine.isBackingTrackPlaying)
        XCTAssertLessThan(audioEngine.backingTrackPosition, 0.25)
        XCTAssertGreaterThan(audioEngine.backingTrackPosition, 0.05)
        XCTAssertEqual(try renderedPeak(), 0.3, accuracy: 0.02)
        audioEngine.stopBackingTrack()
        XCTAssertLessThan(try renderedPeak(), 0.01)
    }

    func testSeekWhilePausedAndReplaceALoopingTrack() throws {
        audioEngine.start()
        audioEngine.loadAndPlayBackingTrack(try makeTrack("Loop", level: 0.3, loops: true))
        XCTAssertGreaterThan(try renderedPeak(), 0.2)
        audioEngine.pauseBackingTrack()
        audioEngine.seekBackingTrack(to: 0.18)
        XCTAssertFalse(audioEngine.isBackingTrackPlaying)
        audioEngine.seekBackingTrack(to: .nan)
        XCTAssertEqual(audioEngine.backingTrackPosition, 0.18, accuracy: 0.001)
        XCTAssertLessThan(try renderedPeak(), 0.01)
        audioEngine.startBackingTrack()
        XCTAssertGreaterThan(try renderedPeak(), 0.2)

        // Finish callbacks for the old loop must leave the next song alone.
        audioEngine.loadAndPlayBackingTrack(try makeTrack("Next", level: 0.1, seconds: 2))
        drainMainQueue(for: 0.05)
        XCTAssertEqual(audioEngine.currentBackingTrack?.name, "Next")
        XCTAssertTrue(audioEngine.isBackingTrackPlaying)
        XCTAssertEqual(try renderedPeak(), 0.1, accuracy: 0.02)
        audioEngine.stopBackingTrack()
        drainMainQueue(for: 0.05)
        XCTAssertFalse(audioEngine.isBackingTrackPlaying)
        XCTAssertEqual(audioEngine.backingTrackPosition, 0)
        XCTAssertLessThan(try renderedPeak(), 0.01)
    }

    func testALoopingTrackKeepsPlaying() throws {
        audioEngine.start()
        audioEngine.loadAndPlayBackingTrack(try makeTrack("Loop", level: 0.3, loops: true))

        for pass in 1...20 {
            _ = try renderedPeak(buffers: 12)  // Longer than the track
            drainMainQueue(for: 0.05)
            XCTAssertTrue(audioEngine.isBackingTrackPlaying)
            XCTAssertGreaterThan(try renderedPeak(buffers: 2), 0.2, "Silent after pass \(pass)")
            XCTAssertTrue((0..<audioEngine.backingTrackDuration).contains(audioEngine.backingTrackPosition))
        }
    }

    func testATrackThatEndsStops() throws {
        audioEngine.start()
        audioEngine.loadAndPlayBackingTrack(try makeTrack("Once", level: 0.3))
        for _ in 0..<20 where audioEngine.isBackingTrackPlaying {
            _ = try renderedPeak(buffers: 12)
            drainMainQueue(for: 0.05)
        }
        XCTAssertFalse(audioEngine.isBackingTrackPlaying)
        XCTAssertNotNil(audioEngine.currentBackingTrack)
    }
}
