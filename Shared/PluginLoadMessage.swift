import Foundation

/// Keep the manufacturer's advice. A bare OSStatus tells the player little
/// about the next step, and the same code can mean different things in other domains.
struct PluginLoadMessage: Equatable, Sendable {
    let detail: String
    let status: Int?

    static let skipped = PluginLoadMessage(detail: "Skipped during startup.", status: nil)
    static let disconnected = PluginLoadMessage(detail: "The plugin disconnected. Retry to reload its last saved sound.", status: nil)

    private init(detail: String, status: Int?) {
        self.detail = detail
        self.status = status
    }

    init(_ error: Error, afterRetry: Bool = false) {
        let issue = error as NSError
        guard issue.domain == NSOSStatusErrorDomain else {
            self.init(detail: error.localizedDescription, status: nil)
            return
        }
        let advice = [NSLocalizedDescriptionKey, NSLocalizedRecoverySuggestionErrorKey]
            .compactMap { (issue.userInfo[$0] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        #if os(iOS)
        let fallback = afterRetry
            ? "If the plugin’s app is installed and opens, save your session and reopen Keyframe."
            : "Check that the plugin’s app is installed and opens, then retry."
        #else
        let fallback = "Check that the Audio Unit is installed and enabled, then try again."
        #endif
        self.init(detail: advice.isEmpty ? fallback : advice.joined(separator: " "), status: issue.code)
    }

    /// Alerts have a single text field. The channel editor has room for a separate code.
    var alertText: String {
        guard let status else { return detail }
        return "\(detail) (OSStatus \(status))"
    }
}
