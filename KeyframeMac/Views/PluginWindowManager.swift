import SwiftUI
import AppKit
import CoreAudioKit

/// Manages floating windows for plugin UIs
class PluginWindowManager: ObservableObject {
    static let shared = PluginWindowManager()

    /// Active plugin windows keyed by a unique identifier
    private var windows: [String: NSWindow] = [:]

    /// Keep strong references to window delegates to prevent deallocation
    private var windowDelegates: [String: WindowDelegate] = [:]

    /// Editors on screen. Tracked here because a minimized window does not count as visible.
    @Published private var openEditors: Set<String> = []
    @Published private var wasEditorShownSinceClean = false

    /// Called after an editor leaves the screen, when its plugin may have been changed
    var onEditorHidden: (() -> Void)?

    private init() {}

    /// Whether a plugin could have been edited in its own window since the last save or open
    var mayHaveUnsavedEdits: Bool { wasEditorShownSinceClean || !openEditors.isEmpty }

    /// The show was just saved or opened. Editors still on screen can change it again.
    func documentIsClean() {
        wasEditorShownSinceClean = false
    }

    func editorWasShown(id: String) {
        openEditors.insert(id)
        wasEditorShownSinceClean = true
    }

    private struct EditorRequest {
        let id = UUID()
        var unavailable: (() -> Void)?
    }

    private var pending: [String: EditorRequest] = [:]
    @Published private(set) var waiting: Set<String> = []

    func openInstrumentEditor(for channel: MacChannelStrip, channelName: String, unavailable: (() -> Void)? = nil) {
        guard let instrument = channel.instrument else { unavailable?(); return }
        requestEditor(id: channel.instrumentWindowId, unavailable: unavailable,
                      load: channel.getInstrumentViewController) { [weak channel, weak instrument] in
            guard let channel, let instrument, channel.instrument === instrument else { return nil }
            return "\(channelName) - \(channel.instrumentInfo?.name ?? "Instrument")"
        }
    }

    func openEffectEditor(for channel: MacChannelStrip, effectIndex: Int, channelName: String, unavailable: (() -> Void)? = nil) {
        guard let id = channel.effectWindowId(at: effectIndex) else { return }
        requestEditor(id: id, unavailable: unavailable, load: {
            channel.getEffectViewController(at: effectIndex, completion: $0)
        }) { [weak channel] in
            guard let channel, let index = channel.effectSlots.indices.first(where: {
                channel.effectWindowId(at: $0) == id
            }) else { return nil }
            return "\(channelName) - \(channel.effectSlots[index].info.name)"
        }
    }

