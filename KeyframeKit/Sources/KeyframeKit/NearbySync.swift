import CryptoKit
import Foundation
import Network
import os

/// One question and one answer per connection.
struct NearbyRequest: Codable {
    var formatVersion = libraryFormatVersion
    var macID: UUID
    var macName: String
    /// Set to pair.
    var publicKey: Data?
    /// Set to sync.
    var package: SetlistPackage?
    /// Studio can ask a paired iPad for its current setup before building a set.
    var reportOnly: Bool?
    var sound: NearbySoundRequest?
    var probe: StudioProbe?
}

struct NearbyResponse: Codable {
    var formatVersion = libraryFormatVersion
    var deviceID: UUID
    var deviceName: String
    var inventory: DeviceInventory?
    var sound: NearbySoundReply?
    var probe: StudioProbe.Reply?
    var probesUnavailable: Bool?
    /// The answer to a request to pair.
    var publicKey: Data?
    var problem: String?
}

/// Follows a request to pair, back and forth.
struct PairingMessage: Codable {
    var formatVersion = libraryFormatVersion
    var commitment: Data?
    var nonce: Data?
    var proof: Data?
}

// MARK: - Messages

/// Also for files in iCloud.
let maximumMessageSize = 32 << 20

extension NWConnection {
    /// Sends a message with its length in front.
    func sendMessage(_ message: some Encodable) async throws {
        try await sendBody(Library.encode(message))
    }

    /// Sends a request with a signature in front. The encryption alone does not tell the iPad
    /// which of its keys was used, so it could not know which Mac is asking.
    func sendRequest(_ request: NearbyRequest, key: SymmetricKey) async throws {
        let body = try Library.encode(request)
        try await sendBody(Data(HMAC<SHA256>.authenticationCode(for: body, using: key)) + body)
    }

    /// Not on the main actor, because a large request would delay MIDI there.
    /// - Parameter key: The key this request has to be signed with, if there is one.
    func receiveRequest(key: (NearbyRequest) async throws -> SymmetricKey?) async throws -> NearbyRequest {
        let message = try await receiveBody()
        let signature = message.prefix(SHA256.byteCount), body = message.dropFirst(SHA256.byteCount)
        let request: NearbyRequest = try Library.decode(Data(body))
        guard let key = try await key(request), HMAC<SHA256>.isValidAuthenticationCode(signature, authenticating: body, using: key) else {
            throw LibraryError("The request is not from a paired Mac.")
        }
        return request
    }

