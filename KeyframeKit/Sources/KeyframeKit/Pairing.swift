import CryptoKit
import Foundation
import Network

/// A code the iPad shows, for one try. See `PairingExchange` for why it can be this short.
public struct PairingCode: Equatable, Sendable {
    /// Without 0, 1, I and O, which are easy to mix up
    private static let alphabet = Array("23456789ABCDEFGHJKLMNPQRSTUVWXYZ")
    static let length = 4

    public let text: String

    public init() {
        text = String((0..<Self.length).map { _ in Self.alphabet.randomElement()! })
    }

    public init(_ text: String) throws {
        self.text = text.uppercased().filter { !"- \n".contains($0) }
        guard self.text.count == Self.length, self.text.allSatisfy(Self.alphabet.contains) else {
            throw LibraryError("That is not a pairing code. It has \(Self.length) letters and digits, such as K7PM.")
        }
    }
}

/// Lets two devices agree on a secret when all they share is a short code.
///
/// They swap public keys, and then prove one character of the code at a time. Both first commit
/// to their character, and only then show what they committed to. Someone in between has to
/// commit before seeing the character, so they get one guess in about a million, and a
/// recording of it all is of no use later. Bluetooth pairs keyboards in the same way.
struct PairingExchange {
    enum Role: UInt8 { case mac = 1, iPad = 2 }

    struct Party: Codable {
        var id: UUID
        var name: String
        var publicKey: Data
    }

    private let code: [Character]
    private let context: Data
    private let nonces: [Data]
    /// For every later connection, once all characters are proven.
    let secret: SymmetricKey

    init(code: PairingCode, privateKey: Curve25519.KeyAgreement.PrivateKey, mac: Party, iPad: Party) throws {
        self.code = Array(code.text)
        var hash = SHA256()
        for part in [mac, iPad].flatMap({ [Data($0.id.uuidString.utf8), Data($0.name.utf8), $0.publicKey] }) {
            withUnsafeBytes(of: UInt64(part.count).bigEndian) { hash.update(bufferPointer: $0) }
            hash.update(data: part)
        }
        context = Data(hash.finalize())
        nonces = (0..<PairingCode.length).map { _ in SymmetricKey(size: .bits256).withUnsafeBytes { Data($0) } }

        let isMac = privateKey.publicKey.rawRepresentation == mac.publicKey
        let other = try Curve25519.KeyAgreement.PublicKey(rawRepresentation: isMac ? iPad.publicKey : mac.publicKey)
        secret = try privateKey.sharedSecretFromKeyAgreement(with: other)
            .hkdfDerivedSymmetricKey(using: SHA256.self, salt: context, sharedInfo: Data("keyframe-pairing".utf8), outputByteCount: 32)
    }

    private func message(_ round: Int, by role: Role) -> Data {
        context + [role.rawValue, UInt8(round)] + Data(String(code[round]).utf8)
    }

    func commitment(_ round: Int, by role: Role) -> Data {
        Data(HMAC<SHA256>.authenticationCode(for: message(round, by: role), using: SymmetricKey(data: nonces[round])))
    }

    func nonce(_ round: Int) -> Data { nonces[round] }

    /// Whether the other side committed to the right character.
    func check(_ round: Int, by role: Role, commitment: Data, nonce: Data) -> Bool {
        nonce.count == 32 && HMAC<SHA256>.isValidAuthenticationCode(commitment, authenticating: message(round, by: role), using: SymmetricKey(data: nonce))
    }

    enum Step: UInt8 { case agreed = 1, saved = 2 }

    /// Shows that this side has the secret, or has saved it.
    func proof(_ step: Step, by role: Role) -> Data {
        Data(HMAC<SHA256>.authenticationCode(for: context + [role.rawValue, step.rawValue], using: secret))
    }

    func check(_ step: Step, by role: Role, proof: Data) -> Bool {
        HMAC<SHA256>.isValidAuthenticationCode(proof, authenticating: context + [role.rawValue, step.rawValue], using: secret)
    }
}

/// Another device this one trusts, and the secret only the two of them know.
public struct Pairing: Codable, Equatable, Sendable {
    public var deviceID: UUID
    public var name: String
    var secret: Data

