import Foundation
import KeyframeKit

let arguments = Array(CommandLine.arguments.dropFirst())
let library = Library.standard

if arguments == ["mcp"] {
    let server = MCPServer(library: library)
    while let line = readLine() {
        guard !line.isEmpty, let response = server.respond(to: Data(line.utf8)) else { continue }
        FileHandle.standardOutput.write(response + Data("\n".utf8))
    }
} else {
    do {
        print(try KeyframeCommand.run(arguments, in: library) { FileHandle.standardInput.readDataToEndOfFile() })
    } catch {
        FileHandle.standardError.write(Data("keyframe: \(error.localizedDescription)\n".utf8))
        exit(1)
    }
}