    private func sendBody(_ body: Data) async throws {
        guard body.count <= maximumMessageSize else { throw LibraryError("There is too much to send at once.") }
        let header = withUnsafeBytes(of: UInt32(body.count).bigEndian) { Data($0) }
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            send(content: header + body, completion: .contentProcessed { error in
                if let error { continuation.resume(throwing: error) } else { continuation.resume() }
            })
        }
    }

    func receiveMessage<Message: Decodable>() async throws -> Message {
        try Library.decode(try await receiveBody())
    }

    func receivePairing(_ part: KeyPath<PairingMessage, Data?>) async throws -> Data {
        let message: PairingMessage = try await receiveMessage()
        guard let data = message[keyPath: part] else { throw LibraryError("The pairing message is not valid.") }
        return data
    }

    private func receiveBody() async throws -> Data {
        let header = try await receive(exactly: 4)
        let size = Int(header.reduce(UInt32(0)) { $0 << 8 | UInt32($1) })
        guard (1...maximumMessageSize).contains(size) else { throw LibraryError("The message has a wrong size.") }
        return try await receive(exactly: size)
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
    /// The one attempt that may use the code. Another offer, or none, closes it.
    private var pairingConnection: NWConnection?
    private var wrongCodes = 0
    private var isRunning = false
    /// Connections that have not shown a key yet. Anyone nearby can make these.
    private var openingCount = 0
    private static let maximumOpeningCount = 8

    /// Called when a Mac was paired or the code ran out.
    public var onPairingEnded: ((_ macName: String?) -> Void)?
    /// Called with a new code to show, because a code works for one try.
    public var onNewCode: ((PairingCode) -> Void)?
    public var onProblem: ((String) -> Void)?
    /// This must not receive a setlist, change the open session or write to iCloud.
    public var onReportRequested: (() async throws -> DeviceInventory)?
    public var onProbeRequested: ((StudioProbe) async throws -> StudioProbe.Reply)?
    public var onSoundRequested: ((NearbySoundRequest) async throws -> NearbySoundReply)?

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
        endPairing()
        let code = PairingCode()
        self.code = code
        wrongCodes = 0
        codeTimeout = Task { [weak self] in
            try? await Task.sleep(for: .seconds(seconds))
            guard !Task.isCancelled, let self else { return }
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
        pairingConnection?.cancel()
        pairingConnection = nil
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
            if code != nil { keys.append((NWParameters.pairingIdentity, NWParameters.pairingKey)) }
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
        guard openingCount < Self.maximumOpeningCount else { return connection.cancel() }
        openingCount += 1
        Task {
            try? await connection.limited(to: 60) {
                try await open(connection)
                let response: NearbyResponse
                do {
                    let request = try await connection.receiveRequest(key: key)
                    if let publicKey = request.publicKey {
                        return try await pair(with: .init(id: request.macID, name: request.macName, publicKey: publicKey), over: connection)
                    }
                    response = await respond(to: request)
                } catch let error as LibraryError {
                    response = NearbyResponse(deviceID: deviceID, deviceName: deviceName, problem: error.localizedDescription)
                }
                try await connection.sendMessage(response)
                // Closing at once could drop the answer. The Mac closes when it has it.
                let _: NearbyRequest? = try? await connection.receiveMessage()
            }
        }
    }

    private func open(_ connection: NWConnection) async throws {
        let timeout = Task {
            try await Task.sleep(for: .seconds(10))
            connection.cancel()
        }
        defer {
            timeout.cancel()
            openingCount -= 1
        }
        try await connection.open(on: queue)
    }

    /// Looked up when the request is there, because the Mac may have been forgotten or the code
    /// may have run out after it connected.
    nonisolated private func key(for request: NearbyRequest) async throws -> SymmetricKey? {
        if request.publicKey != nil { return NWParameters.pairingKey }
        return try pairings.all().first { $0.deviceID == request.macID }?.key
    }

    private func pair(with mac: PairingExchange.Party, over connection: NWConnection) async throws {
        var response = NearbyResponse(deviceID: deviceID, deviceName: deviceName)
        guard let code, pairingConnection == nil else {
            response.problem = code != nil ? "Another Mac is being paired." : "The pairing code is no longer valid."
            return try await connection.sendMessage(response)
        }
        pairingConnection = connection
        // Nobody can hold up the real Mac for long
        let timeout = Task {
            try await Task.sleep(for: .seconds(10))
            connection.cancel()
        }
        defer {
            timeout.cancel()
            // Not when it was paired, or closed for another offer
            if pairingConnection === connection {
                pairingConnection = nil
                replaceCode()
            }
        }

        let privateKey = Curve25519.KeyAgreement.PrivateKey()
        let publicKey = privateKey.publicKey.rawRepresentation
        let exchange = try PairingExchange(code: code, privateKey: privateKey, mac: mac, iPad: .init(id: deviceID, name: deviceName, publicKey: publicKey))
        response.publicKey = publicKey
        try await connection.sendMessage(response)

        for round in 0..<PairingCode.length {
            let commitment = try await connection.receivePairing(\.commitment)
            try await connection.sendMessage(PairingMessage(commitment: exchange.commitment(round, by: .iPad)))
            let nonce = try await connection.receivePairing(\.nonce)
            // Closing is the answer. The Mac knows what it means.
            guard exchange.check(round, by: .mac, commitment: commitment, nonce: nonce) else { throw LibraryError("Wrong code") }
            try await connection.sendMessage(PairingMessage(nonce: exchange.nonce(round)))
        }
        guard exchange.check(.agreed, by: .mac, proof: try await connection.receivePairing(\.proof)) else { throw LibraryError("Wrong code") }
        try await connection.sendMessage(PairingMessage(proof: exchange.proof(.agreed, by: .iPad)))

        // The Mac saves first, so this iPad never shows a Mac that could not
        guard exchange.check(.saved, by: .mac, proof: try await connection.receivePairing(\.proof)) else { throw LibraryError("Not saved") }
        // Canceled or run out in the meantime
        guard pairingConnection === connection else { return }
        do {
            try pairings.add(Pairing(deviceID: mac.id, name: mac.name, secret: exchange.secret.withUnsafeBytes { Data($0) }))
        } catch {
            onProblem?(error.localizedDescription)
            throw error
        }
        pairingConnection = nil
        endPairing()
        onPairingEnded?(mac.name)
        // A listener that is replaced keeps its open connections
        restart()
        try await connection.sendMessage(PairingMessage(proof: exchange.proof(.saved, by: .iPad)))
        // The Mac closes when it has it
        _ = try? await connection.receivePairing(\.proof)
    }

    private func replaceCode() {
        guard code != nil else { return }
        wrongCodes += 1
        guard wrongCodes < 5 else { return cancelPairing() }
        let new = PairingCode()
        code = new
        onNewCode?(new)
    }

    private func respond(to request: NearbyRequest) async -> NearbyResponse {
        var response = NearbyResponse(deviceID: deviceID, deviceName: deviceName)
        do {
            if let probe = request.probe {
                guard probe.device == deviceID, request.package == nil, request.sound == nil,
                      request.reportOnly != true else { throw LibraryError("Unexpected sound check request.") }
                try probe.validate()
                guard let onProbeRequested else { throw StudioProbe.Unavailable("Open Sounds on the iPad to allow a sound check.") }
                let result = try await onProbeRequested(probe)
                _ = try probe.checked(result)
                response.probe = result
            } else if let sound = request.sound {
                guard sound.device == deviceID else { throw LibraryError("Choose this iPad’s sound report.") }
                response.sound = try await onSoundRequested?(sound)
            } else if let package = request.package {
                guard package.macID == request.macID else { throw LibraryError("The setlists are from another Mac.") }
                response.inventory = try await answer(package)
            } else if request.reportOnly == true {
                response.inventory = try await onReportRequested?()
            }
        } catch {
            response.problem = error.localizedDescription
            if request.probe != nil && error is StudioProbe.Unavailable { response.probesUnavailable = true }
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
        try pairings.checkUnused(code)
        let privateKey = Curve25519.KeyAgreement.PrivateKey()
        let mac = PairingExchange.Party(id: try library.macID(), name: macName, publicKey: privateKey.publicKey.rawRepresentation)
        let request = NearbyRequest(macID: mac.id, macName: mac.name, publicKey: mac.publicKey)
        return try await exchange(request, with: endpoint, identity: NWParameters.pairingIdentity, key: NWParameters.pairingKey) { response, connection in
            let iPad = PairingExchange.Party(id: response.deviceID, name: response.deviceName, publicKey: response.publicKey ?? Data())
            do {
                let exchange = try PairingExchange(code: code, privateKey: privateKey, mac: mac, iPad: iPad)
                // Something posing as the iPad learns a character from every try with the same code
                try pairings.markUsed(code)
                try await prove(exchange, over: connection)
                try pairings.add(Pairing(deviceID: iPad.id, name: iPad.name, secret: exchange.secret.withUnsafeBytes { Data($0) }))
                try await connection.sendMessage(PairingMessage(proof: exchange.proof(.saved, by: .mac)))
                guard let proof = try? await connection.receivePairing(\.proof), exchange.check(.saved, by: .iPad, proof: proof) else {
                    throw LibraryError("The connection was lost at the last moment. If the iPad now lists this Mac, they are paired. If not, pair again with a new code.")
                }
                return iPad.name
            } catch is WrongCode {
                throw LibraryError("The iPad did not accept that code. A code works for one try, so use the new one that is on the iPad now.")
            }
        }
    }

    private struct WrongCode: Error {}

    private func prove(_ exchange: PairingExchange, over connection: NWConnection) async throws {
        for round in 0..<PairingCode.length {
            try await connection.sendMessage(PairingMessage(commitment: exchange.commitment(round, by: .mac)))
            let commitment = try await connection.receivePairing(\.commitment)
            try await connection.sendMessage(PairingMessage(nonce: exchange.nonce(round)))
            // The iPad closes the connection when the character is wrong
            guard let nonce = try? await connection.receivePairing(\.nonce),
                  exchange.check(round, by: .iPad, commitment: commitment, nonce: nonce) else { throw WrongCode() }
        }
        try await connection.sendMessage(PairingMessage(proof: exchange.proof(.agreed, by: .mac)))
        guard let proof = try? await connection.receivePairing(\.proof), exchange.check(.agreed, by: .iPad, proof: proof) else { throw WrongCode() }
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

    /// Studio explicitly selects a destination. Never broadcast a reviewed
    /// show to other paired tablets that happen to be on the same network.
    public func sendStudio(_ baseline: StudioLibrary, to deviceID: UUID, searchTime: Double = 5) async throws {
        let (endpoint, pairing) = try await find(deviceID, searchTime: searchTime)
        try await sync(with: endpoint, pairing: pairing, baseline: baseline)
    }

    /// The report request contains no package. Older receivers return no report.
    public func requestReport(from deviceID: UUID, searchTime: Double = 5) async throws {
        let (endpoint, pairing) = try await find(deviceID, searchTime: searchTime)
        try await requestReport(from: endpoint, pairing: pairing)
    }

    public func requestProbe(_ probe: StudioProbe, searchTime: Double = 5) async throws -> Data {
        try probe.validate()
        let endpoint: NWEndpoint, pairing: Pairing
        do { (endpoint, pairing) = try await find(probe.device, searchTime: searchTime) }
        catch {
            try Task.checkCancellation()
            throw StudioProbe.Unavailable(error.localizedDescription)
        }
        return try await requestProbe(probe, from: endpoint, pairing: pairing)
    }

    func requestProbe(_ probe: StudioProbe, from endpoint: NWEndpoint, pairing: Pairing) async throws -> Data {
        try Task.checkCancellation()
        try probe.validate()
        guard probe.device == pairing.deviceID else { throw LibraryError("Choose the paired iPad.") }
        let id = try library.locked { try library.macID() }
        let request = NearbyRequest(macID: id, macName: macName, probe: probe)
        let response = try await exchange(request, with: endpoint, identity: id.uuidString, key: pairing.key) { result, _ in result }
        try Task.checkCancellation()
        guard response.deviceID == pairing.deviceID, let audio = response.probe else {
            throw StudioProbe.Unavailable("Use Keyframe 1.2 on iPad and allow sound checks under Mac setlists → Sounds.")
        }
        return try probe.checked(audio)
    }

    public func requestSound(_ sound: NearbySoundRequest, searchTime: Double = 5) async throws -> NearbySoundReply {
        let (endpoint, pairing) = try await find(sound.device, searchTime: searchTime)
        return try await requestSound(sound, from: endpoint, pairing: pairing)
    }

    func requestSound(_ sound: NearbySoundRequest, from endpoint: NWEndpoint, pairing: Pairing) async throws -> NearbySoundReply {
        guard pairing.deviceID == sound.device else { throw LibraryError("Choose this iPad’s sound report.") }
        let id = try library.locked { try library.macID() }
        let request = NearbyRequest(macID: id, macName: macName, sound: sound)
        let result = try await exchange(request, with: endpoint, identity: id.uuidString, key: pairing.key) { response, _ in response }
        guard result.deviceID == pairing.deviceID, let answer = result.sound else {
            throw LibraryError("Nearby sound browsing requires Keyframe 1.2 on iPad. You can also connect iCloud Drive.")
        }
        return try sound.checked(answer)
    }

    private func find(_ deviceID: UUID, searchTime: Double) async throws -> (NWEndpoint, Pairing) {
        guard let pairing = try pairings.all().first(where: { $0.deviceID == deviceID }) else {
            throw LibraryError("Pair this iPad with Studio first.")
        }
        let found = try await Self.browse(for: searchTime) { $0.deviceID == deviceID }
        guard let ipad = found.first(where: { $0.deviceID == deviceID }) else {
            throw LibraryError("Open Keyframe on \(pairing.name) and check that it’s on the same network.")
        }
        return (ipad.endpoint, pairing)
    }

    func requestReport(from endpoint: NWEndpoint, pairing: Pairing) async throws {
        let id = try library.locked { try library.macID() }
        let request = NearbyRequest(macID: id, macName: macName, reportOnly: true)
        let result = try await exchange(request, with: endpoint, identity: id.uuidString, key: pairing.key) { response, _ in response }
        guard let inventory = result.inventory else {
            throw LibraryError("Requesting a report without sending requires Keyframe 1.2 on iPad. Connect iCloud Drive or send a saved setlist to get a report from this version.")
        }
        guard inventory.id == pairing.deviceID, result.deviceID == pairing.deviceID else {
            throw LibraryError("The report is from a different iPad.")
        }
        try library.locked { try library.save(inventory) }
    }

    func sync(with endpoint: NWEndpoint, pairing: Pairing, baseline: StudioLibrary? = nil) async throws {
        let package = try library.locked {
            if let baseline { try library.verifyStudio(baseline) }
            return try library.package(macName: macName)
        }
        let request = NearbyRequest(macID: package.macID, macName: macName, package: package)
        let response = try await exchange(request, with: endpoint, identity: request.macID.uuidString, key: pairing.key) { response, _ in response }
        guard let inventory = response.inventory, inventory.id == pairing.deviceID else {
            throw LibraryError("\(pairing.name) sent an unexpected answer.")
        }
        // It comes straight from the iPad, so it is the newest
        try library.locked { try library.save(inventory) }
    }

    private func exchange<Result>(
        _ request: NearbyRequest, with endpoint: NWEndpoint, identity: String, key: SymmetricKey,
        then finish: (NearbyResponse, NWConnection) async throws -> Result
    ) async throws -> Result {
        let connection = NWConnection(to: endpoint, using: .nearby(keys: [(identity, key)]))
        let isPairing = request.publicKey != nil
        return try await connection.limited(to: request.probe == nil ? 20 : 50) {
            do {
                try await connection.open(on: DispatchQueue(label: "keyframe.nearby.client"))
            } catch NWError.tls {
                throw LibraryError(isPairing ? "The iPad is no longer waiting to be paired." : "The iPad no longer knows this Mac. Pair them again.")
            }
            try await connection.sendRequest(request, key: key)
            let response: NearbyResponse = try await connection.receiveMessage()
            if let problem = response.problem {
                let message = "\(response.deviceName): \(problem)"
                if request.probe != nil, response.probesUnavailable == true {
                    throw StudioProbe.Unavailable(message)
                }
                throw LibraryError(message)
            }
            return try await finish(response, connection)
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
