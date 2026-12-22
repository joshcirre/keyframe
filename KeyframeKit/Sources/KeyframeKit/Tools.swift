#if os(macOS)
import Foundation

/// Everything an agent can do. The command line and the MCP server both run these.
public struct Tool {
    public enum Effect { case reads, writes, deletes, syncs }

    public let name: String
    public let summary: String
    public let effect: Effect
    public let fields: [Schema.Field]
    let run: (Library, JSONObject) throws -> Any

    public var schema: Schema { .object(fields, "") }

    /// Returns JSON text.
    public func call(_ arguments: JSONObject, in library: Library) throws -> String {
        try schema.check(arguments)
        // null means the same as leaving a field out, except when it clears a saved value
        CloudFolder.standard?.collectDevices(for: library)
        let result: Any
        switch effect {
        case .reads, .syncs: result = try run(library, arguments)
        case .writes, .deletes:
            result = try library.locked {
                let result = try run(library, arguments)
                // Still locked, so that another process cannot send an older version after this one
                CloudFolder.standard?.sendSetlists(of: library)
                return result
            }
        }
        let data = try JSONSerialization.data(withJSONObject: result, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
        return String(decoding: data, as: UTF8.self)
    }

    public static func named(_ name: String) -> Tool? {
        all.first { $0.name == name }
    }
}

// MARK: - Fields

private let keyText = "A key such as Bb, F#m or D minor"

private let songFields: [Schema.Field] = [
    .optional("title", .string("Song title. Required for a new song.")),
    .optional("artist", .string("Artist or writer")),
    .optional("key", .string("\(keyText). The key that is heard.")),
    .optional("playedKey", .string("The key the performer's hands play in, only if it differs from key")),
    .optional("bpm", .number("Tempo, 20 to 300")),
    .optional("timeSignature", .string("Such as 4/4 or 6/8")),
    .optional("notes", .string("Notes for the performer")),
    .optional("links", .array(.string("A link"), "Where the details came from, such as the song in Planning Center")),
    .optional("elements", .array(.object([
        .required("name", .string("Unique in this song, such as Warm pad")),
        .optional("plugin", .string("Plugin id from list_plugins. Give a plugin or a channel, not both.")),
        .optional("channel", .string("Name of an existing iPad channel from get_ipad, to reuse its sound")),
        .optional("bloomPart", .choice(BloomPart.allCases.map(\.rawValue), "The part Bloom plays on it. Leave out if the performer plays it."))
    ], ""), "The sounds this song uses. Replaces the whole list. In a song with elements, every instrument channel that none of them uses is silent, so also list what the performer plays, such as their piano. Audio inputs stay on.")),
    .optional("sections", .array(.object([
        .required("name", .string("Such as Verse 1")),
        .optional("chords", .array(.string("One chord, such as G, F#m7 or C/E"), "The progression, in order. A chord held for two bars can be listed twice.")),
        .optional("bars", .integer("Length in bars")),
        .optional("elements", .array(.object([
            .required("element", .string("Name of one of the song's elements")),
            .required("level", .number("0 is silent, 1 is full"))
        ], ""), "Elements that sound here. Any other element is silent.")),
        .optional("fadeSeconds", .number("How long elements take to reach their level, 0 to 120")),
        .optional("notes", .string("Notes for the performer"))
    ], ""), "Sections in the order they are played. Replaces the whole list."))
]

private let songReference = Schema.string("Song id or exact title")
private let setlistReference = Schema.string("Setlist id or exact name")

// MARK: - Tools

extension Tool {
    public static let all: [Tool] = [
        Tool(name: "library_status", summary: "Shows where the library is, what is in it, which iPads have sent their plugins, and files that cannot be read.", effect: .reads, fields: []) { library, _ in
            let songs = try library.songs(), setlists = try library.setlists(), devices = try library.devices()
            return [
                "folder": library.directory.path,
                "songs": songs.items.count,
                "setlists": setlists.items.count,
                "icloud": CloudFolder.standard == nil ? "not set up" : "on",
                "pairedIPads": try PairingStore.standard(for: library).all().map(\.name),
                "ipads": devices.items.map { ["name": $0.name, "publishedAt": $0.publishedAt.formatted(.iso8601), "plugins": $0.plugins.count] },
                "problems": songs.problems + setlists.problems + devices.problems
            ]
        },

        Tool(name: "list_songs", summary: "Lists songs, with their key, tempo and section names. Use get_song for everything in one song.", effect: .reads, fields: [
            .optional("query", .string("Words to find in the title, artist or notes"))
        ]) { library, arguments in
            let contents = try library.songs()
            let songs = contents.items.filter { matches(arguments["query"], [$0.title, $0.artist, $0.notes]) }
            return list("songs", songs.map(outline), contents.problems)
        },

        Tool(name: "get_song", summary: "Returns one song with all its elements and sections.", effect: .reads, fields: [
            .required("song", songReference)
        ]) { library, arguments in
            try object(find(arguments["song"], in: library.songs(), name: \.title, kind: "song"))
        },

        Tool(name: "save_song", summary: "Adds a song, or changes one if song is given. Only the fields you send change, and null clears a field. Check list_plugins or get_ipad before choosing sounds. Do not guess a key, tempo or chords: ask, or say where they came from in links.", effect: .writes, fields: [
            .optional("song", .string("Id or exact title of the song to change. Leave out to add a new one."))
        ] + songFields) { library, arguments in
            let songs = try library.songs()
            var base: JSONObject
            if let reference = arguments["song"] as? String {
                base = try object(find(reference, in: songs, name: \.title, kind: "song"))
            } else {
                guard let title = arguments["title"] as? String else { throw LibraryError("A new song needs a title.") }
                if let existing = songs.items.first(where: { isSame($0.title, title) && isSame($0.artist ?? "", arguments["artist"] as? String ?? "") }) {
                    throw LibraryError("\"\(existing.title)\" already exists. To change it, send song: \"\(existing.id.uuidString)\".")
                }
                base = try object(LibrarySong(title: title))
            }
            for (key, value) in arguments where key != "song" { base[key] = value }
            var song: LibrarySong = try decode(base)
            song.modifiedAt = Date()
            try library.save(song)
            return try object(song)
        },

        Tool(name: "delete_song", summary: "Moves a song to the Deleted folder of the library. Refused while a setlist uses it.", effect: .deletes, fields: [
            .required("song", songReference)
        ]) { library, arguments in
            let song = try find(arguments["song"], in: library.songs(), name: \.title, kind: "song")
            let setlists = try library.setlists()
            guard setlists.problems.isEmpty else {
                throw LibraryError("Some setlists cannot be read, so it is unknown whether they use this song: \(setlists.problems.joined(separator: "; "))")
            }
            let users = setlists.items.filter { $0.items.contains { $0.songID == song.id } }.map(\.name)
            guard users.isEmpty else { throw LibraryError("\"\(song.title)\" is used in: \(users.joined(separator: ", ")). Remove it there first.") }
            try library.delete(song)
            return ["deleted": song.title]
        },

        Tool(name: "list_setlists", summary: "Lists setlists, newest first.", effect: .reads, fields: []) { library, _ in
            let contents = try library.setlists()
            return list("setlists", contents.items.map { setlist in
                var result: JSONObject = ["id": setlist.id.uuidString, "name": setlist.name, "songs": setlist.items.count]
                result["date"] = setlist.date
                return result
            }, contents.problems)
        },

        Tool(name: "get_setlist", summary: "Returns one setlist with its songs in order.", effect: .reads, fields: [
            .required("setlist", setlistReference)
        ]) { library, arguments in
            try describe(find(arguments["setlist"], in: library.setlists(), name: \.name, kind: "setlist"), in: library)
        },

        Tool(name: "save_setlist", summary: "Adds a setlist, or changes one if setlist is given. Only the fields you send change, and null clears a field. Songs must already be in the library.", effect: .writes, fields: [
            .optional("setlist", .string("Id or exact name of the setlist to change. Leave out to add a new one.")),
            .optional("name", .string("Such as Sunday morning. Required for a new setlist.")),
            .optional("date", .string("The day it is played, as 2027-01-03")),
            .optional("notes", .string("Notes for the performer")),
            .optional("songs", .array(.object([
                .required("song", songReference),
                .optional("key", .string("\(keyText). Only if it differs from the song in this setlist.")),
                .optional("bpm", .number("Only if it differs from the song in this setlist")),
                .optional("notes", .string("Notes for this setlist only"))
            ], ""), "Songs in the order they are played. Replaces the whole list."))
        ]) { library, arguments in
            let setlists = try library.setlists()
            var base: JSONObject
            if let reference = arguments["setlist"] as? String {
                base = try object(find(reference, in: setlists, name: \.name, kind: "setlist"))
            } else {
                guard let name = arguments["name"] as? String else { throw LibraryError("A new setlist needs a name.") }
                if let existing = setlists.items.first(where: { isSame($0.name, name) && $0.date == arguments["date"] as? String }) {
                    throw LibraryError("\"\(existing.name)\" already exists. To change it, send setlist: \"\(existing.id.uuidString)\".")
                }
                base = try object(LibrarySetlist(name: name))
            }
            for key in ["name", "date", "notes"] {
                if let value = arguments[key] { base[key] = value }
            }
            if let value = arguments["songs"] {
                let songs = try library.songs()
                base["items"] = try (value as? [JSONObject] ?? []).map { item in
                    var item = item
                    item["songID"] = try find(item.removeValue(forKey: "song"), in: songs, name: \.title, kind: "song").id.uuidString
                    return item
                }
            }
            var setlist: LibrarySetlist = try decode(base)
            setlist.modifiedAt = Date()
            try library.save(setlist)
            return try describe(setlist, in: library)
        },

        Tool(name: "delete_setlist", summary: "Moves a setlist to the Deleted folder of the library. Its songs stay.", effect: .deletes, fields: [
            .required("setlist", setlistReference)
        ]) { library, arguments in
            let setlist = try find(arguments["setlist"], in: library.setlists(), name: \.name, kind: "setlist")
            try library.delete(setlist)
            return ["deleted": setlist.name]
        },

        Tool(name: "check_setlist", summary: "Checks every song in a setlist against the iPad: missing plugins, channels, keys, tempos and Bloom chords. It also says whether the iPad has received the latest version, and which session to open there.", effect: .reads, fields: [
            .required("setlist", setlistReference),
            .optional("ipad", .string("iPad id or name. Defaults to the one that sent its plugins last."))
        ]) { library, arguments in
            let setlist = try find(arguments["setlist"], in: library.setlists(), name: \.name, kind: "setlist")
            let device = try findDevice(arguments["ipad"], in: library)
            return try object(Readiness(setlist, songs: library.songs().items, device: device))
        },

        Tool(name: "list_plugins", summary: "Lists the plugins installed on the iPad, as last sent by the iPad.", effect: .reads, fields: [
            .optional("query", .string("Words to find in the plugin or maker name")),
            .optional("kind", .choice(DeviceInventory.Kind.allCases.map(\.rawValue), "Only this kind")),
            .optional("ipad", .string("iPad id or name. Defaults to the one that sent its plugins last."))
        ]) { library, arguments in
            let device = try requireDevice(arguments["ipad"], in: library)
            let plugins = device.plugins.filter {
                matches(arguments["query"], [$0.name, $0.manufacturer]) && (arguments["kind"] as? String ?? $0.kind.rawValue) == $0.kind.rawValue
            }
            return ["ipad": device.name, "publishedAt": device.publishedAt.formatted(.iso8601), "plugins": try plugins.map(object)]
        },

        Tool(name: "get_ipad", summary: "Returns the channels that are set up on the iPad, with the plugins on each.", effect: .reads, fields: [
            .optional("ipad", .string("iPad id or name. Defaults to the one that sent its plugins last."))
        ]) { library, arguments in
            let device = try requireDevice(arguments["ipad"], in: library)
            let names = Dictionary(device.plugins.map { ($0.id, $0.name) }, uniquingKeysWith: { first, _ in first })
            return [
                "id": device.id.uuidString,
                "name": device.name,
                "publishedAt": device.publishedAt.formatted(.iso8601),
                "receivedSetlists": (device.receipts ?? []).filter { $0.isDeleted != true }.map { ["setlist": $0.setlistID.uuidString, "session": $0.sessionName, "receivedAt": $0.receivedAt.formatted(.iso8601)] },
                "channels": device.channels.map { ["name": $0.name, "kind": $0.kind?.rawValue ?? "unknown", "plugins": $0.plugins.map { ["id": $0, "name": names[$0] ?? "Not installed"] }] as JSONObject }
            ]
        },

        Tool(name: "sync_ipad", summary: "Sends every setlist and gets the plugin list, over iCloud and to paired iPads nearby. For nearby, Keyframe must be open on the iPad.", effect: .syncs, fields: []) { library, _ in
            var result: JSONObject = [:]
            // Fails here if a file cannot be read, because then nothing can be sent either way
            _ = try library.locked { try library.package(macName: macName) }

            let pairings = PairingStore.standard(for: library)
            if try pairings.all().isEmpty {
                result["nearby"] = "No iPad is paired. Use pair_ipad."
            } else {
                do {
                    let names = try waitFor { try await NearbyClient(library: library, pairings: pairings, macName: macName).sync() }
                    result["nearby"] = names.isEmpty ? "No paired iPad was found. Open Keyframe on it, near this Mac." : "Synced with \(names.joined(separator: ", "))."
                } catch {
                    result["nearby"] = "Failed: \(error.localizedDescription)"
                }
            }

            // Last, because it can be slow or fail without internet
            if let cloud = CloudFolder.standard {
                do {
                    try library.locked { try cloud.send(library.package(macName: macName)) }
                    let devices = try cloud.devices()
                    for device in devices.items { try library.receive(device) }
                    result["icloud"] = "Setlists are in iCloud. The iPad gets them the next time Keyframe is open with internet."
                    if !devices.problems.isEmpty { result["icloudProblems"] = devices.problems }
                } catch {
                    result["icloud"] = "Failed: \(error.localizedDescription)"
                }
            } else {
                result["icloud"] = "Not set up. Open Keyframe on an iPad with the same Apple account, with iCloud Drive on."
            }
            return result
        },

        Tool(name: "pair_ipad", summary: "Pairs an iPad nearby, so that it accepts setlists from this Mac. Ask the person for the 4-character code that Keyframe shows on the iPad, under Settings › MAC SYNC › PAIR A MAC. A code works for one try.", effect: .syncs, fields: [
            .required("code", .string("The code on the iPad, such as K7PM"))
        ]) { library, arguments in
            let code = try PairingCode(arguments["code"] as? String ?? "")
            let client = NearbyClient(library: library, pairings: .standard(for: library), macName: macName)
            return ["paired": try waitFor { try await client.pair(code: code) }]
        }
    ]
}

private var macName: String {
    #if os(macOS)
    Host.current().localizedName ?? "Mac"
    #else
    "Mac"
    #endif
}

extension CloudFolder {
    /// iCloud is a convenience here: a problem with it must not fail the tool that was called.
    /// sync_ipad reports problems.
    fileprivate func collectDevices(for library: Library) {
        for device in (try? devices().items) ?? [] { try? library.receive(device) }
    }

