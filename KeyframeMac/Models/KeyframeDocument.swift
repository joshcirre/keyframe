import AppKit
import SwiftUI
import UniformTypeIdentifiers

// MARK: - Keyframe Document Type

extension UTType {
    static var keyframeSession: UTType {
        UTType(exportedAs: "com.keyframe.session")
    }
}

// MARK: - Keyframe Document

/// A document wrapper for MacSession that integrates with macOS document-based app features
struct KeyframeDocument: FileDocument {

    // MARK: - Content Types

    static var readableContentTypes: [UTType] { [.keyframeSession, .json] }
    static var writableContentTypes: [UTType] { [.keyframeSession] }

    // MARK: - Properties

    var session: MacSession

    // MARK: - Initialization

    init(session: MacSession = MacSession()) {
        self.session = session
    }

    init(configuration: ReadConfiguration) throws {
        guard let data = configuration.file.regularFileContents else {
            throw CocoaError(.fileReadCorruptFile)
        }

        try MacSession.requireSupportedVersion(data)

        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601

        do {
            session = try decoder.decode(MacSession.self, from: data).migrated()
        } catch {
            print("KeyframeDocument: Failed to decode session: \(error)")
            throw CocoaError(.fileReadCorruptFile)
        }
    }

    // MARK: - File Writing

    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601

        let data = try encoder.encode(session)
        return FileWrapper(regularFileWithContents: data)
    }
}

// MARK: - File Operations for MacSessionStore

extension MacSessionStore {

    // MARK: - Save to File

    /// Save the current session to a file. If this throws, the document is still unsaved.
    /// - Parameter url: The URL to save to
    func saveToFile(_ url: URL) throws {
        // Sync AU state before saving to file (captures instrument/effect presets)
        onSyncAUState?()

        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]

        try encoder.encode(currentSession).write(to: url, options: .atomic)
        adoptFile(url)
        isDocumentDirty = false
        print("MacSessionStore: Saved session to \(url.path)")
    }

    // MARK: - Load from File

    /// Read a session from a file without touching the current one
    static func readSession(from url: URL) throws -> MacSession {
        // Recent documents come from security-scoped bookmarks
        let isScoped = url.startAccessingSecurityScopedResource()
        defer { if isScoped { url.stopAccessingSecurityScopedResource() } }

        let data = try Data(contentsOf: url)
        return try MacSession.read(from: data)
    }

    /// Make another session the current document. It starts out unedited.
    /// - Parameter url: The file it was read from, or nil for an untitled session
    func replaceSession(_ session: MacSession, from url: URL?) {
        currentSession = session
        currentPresetIndex = nil
        currentSongId = nil
        currentSectionIndex = nil
        adoptFile(url)
        isDocumentDirty = false
        persistCurrentSession()
    }

    /// Keep access to the current file for as long as it is the current document
    private func adoptFile(_ url: URL?) {
        if url != currentFileURL || url == nil {
            scopedFileURL?.stopAccessingSecurityScopedResource()
            scopedFileURL = nil
            if let url, url.startAccessingSecurityScopedResource() {
                scopedFileURL = url
            }
        }
        currentFileURL = url
        if let url {
            addToRecentDocuments(url)
        }
    }

    // MARK: - Recent Documents

    private static let recentDocumentsKey = "mac.recentDocuments"
    private static let maxRecentDocuments = 10

    /// Get list of recent document URLs
    var recentDocuments: [URL] {
        guard let bookmarks = defaults.array(forKey: Self.recentDocumentsKey) as? [Data] else {
            return []
        }

        var urls: [URL] = []
        for bookmark in bookmarks {
            var isStale = false
            if let url = try? URL(resolvingBookmarkData: bookmark, options: .withSecurityScope, relativeTo: nil, bookmarkDataIsStale: &isStale),
               !isStale {
                urls.append(url)
            }
        }
        return urls
    }

    /// Add a URL to recent documents
    func addToRecentDocuments(_ url: URL) {
        // Get existing bookmarks
        var bookmarks = defaults.array(forKey: Self.recentDocumentsKey) as? [Data] ?? []

        // Create bookmark for new URL
        guard let newBookmark = try? url.bookmarkData(options: .withSecurityScope, includingResourceValuesForKeys: nil, relativeTo: nil) else {
            return
        }

        // Remove existing entry for this URL if present
        bookmarks.removeAll { bookmark in
            var isStale = false
            let existing = try? URL(resolvingBookmarkData: bookmark, options: .withSecurityScope, relativeTo: nil, bookmarkDataIsStale: &isStale)
            return existing?.path == url.path
        }

        // Add new bookmark at the beginning
        bookmarks.insert(newBookmark, at: 0)

        // Limit to max recent documents
        if bookmarks.count > Self.maxRecentDocuments {
            bookmarks = Array(bookmarks.prefix(Self.maxRecentDocuments))
        }

        defaults.set(bookmarks, forKey: Self.recentDocumentsKey)
    }

    /// Clear recent documents list
    func clearRecentDocuments() {
        defaults.removeObject(forKey: Self.recentDocumentsKey)
    }

    // MARK: - Document State

    /// Mark the document as dirty (has unsaved changes)
    func markDirty() {
        isDocumentDirty = true
    }
}

