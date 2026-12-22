import CryptoKit
import Foundation
import Network
import os

/// One question and one answer per connection.
struct NearbyRequest: Codable {
    var formatVersion = libraryFormatVersion
    var macID: UUID
    var macName: String
    /// Set to pair. It replaces the code for every later connection.
    var newSecret: Data?
    /// Set to sync.
    var package: SetlistPackage?
}

struct NearbyResponse: Codable {
    var formatVersion = libraryFormatVersion
    var deviceID: UUID
    var deviceName: String
    var inventory: DeviceInventory?
    var problem: String?
}

// MARK: - Messages

private let maximumMessageSize = 32 << 20

extension NWConnection {
    /// Sends a message with its length in front.
    func sendMessage(_ message: some Encodable) async throws {
        let body = try Library.encode(message)
        guard body.count <= maximumMessageSize else { throw LibraryError("There is too much to send at once.") }
        let header = withUnsafeBytes(of: UInt32(body.count).bigEndian) { Data($0) }
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            send(content: header + body, completion: .contentProcessed { error in
                if let error { continuation.resume(throwing: error) } else { continuation.resume() }
            })
        }
    }

    func receiveMessage<Message: Decodable>() async throws -> Message {
        let header = try await receive(exactly: 4)
        let size = Int(header.reduce(UInt32(0)) { $0 << 8 | UInt32($1) })
        guard (1...maximumMessageSize).contains(size) else { throw LibraryError("The message has a wrong size.") }
        return try Library.decode(try await receive(exactly: size))
    }

    private func receive(exactly count: Int) async throws -> Data {
        try await withCheckedThrowingContinuation { continuation in
            receive(minimumIncompleteLength: count, maximumLength: count) { data, _, _, error in
                if let data, data.count == count {
                    continuation.resume(returning: data)
                } else {
                    continuation.resume(throwing: error ?? LibraryError("The connection closed too early."))
                }
            }
        }
    }

    /// Resumes when the connection is encrypted and usable. A wrong key ends here.
    func open(on queue: DispatchQueue) async throws {
        // More states can already be on their way when the first result arrives
        let isDone = OSAllocatedUnfairLock(initialState: false)
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            stateUpdateHandler = { [weak self] state in
                let result: Result<Void, Error>
                switch state {
                case .ready: result = .success(())
                case .failed(let error): result = .failure(error)
                case .waiting(let error):
                    // It would retry for ever, also when the other side refuses the key
                    result = .failure(error)
                    self?.cancel()
                case .cancelled: result = .failure(LibraryError("The connection was closed."))
                default: return
                }
                let isFirst = isDone.withLock { done in
                    defer { done = true }
                    return !done
                }
                if isFirst { continuation.resume(with: result) }
            }
            start(queue: queue)
        }
    }

    /// Closes the connection if `body` takes too long, which makes it throw.
    func limited<Value>(to seconds: Double, _ body: () async throws -> Value) async throws -> Value {
        let timeout = Task { [weak self] in
            try await Task.sleep(for: .seconds(seconds))
            self?.cancel()
            throw LibraryError("The other device was found but did not answer in time.")
        }
        defer {
            timeout.cancel()
            cancel()
        }
        do {
            return try await body()
        } catch {
            // The timeout closed the connection, so its reason is the real one
            timeout.cancel()
            if case .failure(let reason as LibraryError) = await timeout.result { throw reason }
            throw error
        }
    }
}

// MARK: - iPad

/// Lets paired Macs send setlists and read the plugin list. Runs on the main actor.
@MainActor
public final class NearbyHost {
    private let deviceID: UUID
    private let deviceName: String
    private let pairings: PairingStore
    private let answer: (SetlistPackage) async throws -> DeviceInventory
    private let queue = DispatchQueue(label: "keyframe.nearby.host")
    private var listener: NWListener?
    private var code: PairingCode?
    private var codeTimeout: Task<Void, Never>?
    private var isRunning = false

    /// Called when a Mac was paired or the code ran out.
    public var onPairingEnded: ((_ macName: String?) -> Void)?
    public var onProblem: ((String) -> Void)?

    /// Only for tests, which connect without browsing.
    var port: NWEndpoint.Port? { listener?.port }

