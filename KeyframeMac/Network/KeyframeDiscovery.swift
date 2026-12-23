import Foundation
import Network

/// Bonjour service for Keyframe Mac app discovery
/// Allows iOS app to automatically find and connect to Mac
final class KeyframeDiscovery: ObservableObject {

    #if DEBUG && KEYFRAME_REHEARSAL
    static let shared = KeyframeDiscovery(advertise: false)
    #else
    static let shared = KeyframeDiscovery()
    #endif

    // MARK: - Service Configuration

    /// Bonjour service type for Keyframe discovery
    private let serviceType = "_keyframe._tcp"

    /// Service name (Mac's computer name)
    private var serviceName: String {
        Host.current().localizedName ?? "Keyframe Mac"
    }

    // MARK: - Published State

    enum Availability { case off, starting, waiting, ready, failed }

    @Published private(set) var availability: Availability = .off
    @Published var connectedDevices: [String] = []
    var hasConnectediOS: Bool { !connectedDevices.isEmpty }

    // MARK: - Callbacks

    /// Called when iOS requests to select a preset
    var onPresetSelected: ((Int) -> Void)?

    /// Called when iOS changes master volume
    var onMasterVolumeChanged: ((Float) -> Void)?
    var onChannelVolumeChanged: ((UUID, Float) -> Void)?
    var onChannelPanChanged: ((UUID, Float) -> Void)?
    var onChannelMuteChanged: ((UUID, Bool) -> Void)?

    // MARK: - Private State

    private var listener: NWListener?
    private var connections: [NWConnection] = []

    // MARK: - Initialization

