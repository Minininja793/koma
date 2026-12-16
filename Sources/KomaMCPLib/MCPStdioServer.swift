import Darwin
import Foundation
import KomaCore

/// Pure-Swift Model Context Protocol (MCP) JSON-RPC 2.0 stdio transport server.
///
/// Supports MCP protocol revisions `2024-11-05` and `2025-03-26`, emitting compact single-line
/// JSON-RPC responses on `stdout` and writing any diagnostics strictly to `stderr`.
public final class MCPStdioServer: Sendable {
    public static let serverName = "koma-mcp"
    public static let serverVersion = "0.2.0"
    public static let supportedProtocolVersions: Set<String> = [
        "2024-11-05",
        "2025-03-26",
    ]
    public static let defaultProtocolVersion = "2025-03-26"

    public let handler: any MCPToolHandler
    public let serverName: String
    public let serverVersion: String

    public init(
        handler: any MCPToolHandler,
        serverName: String = MCPStdioServer.serverName,
        serverVersion: String = MCPStdioServer.serverVersion
    ) {
        self.handler = handler
        self.serverName = serverName
        self.serverVersion = serverVersion
    }

    /// Process a single newline-delimited JSON-RPC 2.0 input line.
    ///
    /// Returns a compact single-line JSON-RPC 2.0 response string, or `nil` for blank lines
    /// and JSON-RPC notifications (such as `notifications/initialized`).
    public func handleLine(_ line: String) async -> String? {
        let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            return nil
        }

        let request: IPCRequest
        do {
            request = try JSONDecoder().decode(IPCRequest.self, from: Data(trimmed.utf8))
        } catch {
            let errResp = IPCResponse.failure(
                id: nil,
                code: IPCErrorObject.parseErrorCode,
                message: "Parse error: \(error.localizedDescription)"
            )
            return encodeCompact(errResp)
        }

        // Notifications carry no `id` (or explicit notifications/* methods) and expect no reply.
        if request.method == "notifications/initialized"
            || request.method == "notifications/cancelled"
            || (request.id == nil && request.method.hasPrefix("notifications/"))
        {
            return nil
        }

        let response = await dispatch(request)
        if request.id == nil && response.error == nil {
            return nil
        }
        return encodeCompact(response)
    }

    /// Run the blocking newline-delimited JSON-RPC 2.0 stdio loop until `stdin` reaches EOF.
    ///
    /// Uses POSIX `read(STDIN_FILENO, ...)` rather than `FileHandle.read(upToCount:)` because
    /// Foundation's `read(upToCount:)` blocks on macOS pipes until the full byte count or EOF
    /// arrives, which would stall persistent MCP clients waiting for an `initialize` reply.
    public func runStdio() async {
        let stdout = FileHandle.standardOutput
        var buffer = Data()
        var readBuf = [UInt8](repeating: 0, count: 16384)

        while true {
            let n = readBuf.withUnsafeMutableBytes { ptr -> Int in
                guard let base = ptr.baseAddress else { return -1 }
                return Darwin.read(STDIN_FILENO, base, ptr.count)
            }
            if n < 0 {
                if errno == EINTR {
                    continue
                }
                writeStderr("koma-mcp: stdin read error (errno=\(errno))\n")
                break
            }
            if n == 0 {
                break // EOF
            }

            buffer.append(readBuf, count: n)

            while let nlIndex = buffer.firstIndex(of: 0x0A) {
                let lineData = buffer[..<nlIndex]
                buffer.removeSubrange(...nlIndex)

                let line = String(decoding: lineData, as: UTF8.self)
                if let reply = await handleLine(line) {
                    writeReply(reply, to: stdout)
                }
            }
        }

        // Flush any final unterminated line before EOF
        if !buffer.isEmpty {
            let line = String(decoding: buffer, as: UTF8.self)
            if let reply = await handleLine(line) {
                writeReply(reply, to: stdout)
            }
        }
    }

    // MARK: - Dispatch

    private func dispatch(_ request: IPCRequest) async -> IPCResponse {
        switch request.method {
        case "initialize":
            return handleInitialize(request)

        case "ping":
            return IPCResponse.success(id: request.id, result: .object([:]))

        case "tools/list":
            let tools = handler.listTools().map { $0.toJSONValue() }
            return IPCResponse.success(
                id: request.id,
                result: .object([
                    "tools": .array(tools),
                ])
            )

        case "tools/call":
            return await handleToolCall(request)

        case "resources/list":
            return IPCResponse.success(id: request.id, result: .object(["resources": .array([])]))

        case "prompts/list":
            return IPCResponse.success(id: request.id, result: .object(["prompts": .array([])]))

        default:
            return IPCResponse.failure(
                id: request.id,
                code: IPCErrorObject.methodNotFoundCode,
                message: "Method not found: \(request.method)"
            )
        }
    }

    private func handleInitialize(_ request: IPCRequest) -> IPCResponse {
        let requestedVersion = request.params?["protocolVersion"]?.stringValue
        let negotiatedVersion: String
        if let requestedVersion, Self.supportedProtocolVersions.contains(requestedVersion) {
            negotiatedVersion = requestedVersion
        } else {
            negotiatedVersion = Self.defaultProtocolVersion
        }

        let result: JSONValue = .object([
            "protocolVersion": .string(negotiatedVersion),
            "capabilities": .object([
                "tools": .object([
                    "listChanged": .bool(false),
                ]),
            ]),
            "serverInfo": .object([
                "name": .string(serverName),
                "version": .string(serverVersion),
            ]),
        ])
        return IPCResponse.success(id: request.id, result: result)
    }

    private func handleToolCall(_ request: IPCRequest) async -> IPCResponse {
        guard let params = request.params,
              let toolName = params["name"]?.stringValue,
              !toolName.isEmpty
        else {
            return IPCResponse.failure(
                id: request.id,
                code: IPCErrorObject.invalidParamsCode,
                message: "Missing required 'name' parameter in tools/call."
            )
        }

        let arguments: [String: JSONValue]
        if let rawArgs = params["arguments"] {
            guard case .object(let dict) = rawArgs else {
                return IPCResponse.failure(
                    id: request.id,
                    code: IPCErrorObject.invalidParamsCode,
                    message: "'arguments' in tools/call must be a JSON object."
                )
            }
            arguments = dict
        } else {
            arguments = [:]
        }

        do {
            let result = try await handler.callTool(name: toolName, arguments: arguments)
            return IPCResponse.success(id: request.id, result: result.toJSONValue())
        } catch let rpcError as IPCErrorObject {
            return IPCResponse.failure(id: request.id, error: rpcError)
        } catch {
            let errResult = MCPToolCallResult.error(error.localizedDescription)
            return IPCResponse.success(id: request.id, result: errResult.toJSONValue())
        }
    }

    // MARK: - Encoding & Output Helpers

    private func encodeCompact(_ response: IPCResponse) -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.withoutEscapingSlashes]
        guard let data = try? encoder.encode(response) else {
            return #"{"jsonrpc":"2.0","id":null,"error":{"code":-32603,"message":"Failed to encode JSON-RPC response"}}"#
        }
        return String(decoding: data, as: UTF8.self)
    }

    private func writeReply(_ reply: String, to stdout: FileHandle) {
        var outData = Data(reply.utf8)
        outData.append(0x0A)
        do {
            try stdout.write(contentsOf: outData)
        } catch {
            writeStderr("koma-mcp: stdout write error: \(error.localizedDescription)\n")
        }
    }

    private func writeStderr(_ message: String) {
        try? FileHandle.standardError.write(contentsOf: Data(message.utf8))
    }
}
