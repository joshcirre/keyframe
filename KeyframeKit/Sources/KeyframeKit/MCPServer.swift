#if os(macOS)
import Foundation

/// Answers Model Context Protocol messages, one JSON object per line.
public struct MCPServer {
    private let library: Library
    private static let versions = ["2025-11-25", "2025-06-18", "2025-03-26", "2024-11-05"]

    private static let instructions = """
    Keyframe is a live-performance app. This library holds the songs and setlists that are prepared for the \
    iPad. Typical order: get_ipad and list_plugins to see which sounds exist, save_song for each song, \
    save_setlist, sync_ipad, then check_setlist and fix what it reports. If the setlist lives elsewhere, such as in \
    Planning Center, read it with that service's tools and save it here.
    """

    public init(library: Library) {
        self.library = library
    }

    /// Returns nil when nothing should be sent back.
    public func respond(to line: Data) -> Data? {
        guard let message = try? JSONSerialization.jsonObject(with: line) else {
            return send(["id": NSNull(), "error": ["code": -32700, "message": "This is not JSON."]])
        }
        guard let message = message as? JSONObject, let method = message["method"] as? String else {
            // Answers to requests are not expected, because this server makes none
            let isAnswer = (message as? JSONObject).map { $0["result"] != nil || $0["error"] != nil } ?? false
            return isAnswer ? nil : send(["id": NSNull(), "error": ["code": -32600, "message": "This is not a request."]])
        }
        guard let id = message["id"], !(id is NSNull) else { return nil }
        let parameters = message["params"] as? JSONObject ?? [:]

        switch method {
        case "initialize":
            let asked = parameters["protocolVersion"] as? String ?? ""
            return send(["id": id, "result": [
                "protocolVersion": Self.versions.contains(asked) ? asked : Self.versions[0],
                "capabilities": ["tools": JSONObject()],
                "serverInfo": ["name": "keyframe", "version": "1.1"],
                "instructions": Self.instructions
            ] as JSONObject])
        case "ping":
            return send(["id": id, "result": JSONObject()])
        case "tools/list":
            return send(["id": id, "result": ["tools": Tool.all.map { tool in
                [
                    "name": tool.name,
                    "description": tool.summary,
                    "inputSchema": tool.schema.json,
                    "annotations": [
                        "readOnlyHint": tool.effect == .reads,
                        "destructiveHint": tool.effect == .deletes,
                        "openWorldHint": false
                    ]
                ] as JSONObject
            }]])
        case "tools/call":
            guard let name = parameters["name"] as? String, let tool = Tool.named(name) else {
                return send(["id": id, "error": ["code": -32602, "message": "There is no such tool."]])
            }
            // The agent can read and fix these errors, so they are results and not protocol errors
            var text: String
            var isError = false
            do {
                text = try tool.call(parameters["arguments"] as? JSONObject ?? [:], in: library)
            } catch {
                text = error.localizedDescription
                isError = true
            }
            return send(["id": id, "result": ["content": [["type": "text", "text": text]], "isError": isError] as JSONObject])
        default:
            return send(["id": id, "error": ["code": -32601, "message": "\(method) is not supported."]])
        }
    }

    private func send(_ message: JSONObject) -> Data? {
        var message = message
        message["jsonrpc"] = "2.0"
        return try? JSONSerialization.data(withJSONObject: message, options: [.withoutEscapingSlashes])
    }
}
#endif
