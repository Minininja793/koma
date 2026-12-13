import Foundation
import KomaCore
import KomaMCPLib

private func writeStderr(_ message: String) {
    try? FileHandle.standardError.write(contentsOf: Data(message.utf8))
}

private func printUsage() {
    let usage = """
    koma-mcp \(MCPStdioServer.serverVersion) — Koma Fujifilm-First Photo Studio MCP Server (stdio JSON-RPC 2.0)

    USAGE:
      koma-mcp [OPTIONS]

    OPTIONS:
      --socket <path>   Override Unix domain socket path for live GUI IPC
                        (default: \(KomaIPCPaths.socketURL.path))
      --headless        Force headless mode (do not connect to live GUI IPC socket)
      --folder <path>   Default photo folder path for headless studio state & listing
      --version         Print version and exit
      -h, --help        Show this help message and exit
    """
    writeStderr(usage + "\n")
}

struct CLIConfig {
    var socketURL: URL = KomaIPCPaths.socketURL
    var forceHeadless: Bool = false
    var defaultFolderURL: URL?
    var showHelp: Bool = false
    var showVersion: Bool = false
}

private func parseArguments(_ args: [String]) throws -> CLIConfig {
    var config = CLIConfig()
    var i = 1
    while i < args.count {
        let arg = args[i]
        switch arg {
        case "-h", "--help":
            config.showHelp = true
        case "--version":
            config.showVersion = true
        case "--headless":
            config.forceHeadless = true
        case "--socket":
            i += 1
            guard i < args.count else {
                throw NSError(
                    domain: "koma-mcp",
                    code: 2,
                    userInfo: [NSLocalizedDescriptionKey: "Missing value after --socket."]
                )
            }
            config.socketURL = URL(fileURLWithPath: args[i]).standardizedFileURL
        case "--folder":
            i += 1
            guard i < args.count else {
                throw NSError(
                    domain: "koma-mcp",
                    code: 2,
                    userInfo: [NSLocalizedDescriptionKey: "Missing value after --folder."]
                )
            }
            config.defaultFolderURL = URL(fileURLWithPath: args[i], isDirectory: true).standardizedFileURL
        default:
            throw NSError(
                domain: "koma-mcp",
                code: 2,
                userInfo: [NSLocalizedDescriptionKey: "Unknown option: \(arg)"]
            )
        }
        i += 1
    }
    return config
}

let config: CLIConfig
do {
    config = try parseArguments(CommandLine.arguments)
} catch {
    writeStderr("koma-mcp: \(error.localizedDescription)\n")
    printUsage()
    exit(2)
}

if config.showHelp {
    printUsage()
    exit(0)
}
if config.showVersion {
    try? FileHandle.standardOutput.write(
        contentsOf: Data("\(MCPStdioServer.serverName) \(MCPStdioServer.serverVersion)\n".utf8)
    )
    exit(0)
}

let service = KomaMCPService(
    socketURL: config.socketURL,
    forceHeadless: config.forceHeadless,
    defaultFolderURL: config.defaultFolderURL
)
let server = MCPStdioServer(handler: service)
await server.runStdio()
