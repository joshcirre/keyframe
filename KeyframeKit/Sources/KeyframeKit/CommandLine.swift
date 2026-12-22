#if os(macOS)
import Foundation

/// Runs a tool from command line arguments: `save-song --title "Goodness" --bpm 63`.
public enum KeyframeCommand {
    public static func run(_ arguments: [String], in library: Library, input: () -> Data) throws -> String {
        guard let command = arguments.first, !["help", "--help", "-h"].contains(command) else {
            let name = arguments.dropFirst().first
            return try name.map { usage(of: try tool($0)) } ?? overview
        }
        let tool = try tool(command)
        if arguments.contains("--help") { return usage(of: tool) }
        return try tool.call(parse(Array(arguments.dropFirst()), for: tool, input: input), in: library)
    }

    private static func tool(_ name: String) throws -> Tool {
        guard let tool = Tool.named(name.replacingOccurrences(of: "-", with: "_")) else {
            throw LibraryError("There is no command \"\(name)\". Run keyframe help.")
        }
        return tool
    }

    private static func parse(_ arguments: [String], for tool: Tool, input: () -> Data) throws -> JSONObject {
        var result: JSONObject = [:]
        var remaining = arguments[...]
        while let argument = remaining.popFirst() {
            if argument == "-" || argument.hasPrefix("{") {
                let data = argument == "-" ? input() : Data(argument.utf8)
                guard let object = try? JSONSerialization.jsonObject(with: data) as? JSONObject else {
                    throw LibraryError("Expected a JSON object.")
                }
                result.merge(object) { $1 }
                continue
            }
            guard argument.hasPrefix("--"), let value = remaining.popFirst() else {
                throw LibraryError("Expected --name value, near \"\(argument)\".")
            }
            let name = String(argument.dropFirst(2))
            guard let field = tool.fields.first(where: { $0.name.lowercased() == name.replacingOccurrences(of: "-", with: "").lowercased() }) else {
                throw LibraryError("\(argument) is not an option. Run keyframe help \(arguments.isEmpty ? "" : tool.commandName).")
            }
            switch field.schema {
            case .string, .choice: result[field.name] = value
            default:
                guard let json = try? JSONSerialization.jsonObject(with: Data(value.utf8), options: .fragmentsAllowed) else {
                    throw LibraryError("\(argument) must be JSON, such as a number or a [list].")
                }
                result[field.name] = json
            }
        }
        return result
    }

    private static var overview: String {
        let width = Tool.all.map(\.commandName.count).max() ?? 0
        let commands = Tool.all.map { "  \($0.commandName.padding(toLength: width, withPad: " ", startingAt: 0))  \($0.summary)" }
        return """
        keyframe <command> [--option value ...]   Prints JSON
        keyframe <command> -                      Reads the options as JSON from standard input
        keyframe help <command>                   Shows the options of a command
        keyframe mcp                              Runs the MCP server on standard input and output

        \(commands.joined(separator: "\n"))
        """
    }

    private static func usage(of tool: Tool) -> String {
        let schema = (try? JSONSerialization.data(withJSONObject: tool.schema.json, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])) ?? Data()
        return "keyframe \(tool.commandName)\n\(tool.summary)\n\nOptions as JSON Schema:\n\(String(decoding: schema, as: UTF8.self))"
    }
}

extension Tool {
    var commandName: String { name.replacingOccurrences(of: "_", with: "-") }
}
#endif
