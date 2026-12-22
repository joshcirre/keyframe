import AVFoundation
import XCTest

/// Runs the real audio graph in manual rendering mode with Apple's built-in Audio Units.
@MainActor
final class AudioRestoreTests: XCTestCase {

    private let format = AVAudioFormat(standardFormatWithSampleRate: 48000, channels: 2)!
    private var graph: AVAudioEngine!
    private var loader: TestLoader!
    private var directory: URL!
    private var defaults: UserDefaults!
    private var suiteName: String!

    override func setUp() async throws {
        suiteName = "AudioRestoreTests-\(UUID().uuidString)"
        directory = FileManager.default.temporaryDirectory.appending(path: suiteName)
        defaults = UserDefaults(suiteName: suiteName)
        graph = AVAudioEngine()
        try graph.enableManualRenderingMode(.offline, format: format, maximumFrameCount: 512)
        loader = TestLoader()
    }

    override func tearDown() async throws {
        defaults.removePersistentDomain(forName: suiteName)
        try? FileManager.default.removeItem(at: directory)
    }

    // MARK: - Restore Order

    func testEffectsKeepConfiguredOrderWhenLaterOnesLoadFaster() async {
        loader.delays[kAudioUnitSubType_Reverb2] = 0.3
        let channel = ChannelConfiguration(
            instrument: .sampler,
            effects: [.effect(kAudioUnitSubType_Reverb2), .effect(kAudioUnitSubType_Delay, isBypassed: true)]
        )
        let engine = makeEngine()

        await restore([channel], on: engine)

        let strip = engine.channelStrips[0]
        XCTAssertEqual(strip.id, channel.id)
        XCTAssertEqual(strip.effectSlots.map(\.id), channel.effects.map(\.id))
        XCTAssertEqual(
            strip.effects.map(\.audioComponentDescription.componentSubType),
            [kAudioUnitSubType_Reverb2, kAudioUnitSubType_Delay]
        )
        XCTAssertEqual(strip.effects.map(\.auAudioUnit.shouldBypassEffect), [false, true])

        // The signal path follows the same order
        let next = graph.outputConnectionPoints(for: strip.instrument!, outputBus: 0).first?.node
        XCTAssertTrue(next === strip.effects[0])
        XCTAssertTrue(graph.outputConnectionPoints(for: strip.effects[0], outputBus: 0).first?.node === strip.effects[1])
    }

    func testMissingFirstEffectKeepsItsSavedStateAndPosition() async throws {
        let savedState = try await delayState(wetDryMix: 37)
        let missing = PluginConfiguration.effect(TestLoader.missingSubType, presetData: Data("do not lose".utf8), isBypassed: true)
        let delay = PluginConfiguration.effect(kAudioUnitSubType_Delay, presetData: savedState)
        var channel = ChannelConfiguration(instrument: .sampler, effects: [missing, delay])
        let engine = makeEngine()

        await restore([channel], on: engine)

        let strip = engine.channelStrips[0]
        XCTAssertEqual(strip.failedSlots.map(\.id), [missing.id])
        XCTAssertEqual(try wetDryMix(of: strip.effects[0]), 37, accuracy: 0.01)

        // Index 1 is still the delay for controls, bypass lists and the UI
        XCTAssertTrue(strip.getEffectParameters(at: 0).isEmpty)
        let mix = try XCTUnwrap(strip.getEffectParameters(at: 1).first { $0.address == AUParameterAddress(kDelayParam_WetDryMix) })
        XCTAssertTrue(strip.setEffectParameter(at: 1, keyPath: mix.keyPath, fallbackAddress: nil, normalizedValue: 0.5, outputMinimum: 0, outputMaximum: 1))
        strip.applyEffectBypasses([false, true])
        XCTAssertTrue(strip.effects[0].auAudioUnit.shouldBypassEffect)

        strip.captureState(into: &channel)
        XCTAssertEqual(channel.effects[0], missing)
        XCTAssertTrue(channel.effects[1].isBypassed)
        XCTAssertNotEqual(channel.effects[1].presetData, savedState)
    }

    func testFailedPluginCanBeRetriedInPlace() async throws {
        loader.failing = [kAudioUnitSubType_Delay]
        let savedState = try await delayState(wetDryMix: 21)
        let channel = ChannelConfiguration(effects: [
            .effect(kAudioUnitSubType_Delay, presetData: savedState, isBypassed: true), .effect(kAudioUnitSubType_Reverb2)
        ])
        let engine = makeEngine()
        await restore([channel], on: engine)
        let strip = engine.channelStrips[0]
        XCTAssertEqual(strip.failedSlots.count, 1)

        loader.failing = []
        await strip.retryPlugin(id: channel.effects[0].id)

        XCTAssertTrue(strip.failedSlots.isEmpty)
        XCTAssertEqual(strip.effects[0].audioComponentDescription.componentSubType, kAudioUnitSubType_Delay)
        XCTAssertEqual(try wetDryMix(of: strip.effects[0]), 21, accuracy: 0.01)
        XCTAssertTrue(strip.effects[0].auAudioUnit.shouldBypassEffect)
    }

    // MARK: - Unreadable Presets

