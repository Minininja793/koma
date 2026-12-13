import Foundation

/// Standard Unix domain socket paths for live GUI <-> MCP bridge communication.
public enum KomaIPCPaths {
    public static var cacheDirectoryURL: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Caches/koma", isDirectory: true)
    }

    public static var socketURL: URL {
        cacheDirectoryURL.appendingPathComponent("ipc.sock", isDirectory: false)
    }
}

/// Supported JSON-RPC 2.0 IPC methods between Koma Studio GUI and MCP server.
public enum IPCMethod: String, CaseIterable, Codable, Hashable, Sendable {
    case getStudioState = "get_studio_state"
    case listPhotos = "list_photos"
    case proposeEdit = "propose_edit"
    case clearProposals = "clear_proposals"
    case proposeBatchEdits = "propose_batch_edits"
    case proposeCullingFlags = "propose_culling_flags"
    case notifyPresetsChanged = "notify_presets_changed"
}

/// JSON-RPC 2.0 error object.
public struct IPCErrorObject: Codable, Equatable, Hashable, Sendable, Error, LocalizedError {
    public static let parseErrorCode = -32700
    public static let invalidRequestCode = -32600
    public static let methodNotFoundCode = -32601
    public static let invalidParamsCode = -32602
    public static let internalErrorCode = -32603

    public var code: Int
    public var message: String
    public var data: JSONValue?

    enum CodingKeys: String, CodingKey {
        case code
        case message
        case data
    }

    public init(code: Int, message: String, data: JSONValue? = nil) {
        self.code = code
        self.message = message
        self.data = data
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(code, forKey: .code)
        try container.encode(message, forKey: .message)
        try container.encodeIfPresent(data, forKey: .data)
    }

    public var errorDescription: String? {
        "JSON-RPC Error \(code): \(message)"
    }
}

/// JSON-RPC 2.0 request envelope.
public struct IPCRequest: Codable, Equatable, Hashable, Sendable {
    public var jsonrpc: String
    public var id: JSONValue?
    public var method: String
    public var params: [String: JSONValue]?

    enum CodingKeys: String, CodingKey {
        case jsonrpc
        case id
        case method
        case params
    }

    public init(
        jsonrpc: String = "2.0",
        id: JSONValue? = nil,
        method: String,
        params: [String: JSONValue]? = nil
    ) {
        self.jsonrpc = jsonrpc
        self.id = id
        self.method = method
        self.params = params
    }

    public init(
        jsonrpc: String = "2.0",
        id: JSONValue? = nil,
        method: IPCMethod,
        params: [String: JSONValue]? = nil
    ) {
        self.jsonrpc = jsonrpc
        self.id = id
        self.method = method.rawValue
        self.params = params
    }

    public var knownMethod: IPCMethod? {
        IPCMethod(rawValue: method)
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.jsonrpc = try decodeOrDefault(String.self, forKey: .jsonrpc, in: container, default: "2.0")
        self.id = try container.decodeIfPresent(JSONValue.self, forKey: .id)
        self.method = try container.decode(String.self, forKey: .method)
        self.params = try container.decodeIfPresent([String: JSONValue].self, forKey: .params)
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(jsonrpc, forKey: .jsonrpc)
        try container.encodeIfPresent(id, forKey: .id)
        try container.encode(method, forKey: .method)
        try container.encodeIfPresent(params, forKey: .params)
    }
}

/// JSON-RPC 2.0 response envelope.
public struct IPCResponse: Codable, Equatable, Hashable, Sendable {
    public var jsonrpc: String
    public var id: JSONValue?
    public var result: JSONValue?
    public var error: IPCErrorObject?

    enum CodingKeys: String, CodingKey {
        case jsonrpc
        case id
        case result
        case error
    }

    public init(
        jsonrpc: String = "2.0",
        id: JSONValue? = nil,
        result: JSONValue? = nil,
        error: IPCErrorObject? = nil
    ) {
        self.jsonrpc = jsonrpc
        self.id = id
        self.result = result
        self.error = error
    }

    public static func success(id: JSONValue?, result: JSONValue) -> IPCResponse {
        IPCResponse(jsonrpc: "2.0", id: id, result: result, error: nil)
    }

    public static func failure(id: JSONValue?, error: IPCErrorObject) -> IPCResponse {
        IPCResponse(jsonrpc: "2.0", id: id, result: nil, error: error)
    }

    public static func failure(
        id: JSONValue?,
        code: Int,
        message: String,
        data: JSONValue? = nil
    ) -> IPCResponse {
        IPCResponse(
            jsonrpc: "2.0",
            id: id,
            result: nil,
            error: IPCErrorObject(code: code, message: message, data: data)
        )
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.jsonrpc = try decodeOrDefault(String.self, forKey: .jsonrpc, in: container, default: "2.0")
        if container.contains(.id) {
            self.id = try container.decode(JSONValue.self, forKey: .id)
            if self.id == .null {
                self.id = nil
            }
        } else {
            self.id = nil
        }
        if container.contains(.result) {
            self.result = try container.decode(JSONValue.self, forKey: .result)
        } else {
            self.result = nil
        }
        self.error = try container.decodeIfPresent(IPCErrorObject.self, forKey: .error)
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(jsonrpc, forKey: .jsonrpc)
        if let id {
            try container.encode(id, forKey: .id)
        } else {
            try container.encodeNil(forKey: .id)
        }
        if let error {
            try container.encode(error, forKey: .error)
        } else if let result {
            try container.encode(result, forKey: .result)
        }
    }
}
