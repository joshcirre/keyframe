import Foundation

/// Only public AU metadata crosses devices. Plug-in state, samples and file URLs
/// are local to the iPad. Audio previews are opt-in renders of test notes.
public struct PluginSounds: Codable, Equatable, Sendable, Identifiable {
    public struct Preset: Codable, Equatable, Sendable {
        public var name: String
        public var number: Int
        public var source: String?
        public var preview: Preview?
        public var issue: String?

        public init(name: String, number: Int, source: String? = nil) {
            self.name = name
            self.number = number
            self.source = source
        }
    }

    public struct Preview: Codable, Equatable, Sendable {
        public var id: UUID
        public var peakDB: Double
        public var sustainDB: Double
        public var tailDB: Double
        public var input: String?

        public init(id: UUID, peakDB: Double, sustainDB: Double, tailDB: Double) {
            self.id = id
            self.peakDB = peakDB
            self.sustainDB = sustainDB
            self.tailDB = tailDB
        }
    }

    public struct Parameter: Codable, Equatable, Sendable {
        public var path: String
        public var name: String
        public var address: String
        public var min: Double
        public var max: Double
        public var value: Double?
        public var unit: String
        public var choices: [String]?
        public var writable: Bool
        public init(path: String, name: String, address: String, min: Double, max: Double,
                    value: Double?, unit: String, choices: [String]?, writable: Bool) {
            self.path = path
            self.name = name
            self.address = address
            self.min = min
            self.max = max
            self.value = value
            self.unit = unit
            self.choices = choices
            self.writable = writable
        }
    }

    public var formatVersion = libraryFormatVersion
    public var id = UUID()
    public var plugin: String
    public var version: String
    public var scannedAt: Date
    public var presets: [Preset]
    public var parameters: [Parameter]
    public var midiOutputs: [String]
    public var receivesMIDI: Bool
    public var latency: Double
    public var inputs: Int
    public var outputs: Int
    public var hasEditor: Bool
    public var currentPreset: String?
    public var defaultPreview: Preview?
    /// Program ids for the eight portable Keyframe sampler voices.
    public var voicePreviews: [String: Preview]?
    public var previewCount: Int?
    public var issue: String?
    /// A large catalog can use an iCloud sidecar instead of filling every nearby transfer.
    public var separate: Bool?
    public var presetCount: Int
    public var parameterCount: Int

    public init(plugin: String, version: String, presets: [Preset] = [], parameters: [Parameter] = [],
                midiOutputs: [String] = [], receivesMIDI: Bool = false, latency: Double = 0,
                inputs: Int = 0, outputs: Int = 0, hasEditor: Bool = false, currentPreset: String? = nil) {
        self.plugin = plugin
        self.version = version
        self.scannedAt = Date()
        self.presets = presets
        self.parameters = parameters
        self.midiOutputs = midiOutputs
        self.receivesMIDI = receivesMIDI
        self.latency = latency
        self.inputs = inputs
        self.outputs = outputs
        self.hasEditor = hasEditor
        self.currentPreset = currentPreset
        self.presetCount = presets.count
        self.parameterCount = parameters.count
    }

    public var rendered: Int {
        previewCount ?? presets.lazy.filter { $0.preview != nil }.count
            + (voicePreviews?.count ?? 0) + (defaultPreview == nil ? 0 : 1)
    }

    public var summary: Self {
        var copy = self
        copy.previewCount = rendered
        copy.presets = []
        copy.parameters = []
        copy.separate = true
        return copy
    }

    func containsPreview(_ id: UUID) -> Bool {
        defaultPreview?.id == id || voicePreviews?.values.contains(where: { $0.id == id }) == true
            || presets.contains(where: { $0.preview?.id == id })
    }

    public func validate(_ patch: SoundPatch) throws {
        try patch.validate(plugin: plugin)
        guard patch.voice == nil else { return }
        if let preset = patch.preset {
            let found = presets.filter { $0.name == preset && (patch.number == nil || $0.number == patch.number) }
            guard found.count == 1 else {
                throw LibraryError(found.isEmpty ? "Preset \"\(preset)\" is unavailable." : "More than one preset is named \"\(preset)\". Include its number.")
            }
        }
        for setting in patch.parameters ?? [] {
            let candidates = parameters.filter { $0.path == setting.path }
            guard candidates.count == 1, let control = candidates.first, control.writable else {
                throw LibraryError("No unique writable control at \(setting.path).")
            }
            guard setting.value >= control.min, setting.value <= control.max else {
                throw LibraryError("\(setting.path) must be between \(control.min) and \(control.max).")
            }
        }
    }
}

extension CloudFolder {
    public func previewURL(device: UUID, id: UUID) -> URL {
        directory.appending(path: "Sounds/\(device.uuidString)/\(id.uuidString).m4a")
    }

    public func savePreview(_ data: Data, device: UUID, id: UUID) throws {
        try writeData(data, to: previewURL(device: device, id: id))
    }

