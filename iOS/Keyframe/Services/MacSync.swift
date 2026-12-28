import AVFoundation
import CryptoKit
import KeyframeKit
import UIKit

/// Gets setlists from Macs, over iCloud and nearby, and tells them what this iPad has.
/// Nothing here may interrupt a performance, so problems are only shown in the settings.
@Observable
@MainActor
final class MacSync {

    static let shared = MacSync(store: .shared)

    struct PairingOffer: Equatable {
        let code: String
        let expires: Date
        /// The code before it was tried and was wrong.
        var isReplacement = false
    }

    let receiver: SetlistReceiver
    let sounds: SoundLibrary
    /// Nil until it is known.
    private(set) var isCloudOn: Bool?
    private(set) var pairedMacs: [Pairing] = []
    private(set) var offer: PairingOffer?
    private(set) var problem: String?

    @ObservationIgnored private let store: SessionStore
    @ObservationIgnored private let deviceID: UUID
    @ObservationIgnored private let pairings: PairingStore
    @ObservationIgnored private var host: NearbyHost!
    @ObservationIgnored private var isRunning = false
    @ObservationIgnored private var pluginScan: Task<[DeviceInventory.Plugin], Never>?
    @ObservationIgnored private var lastRefresh = Date.distantPast
    @ObservationIgnored private var isRefreshing = false
    /// Its own queue, because reading waits for downloads.
    @ObservationIgnored private let cloudQueue = DispatchQueue(label: "com.keyframe.icloud", qos: .utility)