    fileprivate func sendSetlists(of library: Library) {
        guard let package = try? library.package(macName: macName) else { return }
        try? send(package)
    }
}

/// Tools run one at a time on a thread of their own, so waiting here blocks nothing else.
private func waitFor<Value: Sendable>(_ body: @escaping @Sendable () async throws -> Value) throws -> Value {
    let done = DispatchSemaphore(value: 0)
    nonisolated(unsafe) var result: Result<Value, Error>?
    Task.detached {
        do { result = .success(try await body()) } catch { result = .failure(error) }
        done.signal()
    }
    done.wait()
    return try result!.get()
}

// MARK: - Helpers

private func isSame(_ first: String, _ second: String) -> Bool {
    first.compare(second, options: [.caseInsensitive, .diacriticInsensitive]) == .orderedSame
}

/// True when every word is somewhere in the texts.
private func matches(_ query: Any?, _ texts: [String?]) -> Bool {
    let text = texts.compactMap { $0 }.joined(separator: " ")
    return (query as? String ?? "").split(separator: " ").allSatisfy { text.localizedStandardContains($0) }
}

private func find<Item: Identifiable>(_ reference: Any?, in contents: Library.Contents<Item>, name: KeyPath<Item, String>, kind: String) throws -> Item where Item.ID == UUID {
    let reference = reference as? String ?? ""
    if let id = UUID(uuidString: reference), let item = contents.items.first(where: { $0.id == id }) { return item }

    let found = contents.items.filter { isSame($0[keyPath: name], reference) }
    guard let first = found.first else {
        let similar = contents.items.filter { matches(reference, [$0[keyPath: name]]) }.prefix(5).map { "\"\($0[keyPath: name])\"" }
        let hint = similar.isEmpty ? "" : " Similar: \(similar.joined(separator: ", "))."
        let unread = contents.problems.isEmpty ? "" : " Some files cannot be read: \(contents.problems.joined(separator: "; "))."
        throw LibraryError("There is no \(kind) \"\(reference)\"." + hint + unread)
    }
    guard found.count == 1 else {
        throw LibraryError("\(found.count) \(kind)s are called \"\(reference)\". Use an id: \(found.map(\.id.uuidString).joined(separator: ", ")).")
    }
    return first
}

private func findDevice(_ reference: Any?, in library: Library) throws -> DeviceInventory? {
    let devices = try library.devices()
    guard let reference = reference as? String else { return devices.items.first }
    return try find(reference, in: devices, name: \.name, kind: "iPad")
}

private func requireDevice(_ reference: Any?, in library: Library) throws -> DeviceInventory {
    guard let device = try findDevice(reference, in: library) else {
        throw LibraryError("No iPad has sent its plugin list yet.")
    }
    return device
}

private func object(_ value: some Encodable) throws -> JSONObject {
    guard let object = try JSONSerialization.jsonObject(with: Library.encode(value)) as? JSONObject else {
        throw LibraryError("Could not write the result.")
    }
    return object
}

private func decode<Item: Decodable>(_ object: JSONObject) throws -> Item {
    do {
        return try Library.decode(JSONSerialization.data(withJSONObject: object))
    } catch let error as DecodingError {
        throw LibraryError(Library.describe(error))
    }
}

private func list(_ name: String, _ items: [JSONObject], _ problems: [String]) -> JSONObject {
    var result: JSONObject = [name: items]
    if !problems.isEmpty { result["problems"] = problems }
    return result
}

private func outline(_ song: LibrarySong) -> JSONObject {
    var result: JSONObject = ["id": song.id.uuidString, "title": song.title, "sections": (song.sections ?? []).map(\.name)]
    result["artist"] = song.artist
    result["key"] = song.key?.name
    result["bpm"] = song.bpm
    return result
}

/// A setlist with the values that will be played, so nobody has to look up each song.
private func describe(_ setlist: LibrarySetlist, in library: Library) throws -> JSONObject {
    let songs = try library.songs().items
    var result = try object(setlist)
    result["items"] = nil
    result["songs"] = setlist.items.map { item in
        let song = songs.first { $0.id == item.songID }
        var entry: JSONObject = ["song": item.songID.uuidString, "title": song?.title ?? "Missing song"]
        entry["key"] = item.key?.name ?? song?.key?.name
        entry["bpm"] = item.bpm ?? song?.bpm
        entry["notes"] = item.notes
        return entry
    }
    return result
}
#endif