    /// - Parameter answer: Takes in a package, and returns what this iPad has now.
    public init(deviceID: UUID, deviceName: String, pairings: PairingStore, answer: @escaping (SetlistPackage) async throws -> DeviceInventory) {
        self.deviceID = deviceID
        self.deviceName = deviceName
        self.pairings = pairings
        self.answer = answer
    }

    public func start() {
        isRunning = true
        restart()
    }

    public func stop() {
        isRunning = false
        endPairing()
        listener?.cancel()
        listener = nil
    }

    /// Accepts one new Mac. Show the code to the performer.
    public func beginPairing(for seconds: Double = 300) -> PairingCode {
        let code = PairingCode()
        self.code = code
        codeTimeout?.cancel()
        codeTimeout = Task { [weak self] in
            try? await Task.sleep(for: .seconds(seconds))
            guard !Task.isCancelled, let self, self.code == code else { return }
            self.cancelPairing()
        }
        restart()
        return code
    }

    public func cancelPairing() {
        guard code != nil else { return }
        endPairing()
        restart()
        onPairingEnded?(nil)
    }

    private func endPairing() {
        code = nil
        codeTimeout?.cancel()
        codeTimeout = nil
    }

    public func forget(_ macID: UUID) throws {
        try pairings.remove(macID)
        restart()
    }

    /// A listener's keys cannot change, so it is replaced when they do.
    private func restart() {
        listener?.cancel()
        listener = nil
        guard isRunning else { return }
        do {
            var keys = try pairings.all().map { ($0.deviceID.uuidString, $0.key) }
            if let code { keys.append((NWParameters.pairingIdentity, code.key)) }
            // Nobody could connect, so do not announce this iPad
            guard !keys.isEmpty else { return }

            let listener = try NWListener(using: .nearby(keys: keys))
            var record = NWTXTRecord(["id": deviceID.uuidString])
            if code != nil { record["pairing"] = "1" }
            listener.service = .init(name: deviceID.uuidString, type: NWParameters.nearbyService, txtRecord: record)
            listener.newConnectionHandler = { [weak self] connection in
                Task { @MainActor in self?.serve(connection) }
            }
            listener.stateUpdateHandler = { [weak self, weak listener] state in
                guard case .failed(let error) = state else { return }
                Task { @MainActor in
                    guard let self, let listener, self.listener === listener else { return }
                    self.onProblem?(error.localizedDescription)
                    try? await Task.sleep(for: .seconds(5))
                    if self.listener === listener { self.restart() }
                }
            }
            self.listener = listener
            listener.start(queue: queue)
        } catch {
            onProblem?(error.localizedDescription)
        }
    }

    private func serve(_ connection: NWConnection) {
        Task {
            try? await connection.limited(to: 60) {
                try await connection.open(on: queue)
                let request: NearbyRequest = try await connection.receiveMessage()
                let response = await respond(to: request)
                try await connection.sendMessage(response)
                // Closing at once could drop the answer. The Mac closes when it has it.
                let _: NearbyRequest? = try? await connection.receiveMessage()
            }
        }
    }

    private func respond(to request: NearbyRequest) async -> NearbyResponse {
        var response = NearbyResponse(deviceID: deviceID, deviceName: deviceName)
        do {
            if let secret = request.newSecret {
                guard code != nil else { throw LibraryError("The pairing code is no longer valid.") }
                guard secret.count == 32 else { throw LibraryError("The pairing request is not valid.") }
                try pairings.add(Pairing(deviceID: request.macID, name: request.macName, secret: secret))
                endPairing()
                onPairingEnded?(request.macName)
                // After the answer is on its way: a cancelled listener keeps open connections
                restart()
            }
            if let package = request.package {
                response.inventory = try await answer(package)
            }
        } catch {
            response.problem = error.localizedDescription
        }
        return response
    }
}

// MARK: - Mac

/// Finds iPads nearby and exchanges setlists with them.
public struct NearbyClient: Sendable {
    let library: Library
    let pairings: PairingStore
    let macName: String

    public init(library: Library, pairings: PairingStore, macName: String) {
        self.library = library
        self.pairings = pairings
        self.macName = macName
    }