    private init(store: SessionStore) {
        self.store = store
        var base = URL.applicationSupportDirectory
        #if DEBUG && targetEnvironment(simulator)
        if Walkthrough.enabled {
            base = Walkthrough.directory
            isCloudOn = false
        }
        #endif
        let directory = base.appending(path: "MacSync", directoryHint: .isDirectory)
        receiver = SetlistReceiver(directory: directory, store: store)
        pairings = PairingStore(file: directory.appending(path: "Pairings.json"))

        let key = "macSyncDeviceID"
        deviceID = KeyframeApp.preferences.string(forKey: key).flatMap(UUID.init) ?? UUID()
        KeyframeApp.preferences.set(deviceID.uuidString, forKey: key)
        sounds = SoundLibrary(directory: directory.appending(path: "Sounds"), device: deviceID)

        host = NearbyHost(deviceID: deviceID, deviceName: UIDevice.current.name, pairings: pairings) { [weak self] package in
            guard let self else { throw CancellationError() }
            return try await self.receiveNearby(package)
        }
        host.onReportRequested = { [weak self] in
            guard let self else { throw CancellationError() }
            return await self.inventory()
        }
        host.onSoundRequested = { [weak self] request in
            guard let self else { throw CancellationError() }
            let cloud = request.clip != nil ? await self.cloudFolder() : nil
            return try await self.sounds.nearbySound(request, installed: self.installedPlugins(), cloud: cloud)
        }
        host.onProbeRequested = { [weak self] request in
            guard let self else { throw CancellationError() }
            return try await self.sounds.soundCheck(request, installed: { await self.installedPlugins() },
                                                    channels: self.store.currentSession.channels) {
                self.isRunning && !AudioEngine.shared.isRunning && !AudioEngine.shared.isRestoringPlugins
            }
        }
        host.onPairingEnded = { [weak self] _ in
            self?.offer = nil
            self?.loadPairings()
        }
        host.onNewCode = { [weak self] code in
            guard let self, let offer = self.offer else { return }
            self.offer = PairingOffer(code: code.text, expires: offer.expires, isReplacement: true)
        }
        host.onProblem = { [weak self] in self?.problem = "Nearby: \($0)" }
        #if DEBUG && targetEnvironment(simulator)
        if Walkthrough.scenario == "paired" {
            do { try Walkthrough.pairedComputers(in: directory) }
            catch { problem = error.localizedDescription }
        }
        #endif
        loadPairings()

        #if DEBUG && targetEnvironment(simulator)
        let receive = { [weak self] in
            guard let self else { return }
            Task {
                do { try await Walkthrough.receiveSetlist(in: self.receiver) }
                catch { self.problem = error.localizedDescription }
            }
        }
        if Walkthrough.scenario == "delivery" { Walkthrough.onSignal("deliver", action: receive) }
        if Walkthrough.scenario == "sync" { receive() }
        if Walkthrough.scenario == "mac-show" {
            Task {
                do {
                    try Walkthrough.stageMacPackage()
                    await syncWithCloud()
                } catch { self.problem = error.localizedDescription }
            }
        }
        #endif
        NotificationCenter.default.addObserver(
            forName: AVAudioUnitComponentManager.registrationsChangedNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.pluginScan = nil }
        }
    }

    // MARK: - Running

    /// Called whenever the app becomes active.
    func start() {
        if !isRunning {
            isRunning = true
            host.start()
        }
        refresh()
    }

    func stop() {
        isRunning = false
        sounds.allowChecks(false)
        host.stop()
        offer = nil
    }

    /// Syncs with iCloud, unless that was just done.
    func refresh() {
        #if DEBUG && targetEnvironment(simulator)
        if Walkthrough.enabled { return }
        #endif
        guard !isRefreshing, abs(lastRefresh.timeIntervalSinceNow) > 20 else { return }
        isRefreshing = true
        Task {
            await syncWithCloud()
            lastRefresh = Date()
            isRefreshing = false
        }
    }

    // MARK: - Pairing

    func beginPairing() {
        let seconds = 300.0
        offer = PairingOffer(code: host.beginPairing(for: seconds).text, expires: Date(timeIntervalSinceNow: seconds))
    }

    func cancelPairing() {
        host.cancelPairing()
    }

    func forget(_ mac: Pairing) {
        do {
            try host.forget(mac.deviceID)
        } catch {
            problem = error.localizedDescription
        }
        loadPairings()
    }

    private func loadPairings() {
        do {
            pairedMacs = try pairings.all()
        } catch {
            problem = "The paired Macs could not be read: \(error.localizedDescription)"
        }
    }

    // MARK: - Exchange

    private func receiveNearby(_ package: SetlistPackage) async throws -> DeviceInventory {
        do {
            try await receiver.receive(package, over: .nearby, plugins: installedPlugins)
            problem = nil
        } catch {
            // The Mac shows it too
            problem = error.localizedDescription
            throw error
        }
        Task {
            if let cloud = await cloudFolder() { try? await publish(to: cloud) }
        }
        return await inventory()
    }

    private func syncWithCloud() async {
        let cloud = await cloudFolder()
        isCloudOn = cloud != nil
        guard let cloud else { return }

        var problems: [String] = []
        do {
            let contents = try await cloudQueue.run { try cloud.packages() }
            problems = contents.problems
            for package in contents.items {
                do {
                    try await receiver.receive(package, over: .cloud, plugins: installedPlugins)
                } catch {
                    problems.append(error.localizedDescription)
                }
            }
            try await publish(to: cloud)
        } catch {
            problems.append(error.localizedDescription)
        }
        problem = problems.isEmpty ? nil : "iCloud: " + problems.joined(separator: "\n")
    }

    func cloudFolder() async -> CloudFolder? {
        #if DEBUG && targetEnvironment(simulator)
        if Walkthrough.enabled {
            return Walkthrough.scenario == "mac-show" ? CloudFolder(directory: Walkthrough.exchange) : nil
        }
        #endif
        return try? await cloudQueue.run {
            FileManager.default.url(forUbiquityContainerIdentifier: "iCloud.com.keyframe.mki")
                .map { CloudFolder(directory: $0.appending(path: "Documents", directoryHint: .isDirectory)) }
        }
    }

    func publish(to cloud: CloudFolder) async throws {
        let inventory = await inventory()
        try await cloudQueue.run { try cloud.publish(inventory) }
        try await sounds.publishDetails(inventory, to: cloud)
    }

    // MARK: - Inventory

    private func inventory() async -> DeviceInventory {
        let plugins = await installedPlugins()
        let receipts = await receiver.checkedReceipts(plugins: plugins)
        // A vendor's native state may include several MB of samples.
        let session = store.currentSession
        let channels = await Task.detached(priority: .utility) { session.channels.map(\.studioReport) }.value
        // Always later than the one before, also after the clock was set back
        let key = "macSyncLastPublished"
        let publishedAt = Date().after(KeyframeApp.preferences.object(forKey: key) as? Date)
        KeyframeApp.preferences.set(publishedAt, forKey: key)
        var inventory = DeviceInventory(
            id: deviceID,
            name: UIDevice.current.name,
            publishedAt: publishedAt,
            plugins: plugins,
            channels: channels,
            receipts: receipts
        )
        inventory.soundDesignVersion = 1
        inventory.sounds = await sounds.inventory(plugins)
        return inventory
    }

    func installedPlugins() async -> [DeviceInventory.Plugin] {
        let scan = pluginScan ?? Task.detached(priority: .utility) { DeviceInventory.Plugin.installed() }
        pluginScan = scan
        return await scan.value
    }
}