    func testUnreadablePresetIsKeptUntilTheCurrentSoundIsAccepted() async throws {
        let garbage = Data("not a preset".utf8)
        var sampler = PluginConfiguration.sampler
        sampler.presetData = garbage
        let delay = PluginConfiguration.effect(kAudioUnitSubType_Delay, presetData: garbage)
        let store = SessionStore(directory: directory)
        store.currentSession.channels = [ChannelConfiguration(instrument: sampler, effects: [delay])]
        let engine = makeEngine()
        await restore(store.currentSession.channels, on: engine)
        let strip = engine.channelStrips[0]
        XCTAssertEqual(strip.unreadableSlots.map(\.id), [sampler.id, delay.id])
        XCTAssertTrue(strip.failedSlots.isEmpty)

        strip.setEffectBypassed(true, at: 0)
        strip.captureState(into: &store.currentSession.channels[0])
        XCTAssertEqual(store.currentSession.channels[0].instrument?.presetData, garbage)
        XCTAssertEqual(store.currentSession.channels[0].effects[0].presetData, garbage)
        XCTAssertTrue(store.currentSession.channels[0].effects[0].isBypassed)

        store.reportUnreadablePresets(in: engine.channelStrips)
        XCTAssertNotNil(store.recoveryMessage)

        // Nothing to wait for: a Save As can follow at once
        store.useCurrentSound(ofSlot: delay.id, in: strip)
        XCTAssertEqual(strip.unreadableSlots.map(\.id), [sampler.id])
        let saved = try XCTUnwrap(store.currentSession.channels[0].effects[0].presetData)
        XCTAssertNoThrow(try PropertyListSerialization.propertyList(from: saved, format: nil))
        XCTAssertEqual(store.currentSession.channels[0].instrument?.presetData, garbage)
        let recovered = try FileManager.default.contentsOfDirectory(at: directory.appending(path: "Recovery"), includingPropertiesForKeys: nil)
        XCTAssertEqual(try recovered.map { try Data(contentsOf: $0) }, [garbage])
    }

    func testUnreadablePresetStaysProtectedWhenItCannotBeSetAside() async throws {
        let garbage = Data("not a preset".utf8)
        let delay = PluginConfiguration.effect(kAudioUnitSubType_Delay, presetData: garbage)
        try Data().write(to: directory)  // A file where the folder belongs
        let store = SessionStore(directory: directory)
        store.currentSession.channels = [ChannelConfiguration(effects: [delay])]
        let engine = makeEngine()
        await restore(store.currentSession.channels, on: engine)

        store.recoveryMessage = nil
        store.useCurrentSound(ofSlot: delay.id, in: engine.channelStrips[0])
        XCTAssertNotNil(store.recoveryMessage)

        XCTAssertEqual(engine.channelStrips[0].unreadableSlots.map(\.id), [delay.id])
        XCTAssertEqual(store.currentSession.channels[0].effects[0].presetData, garbage)
    }

    func testUnreadablePresetStaysProtectedWhenThePluginHasNothingToSave() async throws {
        let description = AudioComponentDescription(
            componentType: kAudioUnitType_Effect, componentSubType: 0x6E73_7461, componentManufacturer: 0x7465_7374,
            componentFlags: 0, componentFlagsMask: 0
        )
        AUAudioUnit.registerSubclass(StatelessUnit.self, as: description, name: "Test: Stateless", version: 1)
        let garbage = Data("not a preset".utf8)
        var plugin = PluginConfiguration.effect(description.componentSubType, presetData: garbage)
        plugin.componentManufacturer = description.componentManufacturer
        let store = SessionStore(directory: directory)
        store.currentSession.channels = [ChannelConfiguration(effects: [plugin])]
        let engine = makeEngine()
        await restore(store.currentSession.channels, on: engine)
        let strip = engine.channelStrips[0]
        XCTAssertEqual(strip.unreadableSlots.map(\.id), [plugin.id])

        store.recoveryMessage = nil
        store.useCurrentSound(ofSlot: plugin.id, in: strip)

        XCTAssertNotNil(store.recoveryMessage)
        XCTAssertEqual(strip.unreadableSlots.map(\.id), [plugin.id])
        XCTAssertEqual(store.currentSession.channels[0].effects[0].presetData, garbage)
    }

    func testRepeatedPedalStillSetsItsMappedParameter() async throws {
        let engine = makeEngine()
        await restore([ChannelConfiguration(instrument: .sampler)], on: engine)
        let strip = engine.channelStrips[0]
        let parameter = try XCTUnwrap(strip.instrument?.auAudioUnit.parameterTree?.allParameters.first {
            $0.flags.contains(.flag_IsWritable) && $0.maxValue > $0.minValue
        })
        strip.ccParameterMappings = [CCParameterMapping(cc: 64, parameterAddress: parameter.address, parameterName: "")]
        strip.rebuildCCParamCache()
        let pedal = PedalControl(sourceName: "Keys", channel: 0, inputCC: 64)

        XCTAssertEqual(strip.movePedal(64, to: 0, from: pedal), 0)
        parameter.value = parameter.maxValue
        XCTAssertNil(strip.movePedal(64, to: 0, from: pedal))
        XCTAssertEqual(parameter.value, parameter.minValue)
    }

    // MARK: - Adding Effects