    /// Returns the name of the iPad.
    public func pair(code: PairingCode, searchTime: Double = 8) async throws -> String {
        let found = try await Self.browse(for: searchTime) { $0.isPairing }
        guard let ipad = found.first(where: \.isPairing) else {
            throw LibraryError("No iPad nearby is waiting to be paired. Show the code on the iPad and keep it on screen. If it is on screen, allow local network access for this app in System Settings › Privacy & Security.")
        }
        return try await pair(code: code, with: ipad.endpoint)
    }

    func pair(code: PairingCode, with endpoint: NWEndpoint) async throws -> String {
        let secret = SymmetricKey(size: .bits256).withUnsafeBytes { Data($0) }
        let request = NearbyRequest(macID: try library.macID(), macName: macName, newSecret: secret)
        let response = try await exchange(request, with: endpoint, identity: NWParameters.pairingIdentity, key: code.key)
        try pairings.add(Pairing(deviceID: response.deviceID, name: response.deviceName, secret: secret))
        return response.deviceName
    }

    /// Syncs with every paired iPad that is nearby. Returns their names.
    public func sync(searchTime: Double = 5) async throws -> [String] {
        let known = try pairings.all()
        guard !known.isEmpty else { throw LibraryError("No iPad is paired with this Mac yet.") }
        let wanted = Set(known.map(\.deviceID))
        let found = try await Self.browse(for: searchTime) { wanted.contains($0.deviceID) && known.count == 1 }

        var names: [String] = []
        for pairing in known {
            guard let ipad = found.first(where: { $0.deviceID == pairing.deviceID }) else { continue }
            try await sync(with: ipad.endpoint, pairing: pairing)
            names.append(pairing.name)
        }
        return names
    }

    func sync(with endpoint: NWEndpoint, pairing: Pairing) async throws {
        let request = NearbyRequest(macID: try library.macID(), macName: macName, package: try library.package(macName: macName))
        let response = try await exchange(request, with: endpoint, identity: request.macID.uuidString, key: pairing.key)
        guard let inventory = response.inventory, inventory.id == pairing.deviceID else {
            throw LibraryError("\(pairing.name) sent an unexpected answer.")
        }
        try library.receive(inventory)
    }

    private func exchange(_ request: NearbyRequest, with endpoint: NWEndpoint, identity: String, key: SymmetricKey) async throws -> NearbyResponse {
        let connection = NWConnection(to: endpoint, using: .nearby(keys: [(identity, key)]))
        let isPairing = request.newSecret != nil
        return try await connection.limited(to: 20) {
            do {
                try await connection.open(on: DispatchQueue(label: "keyframe.nearby.client"))
            } catch NWError.tls {
                throw LibraryError(isPairing ? "The iPad did not accept that code." : "The iPad no longer knows this Mac. Pair them again.")
            }
            try await connection.sendMessage(request)
            let response: NearbyResponse = try await connection.receiveMessage()
            if let problem = response.problem { throw LibraryError("\(response.deviceName): \(problem)") }
            return response
        }
    }

    struct FoundIPad {
        let endpoint: NWEndpoint
        let deviceID: UUID
        let isPairing: Bool
    }

    /// Collects iPads until the time is up or `isEnough` accepts one.
    static func browse(for seconds: Double, until isEnough: @escaping @Sendable (FoundIPad) -> Bool) async throws -> [FoundIPad] {
        let parameters = NWParameters()
        parameters.includePeerToPeer = true
        let browser = NWBrowser(for: .bonjourWithTXTRecord(type: NWParameters.nearbyService, domain: nil), using: parameters)
        defer { browser.cancel() }

        let updates = AsyncThrowingStream<[FoundIPad], Error> { continuation in
            browser.browseResultsChangedHandler = { results, _ in
                continuation.yield(results.compactMap { result in
                    guard case .bonjour(let record) = result.metadata, let id = record["id"].flatMap(UUID.init) else { return nil }
                    return FoundIPad(endpoint: result.endpoint, deviceID: id, isPairing: record["pairing"] == "1")
                })
            }
            browser.stateUpdateHandler = { state in
                if case .failed(let error) = state { continuation.finish(throwing: error) }
            }
            let queue = DispatchQueue(label: "keyframe.nearby.browser")
            queue.asyncAfter(deadline: .now() + seconds) { continuation.finish() }
            browser.start(queue: queue)
        }

        var found: [FoundIPad] = []
        for try await update in updates {
            found = update
            if found.contains(where: isEnough) { break }
        }
        return found
    }
}