extension ChannelConfiguration {
    var studioReport: DeviceInventory.Channel {
        let chain = [instrument].compactMap { $0 } + effects
        var result = DeviceInventory.Channel(id: id, name: name, plugins: chain.map(\.inventoryID),
                                             kind: kind == .instrument ? .instrument : .audioInput)
        result.volume = Double(volume)
        result.pan = Double(pan)
        guard kind == .instrument, let instrument else { return result }
        result.instrumentMatch = StudioProbe.match(plugin: instrument.inventoryID, patch: instrument.patch, slot: bloomSlot)
        result.hasNativeSound = (instrument.patch?.voice == nil && instrument.presetData != nil)
            || effects.contains(where: { !$0.isBypassed }) || instrument.isBypassed
        result.octaveTranspose = octaveTranspose
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        if let state = try? encoder.encode(chain) {
            result.soundRevision = Data(SHA256.hash(data: state)).base64EncodedString()
        }
        return result
    }
}

extension DeviceInventory.Plugin {
    /// Look up just these two components on each attempt. A player might have
    /// hundreds of other registrations or have just installed Bloom.
    static func guitarPlugins() -> [Self] {
        return [GuitarSetup.bloomID, SoundPatch.samplerID].compactMap { id in
            #if DEBUG && targetEnvironment(simulator)
            if Walkthrough.enabled, id == GuitarSetup.bloomID,
               ProcessInfo.processInfo.environment["KEYFRAME_UI_MISSING_BLOOM"] == "1" { return nil }
            #endif
            guard let codes = Codes(id: id) else { return nil }
            let description = AudioComponentDescription(
                componentType: codes.type, componentSubType: codes.subtype, componentManufacturer: codes.manufacturer,
                componentFlags: 0, componentFlagsMask: 0
            )
            guard let component = AVAudioUnitComponentManager.shared().components(matching: description).first else { return nil }
            return Self(id: id, name: component.name, manufacturer: component.manufacturerName,
                        kind: codes.type == kAudioUnitType_MusicDevice ? .instrument : .effect)
        }
    }

    /// Slow, so not for the main thread.
    static func installed() -> [Self] {
        let kinds: [(OSType, DeviceInventory.Kind)] = [
            (kAudioUnitType_MusicDevice, .instrument),
            (kAudioUnitType_Effect, .effect),
            (kAudioUnitType_MusicEffect, .effect),
            (kAudioUnitType_MIDIProcessor, .midi)
        ]
        return kinds.flatMap { type, kind in
            let any = AudioComponentDescription(
                componentType: type, componentSubType: 0, componentManufacturer: 0, componentFlags: 0, componentFlagsMask: 0
            )
            return AVAudioUnitComponentManager.shared().components(matching: any).map { component in
                let description = component.audioComponentDescription
                let codes = Codes(
                    type: description.componentType, subtype: description.componentSubType, manufacturer: description.componentManufacturer
                )
                var plugin = Self(id: codes.id, name: component.name, manufacturer: component.manufacturerName, kind: kind)
                plugin.version = SoundInspector.version(UInt32(truncatingIfNeeded: component.version))
                return plugin
            }
        }
    }
}