    func testEffectsAddedTogetherAreSavedInChainOrder() async throws {
        let store = SessionStore(directory: directory)
        let engine = makeEngine()
        let strip = engine.addChannel()!
        store.currentSession.channels = [ChannelConfiguration(id: strip.id)]
        var saved: [PluginConfiguration] { store.currentSession.channels[0].effects }

        // Two of the same plugin, so matching by component would confuse them
        let slow = PluginConfiguration.effect(kAudioUnitSubType_Delay)
        let missing = PluginConfiguration.effect(TestLoader.missingSubType)
        let fast = PluginConfiguration.effect(kAudioUnitSubType_Delay)
        loader.held = [kAudioUnitSubType_Delay]
        var finished = 0
        func add(_ plugin: PluginConfiguration) {
            strip.addEffect(plugin.audioComponentDescription, id: plugin.id) { success, _ in
                XCTAssertEqual(success, plugin != missing)
                if success { store.addEffect(plugin, to: strip) }
                finished += 1
            }
        }
        add(slow)
        await waitUntil { self.loader.heldCount == 1 }
        loader.held = []
        add(missing)
        add(fast)
        await waitUntil { finished == 2 }
        XCTAssertEqual(saved.map(\.id), [fast.id])

        // A MIDI control finds its effect while the lists still differ
        store.currentSession.controlBindings = [ControlBinding(
            name: "Enable",
            input: ControlMIDIInput(messageType: .controlChange, number: 20),
            behavior: .continuous,
            actions: [ControlAction(kind: .pluginEnabled, channelId: strip.id, pluginId: fast.id, displayName: "Enable")]
        )]
        let midi = MIDIEngine(defaults: defaults, sessionStore: store)
        midi.testOutput = .init(strips: [strip]) { _, _ in }
        midi.receive([.init(status: 0xB0, data1: 20, data2: 0)], from: nil)
        XCTAssertEqual(strip.effectSlots.first { $0.id == fast.id }?.isBypassed, true)
        XCTAssertEqual(strip.effectSlots.first { $0.id == slow.id }?.isBypassed, false)
        XCTAssertEqual(saved.map(\.isBypassed), [true])

        loader.releaseHeld()
        await waitUntil { finished == 3 }
        XCTAssertEqual(saved.map(\.id), [slow.id, fast.id])
        XCTAssertEqual(strip.effectSlots.map(\.id), [slow.id, fast.id])

        strip.captureState(into: &store.currentSession.channels[0])
        XCTAssertEqual(saved.map(\.isBypassed), [false, true])
        XCTAssertTrue(saved.allSatisfy { $0.presetData != nil })
    }

    // MARK: - Late and Missing Results

    func testResultArrivingAfterRemovalIsDropped() async {
        loader.held = [kAudioUnitSubType_Delay]
        let engine = makeEngine()
        let finished = expectation(description: "restore finished")
        engine.restorePlugins(from: [ChannelConfiguration(effects: [.effect(kAudioUnitSubType_Delay)])]) { finished.fulfill() }
        await waitUntil { self.loader.heldCount == 1 }
        let strip = engine.channelStrips[0]

        engine.removeChannel(at: 0)
        loader.releaseHeld()

        await fulfillment(of: [finished], timeout: 5)
        XCTAssertTrue(strip.effects.isEmpty)
        XCTAssertFalse(graph.attachedNodes.contains { $0 is AVAudioUnitEffect })
    }

    func testInteractiveLoadStillReportsBackAfterRemoval() async {
        loader.held = [kAudioUnitSubType_Sampler]
        let engine = makeEngine()
        let strip = engine.addChannel()!
        let reported = expectation(description: "completion called")
        strip.loadInstrument(PluginConfiguration.sampler.audioComponentDescription, id: UUID()) { success, _ in
            XCTAssertFalse(success)
            reported.fulfill()
        }
        await waitUntil { self.loader.heldCount == 1 }

        engine.removeAllChannels()
        loader.releaseHeld()

        await fulfillment(of: [reported], timeout: 5)
        XCTAssertNil(strip.instrument)
    }

    func testHungPluginTimesOutAndLaterOnesStillLoad() async {
        loader.held = [kAudioUnitSubType_Reverb2]
        let engine = makeEngine(timeout: 0.2)
        await restore([ChannelConfiguration(effects: [
            .effect(kAudioUnitSubType_Reverb2), .effect(kAudioUnitSubType_Delay)
        ])], on: engine)

        let strip = engine.channelStrips[0]
        XCTAssertTrue(strip.effectSlots[0].isFailed)
        XCTAssertEqual(strip.effectSlots[1].status, .loaded)

        loader.releaseHeld()
        try? await Task.sleep(for: .milliseconds(100))
        XCTAssertTrue(strip.effectSlots[0].isFailed)
        XCTAssertEqual(strip.effects.count, 1)
    }

    func testContinueWithoutFinishesOnce() async {
        loader.held = [kAudioUnitSubType_Reverb2]
        let engine = makeEngine()
        var completions = 0
        engine.restorePlugins(from: [ChannelConfiguration(effects: [.effect(kAudioUnitSubType_Reverb2)])]) { completions += 1 }
        await waitUntil { self.loader.heldCount == 1 }
        XCTAssertTrue(engine.isRestoringPlugins)

        engine.skipRemainingPlugins()
        XCTAssertFalse(engine.isRestoringPlugins)
        loader.releaseHeld()
        try? await Task.sleep(for: .milliseconds(100))

        XCTAssertEqual(completions, 1)
        XCTAssertTrue(engine.channelStrips[0].effectSlots[0].isFailed)
    }

    func testNewerRestoreReplacesOneInProgress() async {
        loader.held = [kAudioUnitSubType_Reverb2]
        let engine = makeEngine()
        var oldCompletions = 0
        engine.restorePlugins(from: [ChannelConfiguration(effects: [.effect(kAudioUnitSubType_Reverb2)])]) { oldCompletions += 1 }
        await waitUntil { self.loader.heldCount == 1 }

        let newer = ChannelConfiguration(effects: [.effect(kAudioUnitSubType_Delay)])
        await restore([newer], on: engine)
        loader.releaseHeld()
        try? await Task.sleep(for: .milliseconds(100))

        XCTAssertEqual(oldCompletions, 1)
        XCTAssertEqual(engine.channelStrips.map(\.id), [newer.id])
        XCTAssertEqual(engine.channelStrips[0].effects.count, 1)
        XCTAssertFalse(engine.isRestoringPlugins)
    }