    private func requestEditor(
        id: String, unavailable: (() -> Void)?,
        load: (@escaping (NSViewController?) -> Void) -> Void,
        title: @escaping () -> String?
    ) {
        if let existing = windows[id] {
            existing.makeKeyAndOrderFront(nil)
            editorWasShown(id: id)
            return
        }
        // A pedal can send several values above the threshold before its release.
        if pending[id] != nil {
            if let unavailable { pending[id]?.unavailable = unavailable }
            return
        }
        let token = EditorRequest(unavailable: unavailable)
        pending[id] = token
        let requestID = token.id
        // Fast editors open without flashing the Cancel control.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { [weak self] in
            guard let self, self.pending[id]?.id == requestID else { return }
            self.waiting.insert(id)
        }
        load { [weak self] controller in
            // A release, a retry or a changed show can all precede a late AU reply.
            guard let self, let request = self.pending[id], request.id == requestID else { return }
            self.cancelOpening(id: id)
            guard let title = title() else { return }
            guard let controller else { request.unavailable?(); return }
            self.createWindow(id: id, title: title, viewController: controller)
        }
    }

    func cancelOpening(id: String) {
        pending[id] = nil
        if waiting.contains(id) { waiting.remove(id) }
    }

    private func createWindow(id: String, title: String, viewController: NSViewController) {
        // Get preferred size from the view controller or use default
        let preferredSize = viewController.preferredContentSize
        let size = preferredSize.width > 0 && preferredSize.height > 0
            ? preferredSize
            : CGSize(width: 600, height: 400)

        let window = NSWindow(
            contentRect: NSRect(origin: .zero, size: size),
            styleMask: [.titled, .closable, .resizable, .miniaturizable],
            backing: .buffered,
            defer: false
        )

        window.title = title
        window.contentViewController = viewController
        window.isReleasedWhenClosed = false
        window.center()

        // Track window closing - store delegate strongly to prevent deallocation
        // Use the hiding delegate to keep the window around
        let delegate = WindowDelegate(windowId: id, manager: self)
        windowDelegates[id] = delegate
        window.delegate = delegate

        windows[id] = window
        window.makeKeyAndOrderFront(nil)
        editorWasShown(id: id)

        print("PluginWindowManager: Opened window '\(title)'")
    }

    /// Close a plugin window (called when instrument/effect changes)
    func closeWindow(id: String) {
        cancelOpening(id: id)
        openEditors.remove(id)
        guard let window = windows[id] else { return }

        // Remove from dictionaries BEFORE calling close()
        // This allows windowShouldClose to return true (allowing actual close)
        // instead of hiding the window
        windows.removeValue(forKey: id)
        windowDelegates.removeValue(forKey: id)

        window.close()
    }

    /// Hide a plugin window while retaining its controller and state for fast reopening.
    func hideWindow(id: String) {
        cancelOpening(id: id)
        windows[id]?.orderOut(nil)

        // Save the instrument/effect state when a plugin window goes away
        // This captures any preset changes the user made in the plugin UI
        // A binding can hide an editor that is not showing, which is not an edit
        if openEditors.remove(id) != nil {
            onEditorHidden?()
        }
    }

    /// Close all windows for a channel (when channel is removed)
    func closeAllWindows(for channelId: UUID) {
        let prefix = "instrument-\(channelId)"
        let effectPrefix = "effect-\(channelId)"

        let ids = Set(windows.keys).union(pending.keys).union(openEditors)
        for id in ids where id == prefix || id.hasPrefix(effectPrefix) {
            closeWindow(id: id)
        }
    }

    /// Called when a window is about to close by the user - hide instead of destroying
    fileprivate func windowShouldClose(id: String) -> Bool {
        // Hide the window instead of closing it, so we can reopen it later
        if windows[id] != nil {
            hideWindow(id: id)
            return false  // Prevent actual close
        }
        return true
    }

    /// Actually remove a window (only called when channel is removed)
    fileprivate func windowWillClose(id: String) {
        windows.removeValue(forKey: id)
        windowDelegates.removeValue(forKey: id)
    }
}

// MARK: - Window Delegate

private class WindowDelegate: NSObject, NSWindowDelegate {
    let windowId: String
    weak var manager: PluginWindowManager?

    init(windowId: String, manager: PluginWindowManager) {
        self.windowId = windowId
        self.manager = manager
    }

    /// Intercept close to hide instead - this allows reopening the window
    func windowShouldClose(_ sender: NSWindow) -> Bool {
        return manager?.windowShouldClose(id: windowId) ?? true
    }

    func windowWillClose(_ notification: Notification) {
        manager?.windowWillClose(id: windowId)
    }
}

// MARK: - SwiftUI Integration

/// A view that shows a button to open a plugin editor
struct PluginEditorButton: View {
    let channel: MacChannelStrip
    let channelName: String
    let isInstrument: Bool
    let effectIndex: Int?

    @ObservedObject private var windowManager = PluginWindowManager.shared
    @State private var unavailable = false

    private var windowId: String? {
        isInstrument ? channel.instrumentWindowId : effectIndex.flatMap(channel.effectWindowId)
    }

    private var editorName: String {
        if isInstrument { return channel.instrumentInfo?.name ?? "instrument" }
        guard let index = effectIndex, channel.effectSlots.indices.contains(index) else { return "effect" }
        return channel.effectSlots[index].info.name
    }

    var body: some View {
        let opening = windowId.map(windowManager.waiting.contains) ?? false
        let label = opening ? "Cancel opening \(editorName) editor" : "Open \(editorName) editor"
        Button {
            if opening, let windowId {
                windowManager.cancelOpening(id: windowId)
            } else {
                openEditor()
            }
        } label: {
            Image(systemName: opening ? "xmark.circle" : "slider.horizontal.3")
                .frame(width: 16)
        }
        .help(label)
        .accessibilityLabel(label)
        .alert("No plugin editor", isPresented: $unavailable) {
            Button("OK", role: .cancel) {}
        } message: {
            Text("This Audio Unit didn’t provide an editor. You can still use its sound in the mixer.")
        }
        .disabled(isInstrument ? !channel.isInstrumentLoaded : !channel.effectSlots.indices.contains(effectIndex ?? 0) || channel.effectSlots[effectIndex ?? 0].unit == nil)
    }

    private func openEditor() {
        if isInstrument {
            windowManager.openInstrumentEditor(for: channel, channelName: channelName) { unavailable = true }
        } else if let index = effectIndex {
            windowManager.openEffectEditor(for: channel, effectIndex: index, channelName: channelName) { unavailable = true }
        }
    }
}