    public func saveSounds(_ report: PluginSounds, device: UUID) throws {
        try write(report, to: "Sounds/\(device.uuidString)/\(report.id.uuidString).json")
    }

    public func loadSounds(_ record: PluginSounds, device: UUID) throws -> PluginSounds {
        let file = directory.appending(path: "Sounds/\(device.uuidString)/\(record.id.uuidString).json")
        let report: PluginSounds = try Library.decode(try data(of: file))
        guard report.id == record.id, report.plugin == record.plugin, report.separate != true,
              report.version == record.version, report.scannedAt >= record.scannedAt.addingTimeInterval(-0.002) else {
            throw LibraryError("The sound catalog does not match this instrument. Scan it again on the iPad.")
        }
        return report
    }
}

extension CloudFolder {
    /// A clip can only be requested by its UUID in the selected instrument's
    /// report. Never accept an arbitrary file path from the Mac or a model.
    public func audition(_ id: UUID, plugin: String, device: DeviceInventory) throws -> URL {
        guard device.plugins.contains(where: { $0.id == plugin && $0.kind != .midi }),
              var report = device.sounds?.first(where: { $0.plugin == plugin }) else {
            throw LibraryError("Scan this instrument in Mac setlists → Sounds first.")
        }
        if report.separate == true { report = try loadSounds(report, device: device.id) }
        guard report.containsPreview(id) else {
            throw LibraryError("This preview does not belong to the selected plug-in.")
        }
        let file = previewURL(device: device.id, id: id)
        if let status = try? file.resourceValues(forKeys: [.ubiquitousItemDownloadingStatusKey]).ubiquitousItemDownloadingStatus,
           status != .current && status != .downloaded {
            try? FileManager.default.startDownloadingUbiquitousItem(at: file)
            throw LibraryError("The preview is downloading from iCloud Drive. Try again shortly.")
        }
        guard FileManager.default.isReadableFile(atPath: file.path) else {
            throw LibraryError("The preview hasn’t arrived yet. Check iCloud Drive or make previews again.")
        }
        _ = try Self.previewData(at: file)
        return file
    }

    static func previewData(at file: URL) throws -> Data {
        let attrs = try file.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey, .isSymbolicLinkKey])
        guard attrs.isRegularFile == true, attrs.isSymbolicLink != true,
              let count = attrs.fileSize, (20...262_144).contains(count) else {
            throw LibraryError("This isn’t a short Keyframe audio preview.")
        }
        let handle = try FileHandle(forReadingFrom: file)
        defer { try? handle.close() }
        guard let data = try handle.read(upToCount: 262_145), data.count == count else {
            throw LibraryError("The preview is unreadable. Make it again on the iPad.")
        }
        return try checkedPreview(data)
    }

    static func checkedPreview(_ data: Data) throws -> Data {
        guard (20...262_144).contains(data.count),
              data.dropFirst(4).prefix(8).elementsEqual("ftypM4A ".utf8) else {
            throw LibraryError("The preview is unreadable. Make it again on the iPad.")
        }
        return data
    }
}

/// One saved scan or one of its opt-in test clips. A paired Mac supplies
/// identifiers only. The iPad supplies the report, storage and file names.
public struct NearbySoundRequest: Codable, Sendable {
    public let plugin: String
    public let device: UUID
    public let clip: UUID?
    private let scan: UUID
    private let version: String
    private let scannedAt: Date

    public init(_ report: PluginSounds, device: UUID, clip: UUID? = nil) {
        plugin = report.plugin
        scan = report.id
        version = report.version
        scannedAt = report.scannedAt
        self.device = device
        self.clip = clip
    }

    func validate(_ report: PluginSounds) throws {
        guard report.formatVersion == libraryFormatVersion, report.separate != true,
              report.id == scan, report.plugin == plugin, report.version == version,
              abs(report.scannedAt.timeIntervalSince(scannedAt)) < 0.002 else {
            throw LibraryError("The sound catalog changed. Get a new iPad report and reopen this plug-in.")
        }
    }

    public func read(_ report: PluginSounds, in folder: CloudFolder?) throws -> NearbySoundReply {
        try validate(report)
        guard let clip else { return .catalog(report) }
        guard report.containsPreview(clip), let folder else {
            throw LibraryError("Make a preview for this sound on the iPad first.")
        }
        return .audio(try CloudFolder.previewData(at: folder.previewURL(device: device, id: clip)))
    }

    func checked(_ answer: NearbySoundReply) throws -> NearbySoundReply {
        switch (clip, answer) {
        case (nil, .catalog(let detail)):
            try validate(detail)
            return .catalog(detail)
        case (.some, .audio(let bytes)):
            return .audio(try CloudFolder.checkedPreview(bytes))
        default: throw LibraryError("The iPad sent an unexpected sound report.")
        }
    }
}

public enum NearbySoundReply: Codable, Sendable {
    case catalog(PluginSounds)
    case audio(Data)
}