    // MARK: - Starting and Stopping

    func testEngineStaysStoppedUntilMixerSettingsAreApplied() async throws {
        try feedInput(0.5)
        loader.held = [kAudioUnitSubType_Delay]
        let engine = makeEngine()
        engine.start()
        XCTAssertTrue(engine.isRunning)

        let mutedMic = ChannelConfiguration(kind: .audioInput, effects: [.effect(kAudioUnitSubType_Delay)], isMuted: true)
        let finished = expectation(description: "restore finished")
        engine.restorePlugins(from: [mutedMic]) {
            XCTAssertFalse(engine.isRunning)
            finished.fulfill()
        }
        await waitUntil { self.loader.heldCount == 1 }
        XCTAssertFalse(graph.isRunning)
        XCTAssertTrue(engine.channelStrips[0].isMuted)

        loader.releaseHeld()
        await fulfillment(of: [finished], timeout: 5)
        XCTAssertTrue(engine.isRunning)
        XCTAssertLessThan(try render(cycles: 4).peak, 0.001)
    }

    func testRestoreDoesNotRestartWhatThePerformerStopped() async {
        let engine = makeEngine()
        engine.start()
        engine.stop()

        await restore([ChannelConfiguration(effects: [.effect(kAudioUnitSubType_Delay)])], on: engine)
        engine.recoverIfNeeded()

        XCTAssertEqual(engine.status, .stopped)
        XCTAssertFalse(graph.isRunning)
    }

    func testOutputLossRule() {
        let interface = AudioOutputRoute(id: "usb", name: "Interface", isBuiltIn: false)
        let headphones = AudioOutputRoute(id: "hp", name: "Headphones", isBuiltIn: false)
        let speaker = AudioOutputRoute(id: "spk", name: "Speaker", isBuiltIn: true)
        func lost(_ active: AudioOutputRoute?, _ current: AudioOutputRoute?, removed: Bool = false) -> Bool {
            AudioOutputRoute.wasLost(active: active, current: current, deviceRemoved: removed)
        }

        XCTAssertTrue(lost(interface, speaker))
        XCTAssertTrue(lost(interface, nil))
        XCTAssertTrue(lost(interface, headphones, removed: true))
        XCTAssertFalse(lost(interface, headphones))
        XCTAssertFalse(lost(interface, interface, removed: true))
        XCTAssertFalse(lost(speaker, interface))
        XCTAssertFalse(lost(nil, speaker, removed: true))
    }

    // MARK: - Audio Input

    func testTwoInputChannelsBothReceiveTheHardwareInput() async throws {
        try feedInput(0.5)
        let engine = makeEngine()
        await restore([
            ChannelConfiguration(kind: .audioInput, pan: -1),
            ChannelConfiguration(kind: .audioInput, pan: 1)
        ], on: engine)
        engine.start()

        let both = try render(cycles: 8)
        XCTAssertGreaterThan(both.left, 0.1)
        XCTAssertGreaterThan(both.right, 0.1)

        // Muting one leaves the other alone
        engine.channelStrips[0].isMuted = true
        _ = try render(cycles: 8)
        let one = try render(cycles: 2)
        XCTAssertLessThan(one.left, 0.001)
        XCTAssertGreaterThan(one.right, 0.1)

        // So does removing it
        engine.removeChannel(at: 0)
        XCTAssertGreaterThan(try render(cycles: 8).right, 0.1)
    }

    /// The system mixer already ramps gain, so mute and volume changes need no ramp of ours.
    func testMuteDoesNotStep() async throws {
        try feedInput(0.5)
        let engine = makeEngine()
        await restore([ChannelConfiguration(kind: .audioInput)], on: engine)
        engine.start()
        let before = try render(cycles: 8)

        engine.channelStrips[0].isMuted = true
        let after = try render(cycles: 8)

        XCTAssertGreaterThan(before.left, 0.1)
        XCTAssertLessThan(after.largestStep, before.left / 20)
        XCTAssertLessThan(try render(cycles: 1).peak, 0.001)
    }

    func testFeedbackRule() {
        XCTAssertTrue(AudioOutputRoute.wouldFeedBack(inputs: [.builtInMic], outputs: [.builtInSpeaker]))
        XCTAssertFalse(AudioOutputRoute.wouldFeedBack(inputs: [.builtInMic], outputs: [.headphones]))
        XCTAssertFalse(AudioOutputRoute.wouldFeedBack(inputs: [.usbAudio], outputs: [.builtInSpeaker]))
        XCTAssertFalse(AudioOutputRoute.wouldFeedBack(inputs: [.usbAudio], outputs: [.usbAudio]))
        XCTAssertFalse(AudioOutputRoute.wouldFeedBack(inputs: [], outputs: [.builtInSpeaker]))
    }

