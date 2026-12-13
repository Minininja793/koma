import Foundation
import KomaCore

// MARK: - MCP Tool Definition

/// Model Context Protocol tool descriptor returned by `tools/list`.
public struct MCPToolDefinition: Codable, Equatable, Hashable, Sendable {
    public var name: String
    public var description: String
    public var inputSchema: JSONValue

    public init(name: String, description: String, inputSchema: JSONValue) {
        self.name = name
        self.description = description
        self.inputSchema = inputSchema
    }

    public func toJSONValue() -> JSONValue {
        .object([
            "name": .string(name),
            "description": .string(description),
            "inputSchema": inputSchema,
        ])
    }
}

// MARK: - MCP Content Blocks & Tool Call Result

/// Content block returned inside a `tools/call` MCP response.
public enum MCPContentBlock: Equatable, Hashable, Sendable {
    case text(String)
    case image(dataBase64: String, mimeType: String)

    public func toJSONValue() -> JSONValue {
        switch self {
        case .text(let text):
            return .object([
                "type": .string("text"),
                "text": .string(text),
            ])
        case .image(let dataBase64, let mimeType):
            return .object([
                "type": .string("image"),
                "data": .string(dataBase64),
                "mimeType": .string(mimeType),
            ])
        }
    }
}

/// Structured result of an MCP `tools/call` invocation.
public struct MCPToolCallResult: Equatable, Hashable, Sendable {
    public var content: [MCPContentBlock]
    public var isError: Bool

    public init(content: [MCPContentBlock], isError: Bool = false) {
        self.content = content
        self.isError = isError
    }

    public static func text(_ text: String, isError: Bool = false) -> MCPToolCallResult {
        MCPToolCallResult(content: [.text(text)], isError: isError)
    }

    public static func json(_ value: JSONValue, isError: Bool = false) -> MCPToolCallResult {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let text: String
        if let data = try? encoder.encode(value), let str = String(data: data, encoding: .utf8) {
            text = str
        } else {
            text = "{}"
        }
        return MCPToolCallResult(content: [.text(text)], isError: isError)
    }

    public static func encodable<T: Encodable>(_ value: T, isError: Bool = false) throws -> MCPToolCallResult {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let data = try encoder.encode(value)
        let text = String(decoding: data, as: UTF8.self)
        return MCPToolCallResult(content: [.text(text)], isError: isError)
    }

    public static func error(_ message: String) -> MCPToolCallResult {
        let payload = JSONValue.object([
            "error": .string(message),
        ])
        return json(payload, isError: true)
    }

    public func toJSONValue() -> JSONValue {
        .object([
            "content": .array(content.map { $0.toJSONValue() }),
            "isError": .bool(isError),
        ])
    }
}

// MARK: - MCP Tool Handler Protocol

/// Pluggable tool handler backing `MCPStdioServer`.
public protocol MCPToolHandler: Sendable {
    func listTools() -> [MCPToolDefinition]
    func callTool(name: String, arguments: [String: JSONValue]) async throws -> MCPToolCallResult
}