// MARK: - Show Dialogs

/// The questions the show controller asks. Replaceable so tests can answer them.
struct MacShowDialogs {
    enum UnsavedChoice {
        case save, discard, cancel
    }

    var confirmUnsavedChanges: (_ action: String) -> UnsavedChoice
    var chooseSaveURL: (_ suggestedName: String) -> URL?
    var chooseOpenURL: () -> URL?
    /// Files, when given, can be shown in the Finder
    var reportProblem: (_ title: String, _ message: String, _ files: [URL]) -> Void

    static let appKit = MacShowDialogs(
        confirmUnsavedChanges: { action in
            let alert = NSAlert()
            alert.messageText = "Do you want to save changes to your session?"
            alert.informativeText = "Your changes will be lost if you \(action) without saving."
            alert.alertStyle = .warning
            alert.addButton(withTitle: "Save")
            alert.addButton(withTitle: "Don't Save")
            alert.addButton(withTitle: "Cancel")

            switch alert.runModal() {
            case .alertFirstButtonReturn: return .save
            case .alertSecondButtonReturn: return .discard
            default: return .cancel
            }
        },
        chooseSaveURL: { suggestedName in
            let panel = NSSavePanel()
            panel.allowedContentTypes = [.keyframeSession]
            panel.nameFieldStringValue = suggestedName
            panel.message = "Save your Keyframe session"
            return panel.runModal() == .OK ? panel.url : nil
        },
        chooseOpenURL: {
            let panel = NSOpenPanel()
            panel.allowedContentTypes = [.keyframeSession, .json]
            panel.allowsMultipleSelection = false
            panel.canChooseDirectories = false
            panel.message = "Select a Keyframe session to open"
            return panel.runModal() == .OK ? panel.url : nil
        },
        reportProblem: { title, message, files in
            let alert = NSAlert()
            alert.messageText = title
            alert.informativeText = message
            alert.alertStyle = .warning
            alert.addButton(withTitle: "OK")
            if !files.isEmpty {
                alert.addButton(withTitle: "Show in Finder")
            }
            if alert.runModal() == .alertSecondButtonReturn {
                NSWorkspace.shared.activateFileViewerSelecting(files)
            }
        }
    )
}

// MARK: - Show Controller

/// Every path that saves, opens or replaces the show goes through here, so the document and
/// the audio engine always change together.
final class MacShowController {
    static let shared = MacShowController(
        store: .shared,
        audioEngine: .shared,
        midiEngine: .shared,
        dialogs: .appKit
    )

    private let store: MacSessionStore
    private let audioEngine: MacAudioEngine
    private let midiEngine: MacMIDIEngine
    private let dialogs: MacShowDialogs

    /// Called when a show has been put in place, for updating connected devices
    var onShowRestored: (() -> Void)?
    var onMixerChanged: (() -> Void)?

    private var hasRestoredAtLaunch = false
    private var isConfiguringChannels = false