    func testInputIsSilentWhileItWouldFeedBack() async throws {
        try feedInput(0.5)
        let engine = makeEngine()
        engine.silenceInputIfNeeded(inputs: [.builtInMic], outputs: [.builtInSpeaker])
        XCTAssertFalse(engine.isInputSilenced)  // There is nothing to silence yet
        await restore([ChannelConfiguration(kind: .audioInput, volume: 0.8)], on: engine)
        engine.start()

        XCTAssertTrue(engine.isInputSilenced)
        XCTAssertLessThan(try render(cycles: 8).peak, 0.001)
        XCTAssertEqual(engine.channelStrips[0].volume, 0.8)
        XCTAssertFalse(engine.channelStrips[0].isMuted)

        engine.silenceInputIfNeeded(inputs: [.builtInMic], outputs: [.headphones])
        XCTAssertFalse(engine.isInputSilenced)
        XCTAssertGreaterThan(try render(cycles: 8).peak, 0.1)

        engine.silenceInputIfNeeded(inputs: [.builtInMic], outputs: [.builtInSpeaker])
        _ = try render(cycles: 8)
        XCTAssertLessThan(try render(cycles: 1).peak, 0.001)
    }

    // MARK: - Host Clock

    func testHostedPluginSeesAdvancingPosition() async throws {
        let engine = makeEngine()
        await restore([ChannelConfiguration(instrument: .sampler)], on: engine)
        engine.setTempo(90)
        engine.start()
        let unit = try XCTUnwrap(engine.channelStrips[0].instrument?.auAudioUnit)
        let musicalContext = try XCTUnwrap(unit.musicalContextBlock)
        let transport = try XCTUnwrap(unit.transportStateBlock)

        func read() -> (tempo: Double, beat: Double, sample: Double, flags: AUHostTransportStateFlags) {
            var tempo = 0.0, beat = 0.0, sample = 0.0
            var flags = AUHostTransportStateFlags()
            XCTAssertTrue(musicalContext(&tempo, nil, nil, &beat, nil, nil))
            XCTAssertTrue(transport(&flags, &sample, nil, nil))
            return (tempo, beat, sample, flags)
        }

        _ = try render(cycles: 1)
        let first = read()
        XCTAssertEqual(first.tempo, 90)
        XCTAssertEqual(first.flags, [.changed, .moving])

        _ = try render(cycles: 100)
        let later = read()
        XCTAssertEqual(later.sample - first.sample, 100 * 512, accuracy: 0.5)
        XCTAssertEqual(later.beat - first.beat, 100 * 512 / 48000 * 1.5, accuracy: 0.0001)
        XCTAssertEqual(later.flags, .moving)
    }

    func testClockFollowsTempoAndTransport() {
        let clock = HostTransportClock(tempo: 120)
        clock.setSampleRate(48000)
        clock.beginCycle(frameCount: 24000)
        clock.beginCycle(frameCount: 24000)
        XCTAssertEqual(clock.beatPosition, 1, accuracy: 1e-9)

        // A tempo change bends the timeline without jumping
        clock.setTempo(60)
        clock.beginCycle(frameCount: 24000)
        XCTAssertEqual(clock.beatPosition, 1.5, accuracy: 1e-9)

        var offset = 0
        var downbeat = -1.0
        _ = clock.makeMusicalContextBlock()(nil, nil, nil, nil, &offset, &downbeat)
        XCTAssertEqual(offset, 24000)
        XCTAssertEqual(downbeat, 0)

        clock.setPlaying(false)
        clock.beginCycle(frameCount: 24000)
        let stoppedAt = clock.samplePosition
        clock.beginCycle(frameCount: 24000)
        XCTAssertEqual(clock.samplePosition, stoppedAt)

        clock.setPlaying(true)
        clock.beginCycle(frameCount: 24000)
        XCTAssertEqual(clock.beatPosition, 0)
    }

    // MARK: - Song Activation

    func testActivatingASongIsIdempotentAndCommitsOnce() async {
        let fixture = await makeCoordinator()
        let (coordinator, engine, song) = (fixture.coordinator, fixture.engine, fixture.song)
        let store = SessionStore.shared

        for _ in 1...2 {
            fixture.counts.reset()
            coordinator.toggleFreeMode()
            XCTAssertTrue(coordinator.isFreeModeEnabled)

            coordinator.activateSong(song)

            XCTAssertFalse(coordinator.isFreeModeEnabled)
            XCTAssertEqual(fixture.counts.saves, 1)
            XCTAssertEqual(fixture.counts.broadcasts, 1)
            XCTAssertEqual(store.currentSession.activeSongId, song.id)
            XCTAssertEqual(store.currentSession.channels.map(\.volume), [0.25, 0.75])
            XCTAssertEqual(engine.channelStrips.map(\.volume), [0.25, 0.75])
            XCTAssertEqual(engine.channelStrips.map(\.isMuted), [true, false])
            XCTAssertEqual(engine.channelStrips[0].effectBypasses, [false, true])
            XCTAssertEqual(MIDIEngine.shared.currentRootNote, song.playedRootNote)
            XCTAssertEqual(engine.currentTempo, 93)
        }

        // One fader move is still one save
        fixture.counts.reset()
        engine.channelStrips[1].volume = 0.5
        XCTAssertEqual(fixture.counts.saves, 1)
        XCTAssertEqual(store.currentSession.channels[1].volume, 0.5)
    }

    func testAPickedSessionStartsWithoutFreeMode() async {
        let fixture = await makeCoordinator()
        fixture.coordinator.toggleFreeMode()

        let picked = Session(name: "Picked")
        fixture.coordinator.prepareSession(picked)

        XCTAssertFalse(fixture.coordinator.isFreeModeEnabled)
        XCTAssertEqual(SessionStore.shared.currentSession.id, picked.id)
    }