    init(advertise: Bool = true) {
        guard advertise else { return }
        availability = .starting
        // Delay advertising to reduce startup load and rate-limit flooding
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.0) { [weak self] in
            self?.startAdvertising()
        }
    }

    deinit {
        stopAdvertising()
    }

    // MARK: - Bonjour Advertising

    func startAdvertising() {
        guard listener == nil else { return }
        availability = .starting

        do {
            // Create TCP listener with Bonjour advertising
            let parameters = NWParameters.tcp
            parameters.includePeerToPeer = true

            let listener = try NWListener(using: parameters)
            self.listener = listener
            listener.service = NWListener.Service(name: serviceName, type: serviceType)
            listener.stateUpdateHandler = { [weak self, weak listener] state in
                guard let self, let listener, self.listener === listener else { return }
                self.updateListenerState(state)
            }
            listener.newConnectionHandler = { [weak self, weak listener] connection in
                guard let self, let listener, self.listener === listener else {
                    connection.cancel()
                    return
                }
                self.handleNewConnection(connection)
            }
            listener.start(queue: .main)
        } catch {
            availability = .failed
            print("KeyframeDiscovery: Failed to start - \(error)")
        }
    }

    func updateListenerState(_ state: NWListener.State) {
        switch state {
        case .setup: availability = .starting
        case .ready: availability = .ready
        case .waiting: availability = .waiting
        case .failed(let error):
            availability = .failed
            print("KeyframeDiscovery: Failed - \(error)")
        case .cancelled: availability = .off
        @unknown default: break
        }
    }

    func stopAdvertising() {
        listener?.cancel()
        listener = nil
        connections.forEach { $0.cancel() }
        connections.removeAll()
        connectedDevices = []
        availability = .off
    }

    // MARK: - Connection Handling

    private func handleNewConnection(_ connection: NWConnection) {
        connection.stateUpdateHandler = { [weak self, weak connection] state in
            guard let self, let connection, self.connections.contains(where: { $0 === connection }) else { return }
            switch state {
            case .ready, .waiting: self.updateConnectedDevices()
            case .failed, .cancelled: self.removeConnection(connection)
            default: break
            }
        }

        connections.append(connection)
        connection.start(queue: .main)

        // Start receiving length-prefixed messages
        receiveMessage(from: connection)
    }

    private func removeConnection(_ connection: NWConnection) {
        connections.removeAll { $0 === connection }
        updateConnectedDevices()
    }

    private func updateConnectedDevices() {
        connectedDevices = connections.compactMap { conn in
            guard case .ready = conn.state else { return nil }
            if let endpoint = conn.currentPath?.remoteEndpoint,
               case .hostPort(let host, _) = endpoint {
                return "\(host)"
            }
            return nil
        }
    }

    // MARK: - Length-Prefixed Message Protocol

    private func receiveMessage(from connection: NWConnection) {
        // Read 4-byte length prefix
        connection.receive(minimumIncompleteLength: 4, maximumLength: 4) { [weak self] data, _, isComplete, error in
            guard let self = self else { return }

            if let data = data, data.count == 4 {
                let length = data.withUnsafeBytes { $0.load(as: UInt32.self).bigEndian }
                self.receiveMessageBody(length: Int(length), from: connection)
            } else if isComplete || error != nil {
                DispatchQueue.main.async {
                    self.removeConnection(connection)
                }
            } else {
                self.receiveMessage(from: connection)
            }
        }
    }

    private func receiveMessageBody(length: Int, from connection: NWConnection) {
        connection.receive(minimumIncompleteLength: length, maximumLength: length) { [weak self] data, _, isComplete, error in
            guard let self = self else { return }

            if let data = data, !data.isEmpty {
                self.handleMessage(data, from: connection)
            }

            if isComplete || error != nil {
                DispatchQueue.main.async {
                    self.removeConnection(connection)
                }
            } else {
                self.receiveMessage(from: connection)
            }
        }
    }

    private func handleMessage(_ data: Data, from connection: NWConnection) {
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let command = json["command"] as? String else {
            return
        }

        DispatchQueue.main.async { [weak self] in
            self?.processCommand(command, json: json, from: connection)
        }
    }

    private func processCommand(_ command: String, json: [String: Any], from connection: NWConnection) {
        switch command {
        case "requestPresets":
            print("KeyframeDiscovery: iOS requested presets")
            sendPresetsToConnection(connection)

        case "selectPreset":
            if let index = json["index"] as? Int {
                print("KeyframeDiscovery: iOS selected preset \(index)")
                onPresetSelected?(index)
            }

        case "setMasterVolume":
            if let value = json["value"] as? Double {
                print("KeyframeDiscovery: iOS set master volume to \(value)")
                onMasterVolumeChanged?(Float(value))
            }

        case "setChannelVolume":
            if let channelID = channelID(from: json), let value = json["value"] as? Double {
                onChannelVolumeChanged?(channelID, Float(value))
            }

        case "setChannelPan":
            if let channelID = channelID(from: json), let value = json["value"] as? Double {
                onChannelPanChanged?(channelID, Float(value))
            }

        case "setChannelMuted":
            if let channelID = channelID(from: json), let value = json["value"] as? Bool {
                onChannelMuteChanged?(channelID, value)
            }

        case "ping":
            sendMessage(["response": "pong"], to: connection)

        default:
            print("KeyframeDiscovery: Unknown command - \(command)")
        }
    }

    private func channelID(from json: [String: Any]) -> UUID? {
        guard let id = json["channelID"] as? String else { return nil }
        return UUID(uuidString: id)
    }

    // MARK: - Sending Messages

    private func sendMessage(_ message: [String: Any], to connection: NWConnection) {
        guard let jsonData = try? JSONSerialization.data(withJSONObject: message) else { return }

        // Add length prefix
        var length = UInt32(jsonData.count).bigEndian
        var framedData = Data(bytes: &length, count: 4)
        framedData.append(jsonData)

        connection.send(content: framedData, completion: .contentProcessed { error in
            if let error = error {
                print("KeyframeDiscovery: Send error - \(error)")
            }
        })
    }

    /// Send sections as presets to iOS (flattened from all songs)
    private func sendPresetsToConnection(_ connection: NWConnection) {
        let store = MacSessionStore.shared
        let (presetData, activeIndex) = buildPresetData(store: store)

        var message: [String: Any] = [
            "presets": presetData,
            "channels": buildChannelData(store: store),
            "masterVolume": Double(store.currentSession.masterVolume)
        ]
        if let activeIndex {
            message["activePresetIndex"] = activeIndex
        }

        sendMessage(message, to: connection)
        print("KeyframeDiscovery: Sent \(presetData.count) sections to iOS")
    }

    // MARK: - Broadcast to All Connected Devices

    /// Broadcast current state to all connected iOS devices
    func broadcastState() {
        guard !connections.isEmpty else { return }
        let store = MacSessionStore.shared
        let (presetData, activeIndex) = buildPresetData(store: store)

        var message: [String: Any] = [
            "presets": presetData,
            "channels": buildChannelData(store: store),
            "masterVolume": Double(store.currentSession.masterVolume)
        ]
        if let activeIndex {
            message["activePresetIndex"] = activeIndex
        }

        for connection in connections where connection.state == .ready {
            sendMessage(message, to: connection)
        }
    }

    private func buildChannelData(store: MacSessionStore) -> [[String: Any]] {
        let strips = MacAudioEngine.shared.channelStrips
        return store.currentSession.channels.enumerated().map { index, configuration in
            let strip = strips.indices.contains(index) ? strips[index] : nil
            return [
                "id": configuration.id.uuidString,
                "name": configuration.name,
                "kind": configuration.kind.rawValue,
                "volume": Double(strip?.volume ?? configuration.volume),
                "pan": Double(strip?.pan ?? configuration.pan),
                "isMuted": strip?.isMuted ?? configuration.isMuted,
                "order": index
            ]
        }
    }

    /// Build flattened section data for iOS
    /// Sections are the actual "presets" - songs are just containers with BPM/key
    func buildPresetData(store: MacSessionStore) -> (presets: [[String: Any]], activeIndex: Int?) {
        var presetData: [[String: Any]] = []
        var globalIndex = 0
        var activeIndex: Int? = nil

        for song in store.currentSession.songs {
            for (sectionIndex, section) in song.sections.enumerated() {
                var data: [String: Any] = [
                    "id": section.id.uuidString,
                    "name": section.name,
                    "order": globalIndex,
                    "songName": song.name  // Parent song name as secondary title
                ]
                // BPM and key come from the parent song
                if let rootNote = song.rootNote { data["rootNote"] = rootNote.rawValue }
                if let scale = song.scale { data["scale"] = scale.rawValue }
                if let bpm = song.bpm { data["bpm"] = Int(bpm) }

                presetData.append(data)

                // Check if this is the active section
                if store.currentSongId == song.id && store.currentSectionIndex == sectionIndex {
                    activeIndex = globalIndex
                }

                globalIndex += 1
            }
        }

        return (presetData, activeIndex)
    }

    /// Convert global preset index to song/section indices
    func findSongAndSection(at globalIndex: Int) -> (songIndex: Int, sectionIndex: Int)? {
        let store = MacSessionStore.shared
        var currentIndex = 0

        for (songIndex, song) in store.currentSession.songs.enumerated() {
            for sectionIndex in 0..<song.sections.count {
                if currentIndex == globalIndex {
                    return (songIndex, sectionIndex)
                }
                currentIndex += 1
            }
        }
        return nil
    }

    /// Broadcast just the active preset change
    func broadcastActivePreset(_ index: Int) {
        let message: [String: Any] = ["activePresetIndex": index]
        for connection in connections where connection.state == .ready {
            sendMessage(message, to: connection)
        }
    }

    /// Broadcast master volume change
    func broadcastMasterVolume(_ volume: Float) {
        let message: [String: Any] = ["masterVolume": Double(volume)]
        for connection in connections where connection.state == .ready {
            sendMessage(message, to: connection)
        }
    }

    func broadcastChannelState() {
        guard !connections.isEmpty else { return }
        let message: [String: Any] = [
            "channels": buildChannelData(store: MacSessionStore.shared)
        ]
        for connection in connections where connection.state == .ready {
            sendMessage(message, to: connection)
        }
    }
}