    init(store: MacSessionStore, audioEngine: MacAudioEngine, midiEngine: MacMIDIEngine, dialogs: MacShowDialogs) {
        self.store = store
        self.audioEngine = audioEngine
        self.midiEngine = midiEngine
        self.dialogs = dialogs

        midiEngine.setAudioEngine(audioEngine)
        midiEngine.setSessionStore(store)

        // Captures channel state and instrument/effect presets before saving
        store.onSyncAUState = { [weak self] in
            self?.syncLiveState()
        }
        PluginWindowManager.shared.onEditorHidden = { [weak self] in
            self?.syncLiveState()
        }
        audioEngine.onChannelStateChanged = { [weak self] in
            self?.mixerChanged()
        }
        midiEngine.onSongTriggerFired = { [weak self] songId, sectionIndex in
            self?.activateSection(songId: songId, sectionIndex: sectionIndex)
        }
    }

    // MARK: - Live State

    private func syncLiveState() {
        store.currentSession.captureLiveState(from: audioEngine.channelStrips)

        // Also persist to UserDefaults for recovery after force-quit/crash
        store.saveCurrentSession()
    }

    private func mixerChanged() {
        guard !isConfiguringChannels else { return }
        store.currentSession.captureMixerState(from: audioEngine.channelStrips)
        if !store.suppressBroadcast {
            store.saveCurrentSession()
            onMixerChanged?()
        }
    }

    // MARK: - Restoring

    /// Put the stored session in place. The window can appear more than once; this runs once.
    func restoreAtLaunch() {
        guard !hasRestoredAtLaunch else { return }
        hasRestoredAtLaunch = true

        restoreShow()

        guard !store.unreadableData.isEmpty else { return }
        let files = store.unreadableData.compactMap(\.fileURL)
        let labels = store.unreadableData
            .map { $0.label + ($0.isFromNewerVersion ? " (made with a newer version of Keyframe)" : "") }
            .joined(separator: ", ")
        dialogs.reportProblem(
            "Some saved sessions could not be read",
            "Keyframe could not read: \(labels). The original data has been kept and will not be overwritten."
                + (files.isEmpty ? "" : "\n\n" + files.map(\.path).joined(separator: "\n")),
            files
        )
    }

    private func restoreShow() {
        let session = store.currentSession

        isConfiguringChannels = true
        audioEngine.restoreChannels(from: session.channels) { [weak self] in
            guard let self else { return }
            // Delay to let audio graph and plugins fully initialize
            // Heavy plugins like Analog Lab V need time to settle
            let hasPlugins = session.channels.contains { $0.instrument != nil || !$0.effects.isEmpty }
            self.startEngine(after: hasPlugins ? 0.5 : 0)
        }
        isConfiguringChannels = false

        let wasSuppressingBroadcasts = store.suppressBroadcast
        store.suppressBroadcast = true
        audioEngine.masterVolume = session.masterVolume
        store.suppressBroadcast = wasSuppressingBroadcasts

        midiEngine.loadMappings(from: session)
        onShowRestored?()

        print("MacShowController: Session '\(session.name)' restored with \(session.channels.count) channels, \(session.midiMappings.count) mappings")
    }

    private var startToken = UUID()