    func testMIDITriggerSwitchesBeforeItReturns() async {
        let fixture = await makeCoordinator()
        fixture.coordinator.toggleFreeMode()

        XCTAssertEqual(MIDIEngine.shared.onSongTrigger?(61, 1, nil), false)
        XCTAssertEqual(MIDIEngine.shared.onSongTrigger?(60, 1, nil), true)

        XCTAssertEqual(SessionStore.shared.currentSession.activeSongId, fixture.song.id)
        XCTAssertEqual(MIDIEngine.shared.currentRootNote, fixture.song.playedRootNote)
        XCTAssertEqual(fixture.engine.channelStrips[0].volume, 0.25)
        XCTAssertFalse(fixture.coordinator.isFreeModeEnabled)
    }

    func testLaunchRestoresTheSameStateAsSelectingTheSong() async {
        let fixture = await makeCoordinator(activeAtLaunch: true)

        XCTAssertEqual(fixture.engine.channelStrips.map(\.volume), [0.25, 0.75])
        XCTAssertEqual(fixture.engine.channelStrips[0].effectBypasses, [false, true])
        XCTAssertEqual(fixture.engine.masterVolume, 0.6)
        XCTAssertEqual(fixture.engine.currentTempo, 93)
        XCTAssertTrue(fixture.engine.isRunning)
        XCTAssertEqual(fixture.counts.saves, 0)
        XCTAssertEqual(fixture.counts.broadcasts, 1)
    }

    func testMediaServicesResetForgetsHeldNotesAndPedals() async {
        let fixture = await makeCoordinator()
        let midi = MIDIEngine.shared
        let strip = ChannelStrip(engine: graph, index: 0, pluginLoader: { _, _ in })
        strip.midiSourceName = nil
        midi.testOutput = .init(strips: [strip]) { _, _ in }
        defer { midi.testOutput = nil }
        midi.receive([.init(status: 0x90, data1: 64, data2: 100), .init(status: 0xB0, data1: 64, data2: 127)], from: nil)
        XCTAssertTrue(midi.hasActiveNoteState)
        XCTAssertTrue(strip.isPedalHeld(64, by: PedalControl(sourceName: nil, channel: 0, inputCC: 64)))

        fixture.engine.onMediaServicesReset?()

        XCTAssertFalse(midi.hasActiveNoteState)
        XCTAssertFalse(strip.isPedalHeld(64, by: PedalControl(sourceName: nil, channel: 0, inputCC: 64)))
        await waitUntil { !fixture.engine.isRestoringPlugins }
    }

    func testReplacedInstrumentStartsWithPedalsUp() async {
        let engine = makeEngine()
        await restore([ChannelConfiguration(instrument: .sampler)], on: engine)
        let strip = engine.channelStrips[0]
        XCTAssertEqual(strip.movePedal(64, to: 127, from: PedalControl(sourceName: "Keys", channel: 0, inputCC: 64)), 127)
        strip.setEffectBypassed(true, at: 0)
        XCTAssertTrue(strip.isPedalHeld(64, by: PedalControl(sourceName: "Keys", channel: 0, inputCC: 64)))

        await withCheckedContinuation { continuation in
            strip.loadInstrument(PluginConfiguration.sampler.audioComponentDescription, id: UUID()) { _, _ in continuation.resume() }
        }
        XCTAssertFalse(strip.isPedalHeld(64, by: PedalControl(sourceName: "Keys", channel: 0, inputCC: 64)))
    }

    // MARK: - Background Save

    func testBackgroundSaveReadsOnePluginPerTurnAndEndsOnce() async throws {
        let fixture = await makeBackgroundFixture()
        fixture.store.currentSession.name = "Known already"
        fixture.store.saveCurrentSession()

        // Stands in for MIDI messages that arrive while the save is running
        var capturedAtEachTurn: [Int] = []
        func deliver() {
            capturedAtEachTurn.append(fixture.captured)
            if capturedAtEachTurn.count < 4 { DispatchQueue.main.async { deliver() } }
        }
        fixture.coordinator.saveForBackground()
        deliver()
        await waitUntil { fixture.task.ends == 1 }
        XCTAssertEqual(capturedAtEachTurn, [0, 1, 2, 3])

        XCTAssertEqual(try savedSession().name, "Known already")
        XCTAssertTrue(try savedSession().channels[0].allPresets.allSatisfy { $0 != nil })
        fixture.task.expire?()
        XCTAssertEqual(fixture.task.ends, 1)
    }

    func testExpiredBackgroundSaveKeepsWhatItHas() async throws {
        let fixture = await makeBackgroundFixture(presetData: try await delayState(wetDryMix: 12))
        let original = fixture.store.currentSession.channels[0].allPresets
        fixture.coordinator.saveForBackground()
        DispatchQueue.main.async { fixture.task.expire?() }  // Straight after the first plugin
        await waitUntil { fixture.task.ends == 1 }
        let presets = try savedSession().channels[0].allPresets
        XCTAssertNotEqual(presets[0], original[0])
        XCTAssertEqual(Array(presets.dropFirst()), Array(original.dropFirst()))

        // Nothing carries on afterwards
        await nextTurn()
        await nextTurn()
        XCTAssertEqual(fixture.store.currentSession.channels[0].allPresets, presets)
        XCTAssertEqual(fixture.task.ends, 1)
    }