    var key: SymmetricKey { SymmetricKey(data: secret) }
}

/// Kept outside the library, so that a secret is never synced or exported with the songs.
public struct PairingStore: Sendable {
    private let file: URL

    public init(file: URL) {
        self.file = file
    }

    public static func standard(for library: Library) -> PairingStore {
        PairingStore(file: library.directory.deletingLastPathComponent().appending(path: "\(library.directory.lastPathComponent)-Pairings.json"))
    }

    public func all() throws -> [Pairing] {
        guard FileManager.default.fileExists(atPath: file.path) else { return [] }
        return try JSONDecoder().decode([Pairing].self, from: Data(contentsOf: file))
    }

    func add(_ pairing: Pairing) throws {
        try save(all().filter { $0.deviceID != pairing.deviceID } + [pairing])
    }

    public func remove(_ deviceID: UUID) throws {
        try save(all().filter { $0.deviceID != deviceID })
    }

    // MARK: Used codes

    private var usedCodesFile: URL { file.deletingPathExtension().appendingPathExtension("used.json") }

    private func usedCodes() -> [String: Date] {
        let used = (try? Data(contentsOf: usedCodesFile)).flatMap { try? JSONDecoder().decode([String: Date].self, from: $0) } ?? [:]
        // Much longer than an iPad shows one
        return used.filter { abs($0.value.timeIntervalSinceNow) < 3600 }
    }

    func checkUnused(_ code: PairingCode) throws {
        guard usedCodes()[code.text] == nil else {
            throw LibraryError("That code was already tried, and a code works only once. If the iPad still shows it, tap CANCEL there and then PAIR A MAC for a new one.")
        }
    }

    func markUsed(_ code: PairingCode) throws {
        try checkUnused(code)
        var used = usedCodes()
        used[code.text] = Date()
        try FileManager.default.createDirectory(at: usedCodesFile.deletingLastPathComponent(), withIntermediateDirectories: true)
        try JSONEncoder().encode(used).write(to: usedCodesFile, options: .atomic)
    }

    private func save(_ pairings: [Pairing]) throws {
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        // Written under its own name with the right access first, so it is never readable by others
        let new = file.appendingPathExtension("new")
        try? FileManager.default.removeItem(at: new)
        var attributes: [FileAttributeKey: Any] = [.posixPermissions: 0o600]
        #if os(iOS)
        attributes[.protectionKey] = FileProtectionType.completeUntilFirstUserAuthentication
        #endif
        guard FileManager.default.createFile(atPath: new.path, contents: try JSONEncoder().encode(pairings), attributes: attributes),
              rename(new.path, file.path) == 0 else {
            throw LibraryError("Could not save the pairing.")
        }
        var file = file
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try? file.setResourceValues(values)
    }
}

extension NWParameters {
    static let nearbyService = "_keyframe-sync._tcp"

    /// Encrypted, and only possible between devices that share one of the keys.
    static func nearby(keys: [(identity: String, key: SymmetricKey)]) -> NWParameters {
        let tls = NWProtocolTLS.Options()
        let options = tls.securityProtocolOptions
        for (identity, key) in keys {
            let secret = key.withUnsafeBytes { DispatchData(bytes: $0) }
            let name = Data(identity.utf8).withUnsafeBytes { DispatchData(bytes: $0) }
            sec_protocol_options_add_pre_shared_key(options, secret as __DispatchData, name as __DispatchData)
        }
        sec_protocol_options_append_tls_ciphersuite(options, tls_ciphersuite_t(rawValue: UInt16(TLS_PSK_WITH_AES_128_GCM_SHA256))!)
        sec_protocol_options_set_max_tls_protocol_version(options, .TLSv12)
        sec_protocol_options_set_min_tls_protocol_version(options, .TLSv12)

        let parameters = NWParameters(tls: tls)
        // Works without a shared Wi-Fi network
        parameters.includePeerToPeer = true
        return parameters
    }

    static let pairingIdentity = "pairing"

    /// Not a secret. It only opens the connection, and `PairingExchange` protects what follows.
    static let pairingKey = HKDF<SHA256>.deriveKey(inputKeyMaterial: SymmetricKey(data: Data("keyframe-pairing".utf8)), outputByteCount: 32)
}