    private func startEngine(after delay: TimeInterval) {
        guard delay > 0 else {
            audioEngine.start()
            return
        }
        let token = startToken
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
            guard let self, self.startToken == token else { return }
            self.audioEngine.start()
        }
    }

    /// Stop the current show completely, then put another in its place
    private func replaceShow(with session: MacSession, from url: URL?) {
        startToken = UUID()
        midiEngine.resetNotes()
        audioEngine.unloadBackingTrack()
        audioEngine.stop()

        // Cleared first: nothing from the old channels may reach the new session
        audioEngine.removeAllChannels()
        store.replaceSession(session, from: url)
        PluginWindowManager.shared.documentIsClean()
        restoreShow()
    }

    // MARK: - Document Commands

    func newShow() {
        guard resolveUnsavedChanges(before: "create a new session") else { return }
        replaceShow(with: MacSession(), from: nil)
    }

    func openShow() {
        guard resolveUnsavedChanges(before: "open another session"),
              let url = dialogs.chooseOpenURL() else { return }
        load(url)
    }

    func openRecentShow(_ url: URL) {
        guard resolveUnsavedChanges(before: "open another session") else { return }
        load(url)
    }

    private func load(_ url: URL) {
        let session: MacSession
        do {
            session = try MacSessionStore.readSession(from: url)
        } catch {
            print("MacShowController: Failed to open \(url.path): \(error)")
            dialogs.reportProblem(
                "“\(url.lastPathComponent)” could not be opened",
                "\(error.localizedDescription)\n\nYour current session has not been changed.",
                []
            )
            return
        }
        replaceShow(with: session, from: url)
    }

    /// Save to the current file, or ask for one. Returns true only when the file was written.
    @discardableResult
    func save() -> Bool {
        guard let url = store.currentFileURL else { return saveAs() }
        return write(to: url)
    }

    @discardableResult
    func saveAs() -> Bool {
        let name = store.currentSession.name
        guard let url = dialogs.chooseSaveURL(name.isEmpty ? "Untitled Session" : name) else { return false }

        // Update session name from filename if default
        if name == "Untitled Session" {
            store.currentSession.name = url.deletingPathExtension().lastPathComponent
        }
        let isSaved = write(to: url)
        if !isSaved {
            store.currentSession.name = name
        }
        return isSaved
    }

    private func write(to url: URL) -> Bool {
        do {
            try store.saveToFile(url)
            PluginWindowManager.shared.documentIsClean()
            return true
        } catch {
            print("MacShowController: Failed to save \(url.path): \(error)")
            dialogs.reportProblem(
                "“\(url.lastPathComponent)” could not be saved",
                "\(error.localizedDescription)\n\nYour changes are still open in Keyframe. Try saving somewhere else.",
                []
            )
            return false
        }
    }

    /// Returns true when it is safe to discard the current show: nothing is unsaved, the
    /// save succeeded, or the user chose to lose the changes.
    func resolveUnsavedChanges(before action: String) -> Bool {
        // Plugins do not say when they were edited, and their saved state can differ without
        // an edit, so an editor that was on screen counts as one. Syncing marks the document.
        if PluginWindowManager.shared.mayHaveUnsavedEdits {
            syncLiveState()
        }
        guard store.isDocumentDirty else { return true }

        switch dialogs.confirmUnsavedChanges(action) {
        case .save: return save()
        case .discard: return true
        case .cancel: return false
        }
    }

    // MARK: - Editing

    /// Remove a channel's instrument from the show, whether or not it is loaded
    func removeInstrument(from channel: MacChannelStrip) {
        channel.unloadInstrument()
        guard let index = store.currentSession.channels.firstIndex(where: { $0.id == channel.id }) else { return }
        store.currentSession.channels[index].instrument = nil
        store.saveCurrentSession()
    }

    // MARK: - Song Triggers

    /// Select a song section from a MIDI trigger, whether or not the song grid is open
    func activateSection(songId: UUID, sectionIndex: Int?) {
        guard let song = store.currentSession.songs.first(where: { $0.id == songId }) else { return }

        let previousSongId = store.currentSongId
        store.currentSongId = songId
        store.currentSectionIndex = sectionIndex ?? (song.sections.isEmpty ? nil : 0)

        // Apply song-level settings if song changed (BPM and key only)
        if previousSongId != songId {
            if let bpm = song.bpm {
                audioEngine.setTempo(bpm)
                midiEngine.currentBPM = Int(bpm)
                midiEngine.sendTapTempo(bpm: Int(bpm))
            }
            if let scale = song.scale, let rootNote = song.rootNote {
                midiEngine.currentRootNote = rootNote.midiValue
                midiEngine.currentScaleType = scale
            }
            // NOTE: External MIDI is now section-level only
        }

        // Apply section settings (includes external MIDI)
        let actualSectionIndex = sectionIndex ?? 0
        if song.sections.indices.contains(actualSectionIndex) {
            let section = song.sections[actualSectionIndex]
            audioEngine.applyChannelStates(section.channelStates)
            midiEngine.sendExternalMIDIMessages(section.externalMIDIMessages)
        }

        print("MacShowController: MIDI triggered song '\(song.name)'\(sectionIndex.map { " section \($0 + 1)" } ?? "")")
    }
}