    /// A copy made with Save As has the same channel and plugin ids as the original.
    func testLoadingASessionStopsTheBackgroundSave() async throws {
        let fixture = await makeBackgroundFixture()
        let old = fixture.store.currentSession
        let copy = Session(name: "Copy", channels: old.channels)
        loader.held = [kAudioUnitSubType_Sampler, kAudioUnitSubType_Delay, kAudioUnitSubType_Reverb2]

        fixture.coordinator.saveForBackground()
        DispatchQueue.main.async {
            XCTAssertEqual(fixture.captured, 1)
            fixture.coordinator.loadSession(copy)
        }
        for _ in 0..<4 { await nextTurn() }

        XCTAssertEqual(fixture.store.currentSession.id, copy.id)
        XCTAssertEqual(fixture.captured, 0)
        await waitUntil { fixture.task.ends == 1 }
        XCTAssertEqual(try savedSession().id, copy.id)
        loader.releaseHeld()
        await waitUntil { !fixture.engine.isRestoringPlugins }
    }

    func testSecondBackgroundSaveReplacesTheFirst() async throws {
        let fixture = await makeBackgroundFixture()
        fixture.coordinator.saveForBackground()
        await nextTurn()
        fixture.coordinator.saveForBackground()
        await waitUntil { fixture.task.ends == 2 }
        XCTAssertTrue(try savedSession().channels[0].allPresets.allSatisfy { $0 != nil })
        for _ in 0..<4 { await nextTurn() }
        XCTAssertEqual(fixture.task.ends, 2)
    }

    // MARK: - CPU Meter

    func testCPUMeterReleasesThreadPorts() {
        let engine = makeEngine()
        func references() -> mach_port_urefs_t {
            let thread = mach_thread_self()
            defer { mach_port_deallocate(mach_task_self_, thread) }
            var count: mach_port_urefs_t = 0
            XCTAssertEqual(mach_port_get_refs(mach_task_self_, thread, MACH_PORT_RIGHT_SEND, &count), KERN_SUCCESS)
            return count
        }

        let before = references()
        for _ in 0..<50 { _ = engine.getProcessCPUUsage() }
        XCTAssertLessThan(references(), before + 10)
    }

    // MARK: - Helpers

    private func makeEngine(timeout: TimeInterval = 10) -> AudioEngine {
        AudioEngine(engine: graph, usesAudioSession: false, pluginLoadTimeout: timeout) { [loader] in
            loader!.load($0, completion: $1)
        }
    }

    private func restore(_ channels: [ChannelConfiguration], on engine: AudioEngine) async {
        await withCheckedContinuation { continuation in
            engine.restorePlugins(from: channels) { continuation.resume() }
        }
    }

    private func waitUntil(_ condition: () -> Bool) async {
        for _ in 0..<500 where !condition() {
            try? await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertTrue(condition())
    }

    private func feedInput(_ value: Float) throws {
        let mono = AVAudioFormat(standardFormatWithSampleRate: 48000, channels: 1)!
        let buffer = AVAudioPCMBuffer(pcmFormat: mono, frameCapacity: 4096)!
        for frame in 0..<4096 { buffer.floatChannelData![0][frame] = value }
        XCTAssertTrue(graph.inputNode.setManualRenderingInputPCMFormat(mono) { frameCount in
            buffer.frameLength = frameCount
            return UnsafePointer(buffer.audioBufferList)
        })
    }

    private struct Rendered {
        var left: Float = 0
        var right: Float = 0
        var largestStep: Float = 0
        var peak: Float { max(left, right) }
    }

    /// Peaks over the rendered audio, and the biggest jump between neighbouring samples.
    private func render(cycles: Int) throws -> Rendered {
        var result = Rendered()
        var previous: Float?
        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 512)!
        for _ in 0..<cycles {
            XCTAssertEqual(try graph.renderOffline(512, to: buffer), .success)
            for frame in 0..<Int(buffer.frameLength) {
                let left = buffer.floatChannelData![0][frame]
                result.left = max(result.left, abs(left))
                result.right = max(result.right, abs(buffer.floatChannelData![1][frame]))
                if let previous { result.largestStep = max(result.largestStep, abs(left - previous)) }
                previous = left
            }
        }
        return result
    }

    private func delayState(wetDryMix: Float) async throws -> Data {
        let unit = AVAudioUnitDelay()
        unit.wetDryMix = wetDryMix
        return try PropertyListSerialization.data(
            fromPropertyList: XCTUnwrap(unit.auAudioUnit.fullState), format: .binary, options: 0
        )
    }

    private func wetDryMix(of unit: AVAudioUnit) throws -> Float {
        let tree = try XCTUnwrap(unit.auAudioUnit.parameterTree)
        return try XCTUnwrap(tree.parameter(withAddress: AUParameterAddress(kDelayParam_WetDryMix))).value
    }

    private final class FakeBackgroundTask {
        var ends = 0
        var expire: (() -> Void)?
    }

    @MainActor
    private struct BackgroundFixture {
        let coordinator: PerformanceCoordinator
        let engine: AudioEngine
        let store: SessionStore
        let task: FakeBackgroundTask
        var captured: Int { store.currentSession.channels[0].allPresets.compactMap { $0 }.count }
    }

    /// One channel with three plugins, saving to a folder of its own.
    private func makeBackgroundFixture(presetData: Data? = nil) async -> BackgroundFixture {
        let store = SessionStore(directory: directory)
        var sampler = PluginConfiguration.sampler
        sampler.presetData = presetData
        store.currentSession = Session(channels: [ChannelConfiguration(instrument: sampler, effects: [
            .effect(kAudioUnitSubType_Delay, presetData: presetData), .effect(kAudioUnitSubType_Reverb2, presetData: presetData)
        ])])
        let engine = makeEngine()
        let coordinator = PerformanceCoordinator(audioEngine: engine, sessionStore: store)
        let task = FakeBackgroundTask()
        coordinator.broadcast = { _ in }
        coordinator.beginBackgroundTask = { expire in
            task.expire = expire
            return { task.ends += 1 }
        }
        coordinator.launchIfNeeded()
        await waitUntil { coordinator.isReady }
        return BackgroundFixture(coordinator: coordinator, engine: engine, store: store, task: task)
    }

