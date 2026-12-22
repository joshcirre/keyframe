import CryptoKit
import Foundation

// MARK: - Unreadable Session Data

/// Stored show data that could not be decoded, and where its original bytes were kept
struct UnreadableSessionData {
    let label: String
    let reason: String

    /// The copy on disk. When it could not be written, `defaultsKey` holds the bytes instead.
    let fileURL: URL?
    let defaultsKey: String?
}

// MARK: - Session Recovery

/// Keeps show data that this version cannot read, so a later save never destroys it
struct SessionRecovery {
    let directory: URL
    let defaults: UserDefaults

    init(directory: URL? = nil, defaults: UserDefaults) {
        self.directory = directory ?? URL.applicationSupportDirectory
            .appending(path: "Keyframe/Unreadable Sessions", directoryHint: .isDirectory)
        self.defaults = defaults
    }

    /// Copy `data` somewhere nothing else writes to. The name comes from the contents, so
    /// failing on the same data at every launch keeps a single copy.
    func setAside(_ data: Data, label: String, error: Error) -> UnreadableSessionData {
        let digest = SHA256.hash(data: data).prefix(6).map { String(format: "%02x", $0) }.joined()
        let fileURL = directory.appending(path: "\(label) \(digest).keyframe")

        do {
            if !FileManager.default.fileExists(atPath: fileURL.path) {
                try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
                try data.write(to: fileURL, options: .withoutOverwriting)
            }
            if try Data(contentsOf: fileURL) == data {
                return UnreadableSessionData(label: label, reason: "\(error)", fileURL: fileURL, defaultsKey: nil)
            }
        } catch {
            print("SessionRecovery: Failed to write \(fileURL.path): \(error)")
        }

        let key = "mac.unreadable.\(label).\(digest)"
        defaults.set(data, forKey: key)
        return UnreadableSessionData(label: label, reason: "\(error)", fileURL: nil, defaultsKey: key)
    }

    /// Decode every session that can be decoded. The error is set when any could not.
    static func decodeSessions(from data: Data) -> (sessions: [MacSession], error: Error?) {
        do {
            return (try JSONDecoder().decode([MacSession].self, from: data), nil)
        } catch {
            guard let elements = try? JSONSerialization.jsonObject(with: data) as? [Any] else {
                return ([], error)
            }
            let sessions = elements.compactMap { element -> MacSession? in
                guard JSONSerialization.isValidJSONObject(element),
                      let elementData = try? JSONSerialization.data(withJSONObject: element) else { return nil }
                return try? JSONDecoder().decode(MacSession.self, from: elementData)
            }
            return (sessions, error)
        }
    }
}
