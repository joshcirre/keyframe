import Foundation
import Network
import Combine

/// Represents a preset synced from a Keyframe host.
struct RemotePreset: Identifiable, Equatable {
    let id: UUID
    let name: String
    let songName: String?
    let rootNote: Int?
    let scale: String?
    let bpm: Int?
    let order: Int

    /// Initialize from JSON dictionary (handles type mismatches)
    init?(from dict: [String: Any]) {
        // ID can be String over the wire - convert to UUID
        guard let idString = dict["id"] as? String,
              let id = UUID(uuidString: idString) else { return nil }
        guard let name = dict["name"] as? String else { return nil }
        guard let order = dict["order"] as? Int else { return nil }

        self.id = id
        self.name = name
        self.order = order
        self.songName = dict["songName"] as? String
        // A Mac sends the source song's note name ("Db"). iOS sends an
        // integer pitch class. Neither host needs to change its wire format.
        if let name = dict["rootNote"] as? String {
            self.rootNote = NoteName.allCases.first { $0.displayName == name }?.rawValue
        } else {
            self.rootNote = (dict["rootNote"] as? Int).flatMap(NoteName.init(rawValue:))?.rawValue
        }
        self.scale = dict["scale"] as? String
        // BPM can be Int or Double from the host
        if let bpmInt = dict["bpm"] as? Int {
            self.bpm = bpmInt
        } else if let bpmDouble = dict["bpm"] as? Double {
            self.bpm = Int(bpmDouble)
        } else {
            self.bpm = nil
        }
    }
}

/// A mixer layer exposed by a Keyframe performance host.
struct RemoteChannel: Identifiable, Equatable {
    let id: UUID
    let name: String
    let kind: ChannelKind
    var volume: Float
    var pan: Float
    var isMuted: Bool
    let order: Int

    init?(from dict: [String: Any]) {
        guard let idString = dict["id"] as? String,
              let id = UUID(uuidString: idString),
              let name = dict["name"] as? String,
              let order = dict["order"] as? Int else {
            return nil
        }

        self.id = id
        self.name = name
        self.kind = (dict["kind"] as? String).flatMap(ChannelKind.init(rawValue:)) ?? .instrument
        self.volume = Float(dict["volume"] as? Double ?? 1)
        self.pan = Float(dict["pan"] as? Double ?? 0)
        self.isMuted = dict["isMuted"] as? Bool ?? false
        self.order = order
    }
}

/// Represents a discovered Keyframe host on the local network.
struct RemoteHost: Identifiable, Equatable {
    let id: String
    let name: String
    fileprivate let endpoint: NWEndpoint

    #if DEBUG && targetEnvironment(simulator)
    static func fixture(port: UInt16) -> RemoteHost {
        RemoteHost(id: "fixture", name: "Studio iPad", endpoint: .hostPort(host: "127.0.0.1", port: .init(rawValue: port)!))
    }
    #endif

    static func == (lhs: RemoteHost, rhs: RemoteHost) -> Bool {
        lhs.id == rhs.id
    }
}

/// Connection state for the remote
enum RemoteConnectionState: Equatable {
    case disconnected
    case searching
    case found(name: String)
    case connecting(name: String)
    case connected(name: String)
    case error(String)
}

/// Handles Bonjour discovery and TCP connection to a Keyframe host.
final class KeyframeRemote: ObservableObject {

    static let shared = KeyframeRemote()

    // MARK: - Published State

    @Published var connectionState: RemoteConnectionState = .disconnected
    @Published var presets: [RemotePreset] = []
    @Published var channels: [RemoteChannel] = []
    @Published var discoveredHosts: [RemoteHost] = []
    @Published var activePresetIndex: Int?
    @Published var masterVolume: Float = 1.0
    @Published var hostName: String?

    // MARK: - Private State

    private let serviceType = "_keyframe._tcp"
    private var browser: NWBrowser?
    private var connection: NWConnection?
    private var discoveredEndpoint: NWEndpoint?
    private var reconnectTimer: Timer?
    private var pingTimer: Timer?

    // MARK: - Initialization

    private init() {}

    // MARK: - Public API

    /// Start searching for a Keyframe host.
    func startSearching() {
        switch connectionState {
        case .disconnected, .error:
            break
        default:
            return
        }

        connectionState = .searching
        #if DEBUG && targetEnvironment(simulator)
        if Walkthrough.enabled {
            // The automatic retry uses the same test peer and never starts Bonjour.
            if Walkthrough.scenario == "remote-loopback" {
                Task { @MainActor [weak self] in
                    guard let self, self.connectionState == .searching else { return }
                    Walkthrough.populateRemote(self)
                }
            }
            return
        }
        #endif
        startBrowsing()
    }

