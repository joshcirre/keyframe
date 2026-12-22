import CryptoKit
import Foundation
import Network

/// A code the iPad shows once. It has 80 random bits, because someone who records the pairing
/// could otherwise try every code later.
public struct PairingCode: Equatable, Sendable {
    /// Without 0, 1, I and O, which are easy to mix up
    private static let alphabet = Array("23456789ABCDEFGHJKLMNPQRSTUVWXYZ")
    private static let length = 16

    private let characters: String

    public init() {
        characters = String((0..<Self.length).map { _ in Self.alphabet.randomElement()! })
    }

    public init(_ text: String) throws {
        characters = text.uppercased().filter { !"- \n".contains($0) }
        guard characters.count == Self.length, characters.allSatisfy(Self.alphabet.contains) else {
            throw LibraryError("That is not a pairing code. It has \(Self.length) letters and digits, such as ABCD-EFGH-JKLM-NPQR.")
        }
    }

    public var text: String {
        stride(from: 0, to: Self.length, by: 4).map { String(characters.dropFirst($0).prefix(4)) }.joined(separator: "-")
    }

    var key: SymmetricKey {
        HKDF<SHA256>.deriveKey(inputKeyMaterial: SymmetricKey(data: Data(characters.utf8)), info: Data("keyframe-pairing".utf8), outputByteCount: 32)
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
}