    private func savedSession() throws -> Session {
        try JSONDecoder().decode(Session.self, from: Data(contentsOf: directory.appending(path: "CurrentSession.json")))
    }

    /// Returns after the work already on the main queue, as a MIDI message would arrive.
    private func nextTurn() async {
        await withCheckedContinuation { continuation in
            DispatchQueue.main.async { continuation.resume() }
        }
    }

    private final class Counts {
        var saves = 0
        var broadcasts = 0
        func reset() { (saves, broadcasts) = (0, 0) }
    }

    /// Two channels, and a song that sets both mixers, the bypasses and the tempo.
    private func makeCoordinator(
        activeAtLaunch: Bool = false
    ) async -> (coordinator: PerformanceCoordinator, engine: AudioEngine, song: PerformanceSong, counts: Counts) {
        let channels = [
            ChannelConfiguration(effects: [.effect(TestLoader.missingSubType), .effect(kAudioUnitSubType_Delay)]),
            ChannelConfiguration()
        ]
        let song = PerformanceSong(
            name: "Next",
            rootNote: 7,
            bpm: 93,
            channelStates: [
                ChannelPresetState(channelId: channels[0].id, volume: 0.25, muted: true, effectBypasses: [false, true]),
                ChannelPresetState(channelId: channels[1].id, volume: 0.75)
            ],
            triggerNote: 60
        )
        let opener = PerformanceSong(name: "Opener", rootNote: 2)
        SessionStore.shared.currentSession = Session(
            channels: channels,
            masterVolume: 0.6,
            songs: [opener, song],
            activeSongId: activeAtLaunch ? song.id : opener.id
        )

        let engine = makeEngine()
        let coordinator = PerformanceCoordinator(audioEngine: engine)
        let counts = Counts()
        coordinator.save = { counts.saves += 1 }
        coordinator.broadcast = { _ in counts.broadcasts += 1 }
        if coordinator.isFreeModeEnabled { coordinator.toggleFreeMode() }

        coordinator.launchIfNeeded()
        await waitUntil { coordinator.isReady }
        return (coordinator, engine, song, counts)
    }
}

private extension ChannelConfiguration {
    var allPresets: [Data?] { [instrument?.presetData] + effects.map(\.presetData) }
}

// MARK: - Test Loader

/// Loads real Audio Units, but can delay, hold back or fail chosen ones.
/// An effect with no state to save.
private final class StatelessUnit: AUAudioUnit {
    private var inputs: AUAudioUnitBusArray!
    private var outputs: AUAudioUnitBusArray!

    override init(componentDescription: AudioComponentDescription, options: AudioComponentInstantiationOptions = []) throws {
        try super.init(componentDescription: componentDescription, options: options)
        let format = AVAudioFormat(standardFormatWithSampleRate: 48000, channels: 2)!
        inputs = AUAudioUnitBusArray(audioUnit: self, busType: .input, busses: [try AUAudioUnitBus(format: format)])
        outputs = AUAudioUnitBusArray(audioUnit: self, busType: .output, busses: [try AUAudioUnitBus(format: format)])
    }

    override var inputBusses: AUAudioUnitBusArray { inputs }
    override var outputBusses: AUAudioUnitBusArray { outputs }
    override var internalRenderBlock: AUInternalRenderBlock { { _, _, _, _, _, _, _ in noErr } }
    override var fullState: [String: Any]? { get { nil } set {} }
}

private final class TestLoader {
    static let missingSubType: UInt32 = 0x6E6F_7065  // 'nope'

    var delays: [UInt32: TimeInterval] = [:]
    var held: Set<UInt32> = []
    var failing: Set<UInt32> = []
    private var waiting: [() -> Void] = []

    var heldCount: Int { waiting.count }

    func load(_ description: AudioComponentDescription, completion: @escaping @Sendable (AVAudioUnit?, Error?) -> Void) {
        let subType = description.componentSubType
        if failing.contains(subType) {
            completion(nil, CocoaError(.featureUnsupported))
            return
        }
        let instantiate = {
            AVAudioUnit.instantiate(with: description, options: [], completionHandler: completion)
        }
        if held.contains(subType) {
            waiting.append(instantiate)
        } else if let delay = delays[subType] {
            DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: instantiate)
        } else {
            instantiate()
        }
    }

    func releaseHeld() {
        held = []
        waiting.forEach { $0() }
        waiting = []
    }
}

private extension PluginConfiguration {
    static var sampler: PluginConfiguration {
        PluginConfiguration(
            name: "Sampler",
            manufacturerName: "Apple",
            componentType: kAudioUnitType_MusicDevice,
            componentSubType: kAudioUnitSubType_Sampler,
            componentManufacturer: kAudioUnitManufacturer_Apple
        )
    }

    static func effect(_ subType: UInt32, presetData: Data? = nil, isBypassed: Bool = false) -> PluginConfiguration {
        PluginConfiguration(
            name: "Effect",
            manufacturerName: "Apple",
            componentType: kAudioUnitType_Effect,
            componentSubType: subType,
            componentManufacturer: kAudioUnitManufacturer_Apple,
            presetData: presetData,
            isBypassed: isBypassed
        )
    }
}
