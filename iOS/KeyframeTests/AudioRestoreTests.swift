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
        // Retrying an unavailable plugin must preserve its saved patch and bypass.
        await strip.retryPlugin(id: missing.id)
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

    func testInvalidationKeepsTheLastSavedSoundAndIgnoresStaleUnits() async throws {
        var channel = ChannelConfiguration(kind: .audioInput, effects: [
            .effect(kAudioUnitSubType_Delay, presetData: try await delayState(wetDryMix: 21), isBypassed: true),
            .effect(kAudioUnitSubType_Reverb2)
        ])
        let engine = makeEngine()
        defer { engine.stop() }
        await restore([channel], on: engine)
        let strip = try XCTUnwrap(engine.channelStrips.first)
        let old = try XCTUnwrap(strip.effectSlots.first?.audioUnit)
        let neighbor = try XCTUnwrap(strip.effectSlots.last?.audioUnit)
        let mix = try XCTUnwrap(old.auAudioUnit.parameterTree?.parameter(withAddress: AUParameterAddress(kDelayParam_WetDryMix)))
        mix.value = 47
        strip.captureState(into: &channel)
        let saved = channel.effects[0]
        mix.value = 66
        let lost = Notification.Name(kAudioComponentInstanceInvalidationNotification as String)
        NotificationCenter.default.post(name: lost, object: old.auAudioUnit)
        NotificationCenter.default.post(name: lost, object: old.auAudioUnit)
        await nextTurn()
        XCTAssertEqual(strip.failedSlots.map(\.id), [saved.id])
        XCTAssertTrue(strip.effects.first === neighbor)
        XCTAssertTrue(strip.hasCompleteAudioChain())
        XCTAssertFalse(graph.attachedNodes.contains(old))
        strip.captureState(into: &channel)
        XCTAssertEqual(channel.effects[0], saved)
        await strip.retryPlugin(id: saved.id)
        let replacement = try XCTUnwrap(strip.effectSlots.first?.audioUnit)
        XCTAssertFalse(replacement === old)
        XCTAssertTrue(replacement.auAudioUnit.shouldBypassEffect)
        XCTAssertEqual(try wetDryMix(of: replacement), 47, accuracy: 0.01)
        NotificationCenter.default.post(name: lost, object: old.auAudioUnit, userInfo: [
            "audioUnit": NSValue(pointer: UnsafeRawPointer(replacement.audioUnit))
        ])
        await nextTurn()
        XCTAssertTrue(strip.failedSlots.isEmpty)
        XCTAssertTrue(strip.effectSlots.first?.audioUnit === replacement)
        XCTAssertTrue(strip.effectSlots.last?.audioUnit === neighbor)
    }

    func testInstrumentInvalidationByPointerIsScopedToOneInstance() async throws {
        let engine = makeEngine()
        defer { engine.stop() }
        let channels = [ChannelConfiguration(instrument: .sampler), ChannelConfiguration(instrument: .sampler)]
        await restore(channels, on: engine)
        let first = engine.channelStrips[0], second = engine.channelStrips[1]
        let old = try XCTUnwrap(first.instrument)
        let neighbor = try XCTUnwrap(second.instrument)
        let lost = Notification.Name(kAudioComponentInstanceInvalidationNotification as String)
        NotificationCenter.default.post(name: lost, object: nil, userInfo: [
            "audioUnit": NSValue(pointer: UnsafeRawPointer(old.audioUnit))
        ])
        await nextTurn()
        XCTAssertNil(first.instrument)
        XCTAssertEqual(first.failedSlots.first?.id, channels[0].instrument?.id)
        XCTAssertTrue(second.instrument === neighbor)
        await first.retryPlugin(id: try XCTUnwrap(channels[0].instrument?.id))
        XCTAssertNotNil(first.instrument)
        XCTAssertTrue(first.hasCompleteAudioChain())
        XCTAssertTrue(second.instrument === neighbor)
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

    func testDeniedInputKeepsTheInstrumentPlayableAndTheMixIntact() async throws {
        try feedInput(0.5)
        let engine = makeEngine()
        let input = ChannelConfiguration(kind: .audioInput, volume: 0.75)
        let keys = ChannelConfiguration(instrument: .sampler, midiSourceName: nil)
        let midi = MIDIEngine(defaults: defaults, sessionStore: SessionStore(directory: directory))
        midi.setAudioEngine(engine)
        midi.updateSourceNames([1: "Stage keys"])
        engine.inputPermissionChanged(.denied)
        XCTAssertNil(engine.liveInputWarning, "Instrument-only shows need no microphone permission")
        await restore([input, keys], on: engine)
        engine.start()
        defer { engine.stop() }
        XCTAssertTrue(engine.isRunning)
        XCTAssertEqual(engine.liveInputWarning, .permission)
        XCTAssertEqual(input.inputNotice(audio: engine, midi: midi), .micDenied)
        XCTAssertNil(keys.inputNotice(audio: engine, midi: midi))

        let blocked = try render(cycles: 8).peak
        XCTAssertLessThan(blocked, 0.0001)
        midi.receive([.init(status: 0x90, data1: 60, data2: 110)], from: 1)
        let played = try render(cycles: 12).peak
        XCTAssertGreaterThan(played, 0.01)
        midi.panicAllNotesOff()
        _ = try render(cycles: 80)
        XCTAssertLessThan(try render(cycles: 4).peak, 0.0001)

        engine.inputPermissionChanged(.granted)
        XCTAssertNil(engine.liveInputWarning)
        let active = try render(cycles: 8).peak
        XCTAssertGreaterThan(active, 0.1)
        engine.inputPermissionChanged(.denied)
        _ = try render(cycles: 8)
        let deniedAgain = try render(cycles: 4).peak
        XCTAssertLessThan(deniedAgain, 0.0001)
        let strip = try XCTUnwrap(engine.channel(id: input.id))
        XCTAssertEqual(strip.volume, 0.75)
        XCTAssertFalse(strip.isMuted)
        XCTAssertTrue(engine.isRunning)
        print("Input permission. Blocked \(blocked), sampler \(played), input \(active), blocked again \(deniedAgain)")
    }

    func testPermissionResponseAfterAnInputIsRemoved() async throws {
        try feedInput(0.5)
        let engine = makeEngine()
        engine.inputPermissionChanged(.undetermined)
        engine.start()
        XCTAssertNotNil(engine.addChannel(kind: .audioInput))
        XCTAssertEqual(engine.liveInputWarning, .pending)
        XCTAssertLessThan(try render(cycles: 8).peak, 0.0001)
        engine.removeChannel(at: 0)
        engine.stop()
        engine.inputPermissionChanged(.granted)
        XCTAssertNil(engine.liveInputWarning)
        XCTAssertTrue(engine.channelStrips.isEmpty)
        XCTAssertFalse(engine.shouldBePlaying)
        XCTAssertFalse(engine.isRunning)
        engine.start()
        defer { engine.stop() }
        XCTAssertLessThan(try render(cycles: 4).peak, 0.0001)
    }

    func testGuitarInputJackFeedsBothSidesAndKeepsTheOtherSourceOut() async throws {
        let signal = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 4_096))
        signal.floatChannelData![0].update(repeating: 0.12, count: 4_096)
        signal.floatChannelData![1].update(repeating: 0.38, count: 4_096)
        XCTAssertTrue(graph.inputNode.setManualRenderingInputPCMFormat(format) { frames in
            signal.frameLength = frames
            return UnsafePointer(signal.audioBufferList)
        })
        let engine = makeEngine()
        defer { engine.stop() }
        let guitar = ChannelConfiguration(kind: .audioInput, name: "Acoustic")
        await restore([guitar], on: engine)
        let strip = try XCTUnwrap(engine.channel(id: guitar.id))
        let first = AudioInputJack(portID: "manual", number: 1)
        let second = AudioInputJack(portID: "manual", number: 2)
        func check(_ left: Float, _ right: Float, line: UInt = #line) throws {
            _ = try render(cycles: 12)
            let heard = try render(cycles: 3)
            XCTAssertEqual(heard.left, left, accuracy: 0.001, line: line)
            XCTAssertEqual(heard.right, right, accuracy: 0.001, line: line)
        }
        engine.start()
        XCTAssertFalse(engine.selectInputJack(first, on: strip))
        try check(0.12, 0.38)
        engine.stop()
        XCTAssertFalse(engine.selectInputJack(.init(portID: "wrong", number: 2), on: strip))
        XCTAssertFalse(engine.selectInputJack(.init(portID: "manual", number: 3), on: strip))
        XCTAssertTrue(engine.selectInputJack(second, on: strip))
        engine.start()
        try check(0.38, 0.38)
        XCTAssertFalse(engine.selectInputJack(nil, on: strip))
        engine.stop()
        XCTAssertTrue(engine.selectInputJack(first, on: strip))
        engine.start()
        try check(0.12, 0.12)
        engine.updateInputPort(.init(id: "fallback", name: "Other mic", channelCount: 2))
        try check(0, 0)
        XCTAssertEqual(engine.liveInputWarning, .jack)
        XCTAssertFalse(strip.isMuted)
        engine.stop()
        engine.start()
        XCTAssertNil(engine.liveInputWarning)
        try check(0.12, 0.12)
        engine.stop()
        XCTAssertTrue(engine.selectInputJack(nil, on: strip))
        engine.start()
        try check(0.12, 0.38)
    }

    func testSeparateJacksSurviveSessionRestoreAndMissingInputsStaySilent() async throws {
        let layout = try XCTUnwrap(AVAudioChannelLayout(layoutTag: kAudioChannelLayoutTag_DiscreteInOrder | 4))
        let input = AVAudioFormat(standardFormatWithSampleRate: 48_000, channelLayout: layout)
        let signal = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: input, frameCapacity: 4_096))
        for channel in 0..<4 {
            signal.floatChannelData![channel].update(repeating: Float(channel + 1) * 0.1, count: 4_096)
        }
        XCTAssertTrue(graph.inputNode.setManualRenderingInputPCMFormat(input) { frames in
            signal.frameLength = frames
            return UnsafePointer(signal.audioBufferList)
        })
        let engine = makeEngine()
        defer { engine.stop() }
        let configs = [1, 3, 8].map { number in
            ChannelConfiguration(kind: .audioInput, inputJack: AudioInputJack(portID: "manual", number: number))
        }
        let saved = try JSONEncoder().encode(configs)
        let reopened = try JSONDecoder().decode([ChannelConfiguration].self, from: saved)
        XCTAssertEqual(reopened, configs)
        await restore(reopened, on: engine)
        engine.start()
        let stale = engine.channelStrips[0]
        XCTAssertTrue(engine.channelStrips[2].jackUnavailable)
        XCTAssertEqual(engine.liveInputWarning, .jack)
        _ = try render(cycles: 12)
        XCTAssertEqual(try render(cycles: 2).peak, 0.4, accuracy: 0.001)
        engine.removeChannel(at: 0)
        _ = try render(cycles: 12)
        XCTAssertEqual(try render(cycles: 2).peak, 0.3, accuracy: 0.001)
        engine.channelStrips[0].isMuted = true
        _ = try render(cycles: 12)
        XCTAssertLessThan(try render(cycles: 2).peak, 0.0001)
        engine.stop()
        await restore([configs[2]], on: engine)
        XCTAssertFalse(engine.selectInputJack(nil, on: stale))
        engine.start()
        XCTAssertTrue(engine.isRunning)
        XCTAssertLessThan(try render(cycles: 12).peak, 0.0001)
    }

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

    // MARK: - Instrument output

    func testSamplerRespondsToRoutingSustainAndPanic() async throws {
        let engine = makeEngine()
        let channel = ChannelConfiguration(instrument: .sampler, midiSourceName: "Stage keys")
        await restore([channel], on: engine)
        let midi = MIDIEngine(defaults: defaults, sessionStore: SessionStore(directory: directory))
        midi.setAudioEngine(engine)
        midi.updateSourceNames([1: "Stage keys", 2: "Other keyboard"])
        engine.start()
        defer { engine.stop() }

        // Route into the Apple sampler, not the TestOutput byte recorder.
        func send(_ status: UInt8, _ note: UInt8, _ velocity: UInt8, from source: MIDIEndpointRef = 1) {
            midi.receive([.init(status: status, data1: note, data2: velocity)], from: source)
        }
        send(0x90, 60, 110, from: 2)
        XCTAssertLessThan(try render(cycles: 12).peak, 0.0001)
        send(0x80, 60, 0, from: 2)

        send(0x90, 60, 110)
        let attack = try render(cycles: 12).peak
        XCTAssertGreaterThan(attack, 0.001)
        send(0xB0, 64, 127)
        send(0x80, 60, 0)
        _ = try render(cycles: 48)
        let sustained = try render(cycles: 4).peak
        XCTAssertGreaterThan(sustained, 0.001)

        midi.panicAllNotesOff()
        _ = try render(cycles: 80)
        let quiet = try render(cycles: 4).peak
        XCTAssertLessThan(quiet, 0.0001)
        XCTAssertFalse(midi.hasActiveNoteState)
        send(0x90, 64, 110)
        let next = try render(cycles: 12).peak
        XCTAssertGreaterThan(next, 0.001)
        send(0x80, 64, 0)
        _ = try render(cycles: 80)
        XCTAssertLessThan(try render(cycles: 4).peak, 0.0001, "Panic must release sustain for later notes")
        print("Sampler output. Attack \(attack), sustained \(sustained), after Panic \(quiet), next \(next)")
    }

    func testSamplerFiltersThePlayedKeyBeforeTransposingToTheSoundingKey() async throws {
        let engine = makeEngine()
        await restore([ChannelConfiguration(instrument: .sampler, midiSourceName: nil)], on: engine)
        let midi = MIDIEngine(defaults: defaults, sessionStore: SessionStore(directory: directory))
        midi.setAudioEngine(engine)
        midi.isScaleFilterEnabled = true
        midi.applySongSettings(Song(name: "Verse", rootNote: 7, scaleType: .minor, filterMode: .block,
                                    transposeEnabled: true, transposeBaseNote: 2, preset: .empty))
        engine.start()
        defer { engine.stop() }

        // E-flat belongs to the sounding G minor scale but is outside the
        // keyboard's D minor scale, so it must be blocked before transposition.
        midi.receive([.init(status: 0x90, data1: 63, data2: 110)], from: nil)
        XCTAssertLessThan(try render(cycles: 12).peak, 0.0001)
        midi.receive([.init(status: 0x80, data1: 63, data2: 0),
                      .init(status: 0x90, data1: 62, data2: 110)], from: nil)

        // The system sampler's initial patch is a sine. Count full cycles
        // in half a second of rendered output after the attack.
        _ = try render(cycles: 8)
        let portion = try render(cycles: 48)
        let hz = Double(portion.risingCrossings) * format.sampleRate / (48 * 512)
        XCTAssertGreaterThan(portion.peak, 0.001)
        XCTAssertEqual(hz, 392, accuracy: 2.1, "Playing D4 in the displayed key should sound G4")
        print("D4 played in D minor, G minor selected. Output \(hz) Hz")
        midi.receive([.init(status: 0x80, data1: 62, data2: 0)], from: nil)
    }

    /// One key through two songs. The old note-off must still reach the original
    /// pitch, and Panic must release the pedal before the next attack.
    func testHeldKeyAcrossTransposeAndPanic() async throws {
        let engine = makeEngine()
        await restore([ChannelConfiguration(instrument: .sampler, midiSourceName: nil)], on: engine)
        let midi = MIDIEngine(defaults: defaults, sessionStore: SessionStore(directory: directory))
        midi.setAudioEngine(engine)
        let intro = Song(name: "Intro", rootNote: 2, scaleType: .minor, filterMode: .off,
                         transposeEnabled: false, transposeBaseNote: 2, preset: .empty)
        let chorus = Song(name: "Chorus", rootNote: 7, scaleType: .minor, filterMode: .off,
                          transposeEnabled: true, transposeBaseNote: 2, preset: .empty)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let url = directory.appending(path: "Keyframe-sound-check.wav")
        let pcm = try XCTUnwrap(AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: format.sampleRate,
                                               channels: format.channelCount, interleaved: true))
        let output = try AVAudioFile(forWriting: url, settings: pcm.settings)
        func playD() throws {
            midi.receive([.init(status: 0x90, data1: 62, data2: 88)], from: nil)
            _ = try render(cycles: 8, to: output)
        }
        func releaseD() {
            midi.receive([.init(status: 0x80, data1: 62, data2: 0)], from: nil)
        }
        func pitch() throws -> Double {
            let result = try render(cycles: 48, to: output)
            XCTAssertGreaterThan(result.peak, 0.001)
            return Double(result.risingCrossings) * format.sampleRate / (48 * 512)
        }
        func checkRelease() throws {
            _ = try render(cycles: 68, to: output)
            XCTAssertLessThan(try render(cycles: 4, to: output).peak, 0.0001)
            XCTAssertFalse(midi.hasActiveNoteState)
        }

        engine.start()
        defer { engine.stop() }
        _ = try render(cycles: 12, to: output)
        midi.applySongSettings(intro)
        try playD()
        let before = try pitch()
        midi.applySongSettings(chorus)
        let held = try pitch()
        releaseD()
        try checkRelease()

        try playD()
        midi.receive([.init(status: 0xB0, data1: 64, data2: 127)], from: nil)
        releaseD()
        let sustained = try pitch()
        midi.panicAllNotesOff()
        try checkRelease()

        midi.applySongSettings(intro)
        try playD()
        let after = try pitch()
        releaseD()
        try checkRelease()
        output.close()

        XCTAssertEqual(before, 293.66, accuracy: 2.1)
        XCTAssertEqual(held, 293.66, accuracy: 2.1)
        XCTAssertEqual(sustained, 392, accuracy: 2.1)
        XCTAssertEqual(after, 293.66, accuracy: 2.1)
        print("Held key. First \(before) Hz, held \(held) Hz, sustained \(sustained) Hz, replay \(after) Hz")
        let sound = XCTAttachment(contentsOfFile: url)
        sound.name = url.lastPathComponent
        sound.lifetime = .keepAlways
        add(sound)
    }

    func testChordPadCanPlayWithDirectKeyboardInputOff() async throws {
        let engine = makeEngine()
        let strip = ChannelConfiguration(instrument: .sampler, isChordPadTarget: true, isSingleNoteTarget: true)
        XCTAssertEqual(strip.midiSourceName, "__none__")
        await restore([strip], on: engine)
        let midi = MIDIEngine(defaults: defaults, sessionStore: SessionStore(directory: directory))
        midi.setAudioEngine(engine)
        midi.updateSourceNames([1: "Pads", 2: "Keyboard"])
        midi.chordPadSourceName = "Pads"
        midi.chordZoneChannel = 10
        midi.singleNoteZoneChannel = 1
        midi.chordPadPerformanceMode = .hit
        midi.chordMapping.secondaryZoneEnabled = true
        midi.chordMapping.secondaryButtonMap = [70: 1]
        engine.start()
        defer { engine.stop() }

        // Matching the note number alone should never be enough.
        midi.receive([.init(status: 0x99, data1: 36, data2: 85)], from: 2)
        midi.receive([.init(status: 0x90, data1: 36, data2: 85)], from: 1)
        let direct = try render(cycles: 8).peak
        XCTAssertLessThan(direct, 0.0001)
        midi.receive([.init(status: 0x89, data1: 36, data2: 0)], from: 2)
        midi.receive([.init(status: 0x80, data1: 36, data2: 0)], from: 1)
        XCTAssertFalse(midi.hasActiveNoteState)

        midi.receive([.init(status: 0x99, data1: 36, data2: 85)], from: 1)
        let triad = try render(cycles: 12).peak
        XCTAssertGreaterThan(triad, 0.01)
        midi.receive([.init(status: 0x90, data1: 70, data2: 85), .init(status: 0x89, data1: 36, data2: 0)], from: 1)
        _ = try render(cycles: 72)
        let held = try render(cycles: 8).peak
        XCTAssertGreaterThan(held, 0.01, "The secondary pad still holds the root of the chord")
        midi.receive([.init(status: 0x80, data1: 70, data2: 0)], from: 1)
        _ = try render(cycles: 72)
        let released = try render(cycles: 8).peak
        XCTAssertLessThan(released, 0.0001)
        XCTAssertFalse(midi.hasActiveNoteState)
        print("ChordPad. Direct keyboard \(direct), chord \(triad), single note \(held), released \(released)")
    }

    func testLearnedDelayPedalChangesTheAudioAfterRelaunch() async throws {
        try feedInput(0.5)
        let engine = makeEngine()
        let delay = try oneSecondDelay()
        let channel = ChannelConfiguration(kind: .audioInput, effects: [delay])
        let first = SessionStore(directory: directory)
        first.currentSession = Session(channels: [channel])
        let learn = MIDIEngine(defaults: defaults, sessionStore: first)
        learn.updateSourceNames([1: "Pedal"])
        var learned: ControlMIDIInput?
        learn.startControlBindingLearn { learned = $0 }
        learn.receive([.init(status: 0xB2, data1: 11, data2: 95)], from: 1)
        let input = try XCTUnwrap(learned)
        XCTAssertEqual(input, ControlMIDIInput(messageType: .controlChange, number: 11, channel: 3, sourceName: "Pedal"))
        let address = AUParameterAddress(kDelayParam_WetDryMix)
        let action = ControlAction(kind: .pluginParameter, channelId: channel.id, pluginId: delay.id,
                                   parameterAddress: address, displayName: "Mix")
        first.upsertControlBinding(ControlBinding(name: "Delay · Mix", input: input, behavior: .continuous, actions: [action]))
        first.flushPendingSave()

        // A reconnect may assign the pedal a different endpoint. Both the
        // source name and the MIDI channel still have to match.
        let reopened = SessionStore(directory: directory)
        await restore(reopened.currentSession.channels, on: engine)
        let unit = try XCTUnwrap(engine.channelStrips.first?.effects.first)
        let midi = MIDIEngine(defaults: defaults, sessionStore: reopened)
        midi.setAudioEngine(engine)
        midi.updateSourceNames([1: "Other pedal", 2: "Pedal"])
        engine.start()
        defer { engine.stop() }
        func peak() throws -> Float {
            _ = try render(cycles: 6)
            return try render(cycles: 2).peak
        }

        midi.receive([.init(status: 0xB2, data1: 11, data2: 0)], from: 1)
        midi.receive([.init(status: 0xB1, data1: 11, data2: 0)], from: 2)
        XCTAssertEqual(try wetDryMix(of: unit), 100, accuracy: 0.01)
        let ignored = try peak()
        midi.receive([.init(status: 0xB2, data1: 11, data2: 0)], from: 2)
        let dry = try peak()
        midi.receive([.init(status: 0xB2, data1: 11, data2: 64)], from: 2)
        let middle = try peak()
        XCTAssertEqual(try wetDryMix(of: unit), 6400.0 / 127, accuracy: 0.1)
        midi.receive([.init(status: 0xB2, data1: 11, data2: 127)], from: 2)
        let wet = try peak()
        XCTAssertLessThan(ignored, 0.001)
        XCTAssertGreaterThan(dry, 0.1)
        XCTAssertTrue(middle > 0.01 && middle < dry)
        XCTAssertLessThan(wet, 0.001)
        print("Learned delay after relaunch. Wrong pedal or channel \(ignored), dry \(dry), value 64 \(middle), wet \(wet)")
    }

    private func oneSecondDelay() throws -> PluginConfiguration {
        let delay = AVAudioUnitDelay()
        delay.wetDryMix = 100
        delay.delayTime = 1
        delay.feedback = 0
        let data = try PropertyListSerialization.data(fromPropertyList: XCTUnwrap(delay.auAudioUnit.fullState),
                                                      format: .binary, options: 0)
        return .effect(kAudioUnitSubType_Delay, presetData: data)
    }

    func testPresetBypassChangesTheRenderedDelay() async throws {
        try feedInput(0.5)
        let engine = makeEngine()
        let channel = try ChannelConfiguration(kind: .audioInput, effects: [oneSecondDelay()])
        await restore([channel], on: engine)
        engine.start()
        defer { engine.stop() }

        // The wet signal is one second away. Bypass and re-enable well before that.
        func settledPeak() throws -> Float {
            _ = try render(cycles: 8)
            return try render(cycles: 4).peak
        }
        let wet = try settledPeak()
        engine.applyChannelStates([ChannelPresetState(channelId: channel.id, effectBypasses: [true])])
        let dry = try settledPeak()
        engine.applyChannelStates([ChannelPresetState(channelId: channel.id, effectBypasses: [false])])
        let wetAgain = try settledPeak()
        XCTAssertLessThan(wet, 0.001)
        XCTAssertGreaterThan(dry, 0.1)
        XCTAssertLessThan(wetAgain, 0.001)
        print("One-second delay. Wet \(wet), bypassed \(dry), restored \(wetAgain)")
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

    /// Recall the same set repeatedly through the pad, MIDI and remote
    /// callbacks. Every change happens during a held note on four samplers.
    func testHeldNotesAcrossAFullSetOfMixedRecalls() async throws {
        let engine = makeEngine()
        let store = SessionStore(directory: directory)
        let layers = (1...4).map {
            ChannelConfiguration(name: "Layer \($0)", instrument: .sampler, midiSourceName: nil)
        }
        let pads = (0..<12).map { index in
            let mix = layers.enumerated().map { offset, layer in
                ChannelPresetState(channelId: layer.id, volume: 0.75, muted: offset != index % layers.count)
            }
            return PerformanceSong(name: "Section \(index + 1)", rootNote: index, filterMode: .off,
                                   transposeEnabled: true, transposeBaseNote: 0, channelStates: mix,
                                   triggerChannel: 3, triggerNote: 36 + index)
        }
        store.currentSession = Session(channels: layers, songs: pads, activeSongId: pads[0].id)
        let player = PerformanceCoordinator(audioEngine: engine, sessionStore: store)
        let midi = MIDIEngine.shared
        var recalls = 0
        player.save = { recalls += 1 }
        player.broadcast = { _ in }
        player.launchIfNeeded()
        await waitUntil { player.isReady }
        defer { midi.panicAllNotesOff(); engine.stop() }

        // Each pass renders one second on average. Keep the hour-long run
        // opt-in so the normal unit suite stays suitable for every edit.
        #if KEYFRAME_LONG_REHEARSAL
        let changes = 3_600
        #else
        let changes = 96
        #endif
        let start = graph.manualRenderingSampleTime
        var quietestAttack: Float = 1
        var loudestRelease: Float = 0
        var pedalReleases = 0
        var panics = 0
        for turn in 1...changes {
            let index = turn % pads.count
            let pad = pads[index]
            midi.receive([.init(status: 0x90, data1: 60, data2: 85)], from: nil)
            quietestAttack = min(quietestAttack, try render(cycles: 12).peak)
            let sustain = turn.isMultiple(of: 4)
            if sustain { midi.receive([.init(status: 0xB0, data1: 64, data2: 127)], from: nil) }
            // Rotate the source so every preset is tested from all three controls.
            switch (turn + (turn - 1) / pads.count) % 3 {
            case 0:
                player.activateSong(pad)
            case 1:
                midi.receive([.init(status: 0x92, data1: UInt8(36 + index), data2: 100),
                              .init(status: 0x82, data1: UInt8(36 + index), data2: 0)], from: nil)
            default:
                KeyframeRemoteHost.shared.onPresetSelected?(index)
            }
            XCTAssertEqual(store.currentSession.activeSongId, pad.id)
            XCTAssertEqual(player.lastRecalledSong?.id, pad.id)
            XCTAssertEqual(store.currentSession.channels.map(\.isMuted), pad.channelStates.compactMap(\.muted))
            _ = try render(cycles: 4)
            midi.receive([.init(status: 0x80, data1: 60, data2: 0)], from: nil)
            XCTAssertFalse(midi.hasActiveNoteState)
            _ = try render(cycles: 2)
            if turn.isMultiple(of: 8) {
                midi.panicAllNotesOff()
                panics += 1
            } else if sustain {
                midi.receive([.init(status: 0xB0, data1: 64, data2: 0)], from: nil)
                pedalReleases += 1
            }
            // 375 blocks of 512 frames are exactly four seconds at 48 kHz.
            let blocks = turn.isMultiple(of: 4) ? 93 : 94
            _ = try render(cycles: blocks - (12 + 4 + 2 + 4))
            loudestRelease = max(loudestRelease, try render(cycles: 4).peak)
            if turn.isMultiple(of: pads.count) { await Task.yield() }
        }
        let frames = graph.manualRenderingSampleTime - start
        XCTAssertEqual(frames, AVAudioFramePosition(changes * 48_000))
        XCTAssertEqual(panics, changes / 8)
        XCTAssertEqual(pedalReleases, changes / 8)
        print("Rehearsal rendered \(frames) frames with \(pedalReleases) pedal releases and \(panics) Panic actions.")
        XCTAssertEqual(recalls, changes)
        XCTAssertGreaterThan(quietestAttack, 0.01)
        XCTAssertLessThan(loudestRelease, 0.0001)
        print("Four samplers. \(recalls) recalls, quietest attack \(quietestAttack), loudest gap \(loudestRelease)")
    }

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

    func testAudioFormatReportsTheNegotiatedBufferAndRejectsUnavailableFormats() throws {
        for (rate, frames) in [(44_100.0, 128), (48_000, 256), (96_000, 512)] {
            let duration = Double(frames) / rate
            let io = try XCTUnwrap(AudioIOFormat(sampleRate: rate, bufferDuration: duration))
            XCTAssertEqual(io.frames, frames)
            XCTAssertEqual(io.sampleRate, rate)
            XCTAssertEqual(io.bufferDuration, duration)
        }
        for invalid: Double in [0, -1, .nan, .infinity] {
            XCTAssertNil(AudioIOFormat(sampleRate: invalid, bufferDuration: 0.01))
            XCTAssertNil(AudioIOFormat(sampleRate: 48_000, bufferDuration: invalid))
        }
    }

    func testShortBufferOnlyChangesWhenStoppedAndStaysOnThisDevice() async throws {
        let engine = AudioEngine(engine: graph, usesAudioSession: false, bufferDefaults: defaults)
        XCTAssertEqual(engine.inputBuffer, .standard)
        XCTAssertEqual(engine.inputBuffer.duration(allowsInput: true), 0.010)
        try feedInput(0.5)
        await restore([ChannelConfiguration(kind: .audioInput)], on: engine)
        engine.start()
        defer { engine.stop() }
        XCTAssertFalse(engine.canChangeInputSetup)
        engine.setInputBuffer(.short)
        XCTAssertEqual(engine.inputBuffer, .standard)
        XCTAssertNil(defaults.object(forKey: InputBuffer.preferenceKey))
        XCTAssertGreaterThan(try render(cycles: 24).peak, 0.01)
        engine.stop()
        XCTAssertTrue(engine.canChangeInputSetup)
        engine.setInputBuffer(.short)
        XCTAssertFalse(engine.isRunning)
        XCTAssertEqual(engine.inputBuffer.duration(allowsInput: false), 0.010)
        XCTAssertEqual(engine.inputBuffer.duration(allowsInput: true), 0.005)
        engine.start()
        XCTAssertGreaterThan(try render(cycles: 24).peak, 0.01)
        let reopened = AudioEngine(usesAudioSession: false, bufferDefaults: defaults)
        XCTAssertEqual(reopened.inputBuffer, .short)
        XCTAssertEqual(AudioEngine(usesAudioSession: false).inputBuffer, .standard)
        defaults.set(-5, forKey: InputBuffer.preferenceKey)
        XCTAssertEqual(AudioEngine(usesAudioSession: false, bufferDefaults: defaults).inputBuffer, .standard)
    }

    func testHidingMetersDoesNotTouchLiveAudioOrRecallTheMix() async throws {
        try feedInput(0.5)
        let engine = makeEngine()
        await restore([ChannelConfiguration(kind: .audioInput, volume: 0.74)], on: engine)
        engine.setMeterVisibility(levels: true, status: true)
        engine.start()
        defer { engine.stop() }
        let strip = try XCTUnwrap(engine.channelStrips.first)
        // Let the system mixer's initial gain ramp settle before measuring the baseline.
        _ = try render(cycles: 8)
        let initial = try render(cycles: 24).peak
        XCTAssertGreaterThan(initial, 0.01)
        XCTAssertTrue(engine.isMetering)
        for (levels, status) in [(false, true), (false, false), (true, true)] {
            engine.setMeterVisibility(levels: levels, status: status)
            XCTAssertEqual(engine.isMetering, levels)
            XCTAssertTrue(engine.isRunning)
            XCTAssertTrue(engine.channelStrips.first === strip)
            XCTAssertEqual(strip.volume, 0.74)
            let after = try render(cycles: 24)
            XCTAssertEqual(after.peak, initial, accuracy: 0.001)
            XCTAssertLessThan(after.largestStep, 0.001)
        }
        XCTAssertNil(engine.ioFormat, "An offline graph must not display the host's hardware format")
        engine.stop()
        XCTAssertFalse(engine.isMetering)
    }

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
        var risingCrossings = 0
        var peak: Float { max(left, right) }
    }

    /// Peaks over the rendered audio, and the biggest jump between neighbouring samples.
    private func render(cycles: Int, to output: AVAudioFile? = nil) throws -> Rendered {
        var result = Rendered()
        var previous: Float?
        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 512)!
        for _ in 0..<cycles {
            XCTAssertEqual(try graph.renderOffline(512, to: buffer), .success)
            try output?.write(from: buffer)
            for frame in 0..<Int(buffer.frameLength) {
                let left = buffer.floatChannelData![0][frame]
                result.left = max(result.left, abs(left))
                result.right = max(result.right, abs(buffer.floatChannelData![1][frame]))
                if let previous {
                    result.largestStep = max(result.largestStep, abs(left - previous))
                    if previous < 0 && left >= 0 { result.risingCrossings += 1 }
                }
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
