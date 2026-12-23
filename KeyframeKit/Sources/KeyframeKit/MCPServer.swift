#if os(macOS)
import Foundation

/// Answers Model Context Protocol messages, one JSON object per line.
public struct MCPServer {
    private let library: Library
    private static let versions = ["2025-11-25", "2025-06-18", "2025-03-26", "2024-11-05"]

    private static let instructions = """
    Keyframe is a live-performance app. This library holds the songs and setlists that are prepared for the \
    iPad. Use get_ipad, list_plugins and list_patches before choosing sounds. Use save_song for each song, \
    save_setlist, sync_ipad, then check_setlist and fix what it reports. If the setlist lives elsewhere, such as in \
    Planning Center, read it with that service's tools and save it here. For an acoustic show, assign a bloomPart \
    to each accompaniment, choose patches and use guitar on the setlist. Bloom follows the live guitar. \
    Use get_preview to listen when available. Use real AU control paths or a Keyframe sampler voice. An iPad with soundDesignVersion 0 needs an update.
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
                "serverInfo": ["name": "keyframe", "version": "1.2"],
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
            do {
                let text = try tool.call(parameters["arguments"] as? JSONObject ?? [:], in: library)
                var content: [JSONObject] = [["type": "text", "text": text]]
                if name == "get_preview",
                   let output = try JSONSerialization.jsonObject(with: Data(text.utf8)) as? JSONObject,
                   let path = output["path"] as? String {
                    // The tool resolves this from the device's catalog. No user-supplied paths.
                    let audio = try CloudFolder.previewData(at: URL(filePath: path))
                    content.append(["type": "audio", "mimeType": "audio/mp4", "data": audio.base64EncodedString()])
                }
                return send(["id": id, "result": ["content": content, "isError": false] as JSONObject])
            } catch {
                let content = [["type": "text", "text": error.localizedDescription]]
                return send(["id": id, "result": ["content": content, "isError": true] as JSONObject])
            }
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