    /// Stop searching and disconnect
    func disconnect() {
        stopBrowsing()
        connection?.cancel()
        connection = nil
        reconnectTimer?.invalidate()
        reconnectTimer = nil
        pingTimer?.invalidate()
        pingTimer = nil

        connectionState = .disconnected
        presets = []
        channels = []
        discoveredHosts = []
        activePresetIndex = nil
        hostName = nil
    }

    /// Connect to a selected host.
    func connect(to host: RemoteHost) {
        discoveredEndpoint = host.endpoint
        hostName = host.name
        connectionState = .connecting(name: host.name)
        connect()
    }

    /// Connect to a discovered Keyframe host.
    func connect() {
        guard let endpoint = discoveredEndpoint else { return }

        if case .found(let name) = connectionState {
            connectionState = .connecting(name: name)
        }

        let parameters = NWParameters.tcp
        parameters.includePeerToPeer = true

        connection = NWConnection(to: endpoint, using: parameters)

        connection?.stateUpdateHandler = { [weak self] state in
            DispatchQueue.main.async {
                self?.handleConnectionState(state)
            }
        }

        connection?.start(queue: .main)
    }

    /// Select a preset on the connected host.
    func selectPreset(at index: Int) {
        guard connection?.state == .ready else { return }

        let command: [String: Any] = [
            "command": "selectPreset",
            "index": index
        ]
        sendCommand(command)

        // Optimistically update local state
        activePresetIndex = index
    }

    /// Set master volume on the connected host.
    func setMasterVolume(_ volume: Float) {
        guard connection?.state == .ready else { return }

        let command: [String: Any] = [
            "command": "setMasterVolume",
            "value": volume
        ]
        sendCommand(command)

        // Update local state
        masterVolume = volume
    }

    /// Set an individual layer's volume on the connected host.
    func setChannelVolume(_ volume: Float, channelID: UUID) {
        sendMixerCommand("setChannelVolume", channelID: channelID, value: volume)
        updateChannel(channelID) { $0.volume = volume }
    }

    /// Set an individual layer's pan on the connected host.
    func setChannelPan(_ pan: Float, channelID: UUID) {
        sendMixerCommand("setChannelPan", channelID: channelID, value: pan)
        updateChannel(channelID) { $0.pan = pan }
    }

    /// Mute or unmute an individual layer on the connected host.
    func setChannelMuted(_ isMuted: Bool, channelID: UUID) {
        guard connection?.state == .ready else { return }
        sendCommand([
            "command": "setChannelMuted",
            "channelID": channelID.uuidString,
            "value": isMuted
        ])
        updateChannel(channelID) { $0.isMuted = isMuted }
    }

    private func sendMixerCommand(_ command: String, channelID: UUID, value: Float) {
        guard connection?.state == .ready else { return }
        sendCommand([
            "command": command,
            "channelID": channelID.uuidString,
            "value": Double(value)
        ])
    }

    private func updateChannel(_ id: UUID, update: (inout RemoteChannel) -> Void) {
        guard let index = channels.firstIndex(where: { $0.id == id }) else { return }
        update(&channels[index])
    }

    // MARK: - Bonjour Browsing

    private func startBrowsing() {
        let parameters = NWParameters()
        parameters.includePeerToPeer = true

        browser = NWBrowser(for: .bonjour(type: serviceType, domain: nil), using: parameters)

        browser?.stateUpdateHandler = { [weak self] state in
            DispatchQueue.main.async {
                switch state {
                case .ready:
                    print("KeyframeRemote: Browser ready")
                case .failed(let error):
                    print("KeyframeRemote: Browser failed - \(error)")
                    self?.connectionState = .error("Search failed")
                default:
                    break
                }
            }
        }

        browser?.browseResultsChangedHandler = { [weak self] results, changes in
            DispatchQueue.main.async {
                self?.handleBrowseResults(results)
            }
        }

        browser?.start(queue: .main)
    }

    private func stopBrowsing() {
        browser?.cancel()
        browser = nil
    }

    private func handleBrowseResults(_ results: Set<NWBrowser.Result>) {
        discoveredHosts = results.compactMap { result in
            guard case .service(let name, let type, let domain, let interface) = result.endpoint else {
                return nil
            }

            let interfaceName = interface?.debugDescription ?? "any"
            let id = "\(name)|\(type)|\(domain)|\(interfaceName)"
            return RemoteHost(id: id, name: name, endpoint: result.endpoint)
        }
        .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }

        switch connectionState {
        case .searching, .found:
            if let firstHost = discoveredHosts.first {
                connectionState = .found(name: firstHost.name)
            } else {
                connectionState = .searching
            }
        default:
            break
        }
    }

    // MARK: - Connection Handling

    private func handleConnectionState(_ state: NWConnection.State) {
        switch state {
        case .ready:
            let name = hostName ?? "Keyframe"
            connectionState = .connected(name: name)
            print("KeyframeRemote: Connected to '\(name)'")

            // Stop browsing once connected
            stopBrowsing()

            // Start receiving data
            receiveData()

            // Request presets
            requestPresets()

            // Start ping timer
            startPingTimer()

        case .failed(let error):
            print("KeyframeRemote: Connection failed - \(error)")
            connectionState = .error("Connection failed")
            scheduleReconnect()

        case .cancelled:
            print("KeyframeRemote: Connection cancelled")

        case .waiting(let error):
            print("KeyframeRemote: Waiting - \(error)")

        default:
            break
        }
    }

    private func scheduleReconnect() {
        reconnectTimer?.invalidate()
        reconnectTimer = Timer.scheduledTimer(withTimeInterval: 3.0, repeats: false) { [weak self] _ in
            self?.disconnect()
            self?.startSearching()
        }
    }

    private func startPingTimer() {
        pingTimer?.invalidate()
        pingTimer = Timer.scheduledTimer(withTimeInterval: 10.0, repeats: true) { [weak self] _ in
            self?.sendPing()
        }
    }

    // MARK: - Data Exchange

    private func requestPresets() {
        let command: [String: Any] = ["command": "requestPresets"]
        sendCommand(command)
    }

    private func sendPing() {
        let command: [String: Any] = ["command": "ping"]
        sendCommand(command)
    }

    private func sendCommand(_ command: [String: Any]) {
        guard let data = try? JSONSerialization.data(withJSONObject: command),
              connection?.state == .ready else { return }

        // Add length prefix for message framing
        var length = UInt32(data.count).bigEndian
        var framedData = Data(bytes: &length, count: 4)
        framedData.append(data)

        connection?.send(content: framedData, completion: .contentProcessed { error in
            if let error = error {
                print("KeyframeRemote: Send error - \(error)")
            }
        })
    }

    private func receiveData() {
        // First read the 4-byte length prefix
        connection?.receive(minimumIncompleteLength: 4, maximumLength: 4) { [weak self] data, _, isComplete, error in
            guard let self = self else { return }

            if let data = data, data.count == 4 {
                let length = data.withUnsafeBytes { $0.load(as: UInt32.self).bigEndian }
                self.receiveMessage(length: Int(length))
            } else if isComplete || error != nil {
                DispatchQueue.main.async {
                    self.handleDisconnect()
                }
            } else {
                // Continue receiving
                self.receiveData()
            }
        }
    }

    private func receiveMessage(length: Int) {
        connection?.receive(minimumIncompleteLength: length, maximumLength: length) { [weak self] data, _, isComplete, error in
            guard let self = self else { return }

            if let data = data, !data.isEmpty {
                self.handleMessage(data)
            }

            if isComplete || error != nil {
                DispatchQueue.main.async {
                    self.handleDisconnect()
                }
            } else {
                // Continue receiving
                self.receiveData()
            }
        }
    }

    private func handleMessage(_ data: Data) {
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return
        }

        DispatchQueue.main.async { [weak self] in
            self?.processMessage(json)
        }
    }

    private func processMessage(_ json: [String: Any]) {
        // Handle preset sync
        if let presetsData = json["presets"] as? [[String: Any]] {
            let decoded = presetsData.compactMap { RemotePreset(from: $0) }
            presets = decoded.sorted { $0.order < $1.order }
            print("KeyframeRemote: Received \(presets.count) presets")
        }

        // Handle per-layer mixer sync. Older Mac hosts simply omit this field.
        if let channelData = json["channels"] as? [[String: Any]] {
            channels = channelData.compactMap(RemoteChannel.init(from:)).sorted { $0.order < $1.order }
        }

        // A full bank with no selection must not highlight whatever happened
        // to occupy the same position in the previous show. Mixer-only updates
        // keep the current selection.
        if json["presets"] is [[String: Any]] || json.keys.contains("activePresetIndex") {
            activePresetIndex = (json["activePresetIndex"] as? Int).flatMap { presets.indices.contains($0) ? $0 : nil }
        }

        // Handle master volume update
        if let volume = json["masterVolume"] as? Double {
            masterVolume = Float(volume)
        }

        // Handle pong
        if let response = json["response"] as? String, response == "pong" {
            // Connection is alive
        }
    }

    private func handleDisconnect() {
        connection = nil
        pingTimer?.invalidate()
        pingTimer = nil

        if case .connected = connectionState {
            connectionState = .error("Disconnected")
            scheduleReconnect()
        }
    }
}
