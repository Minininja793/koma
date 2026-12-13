import Foundation
import KomaCore
import KomaMCPLib
import Testing

@Suite("MCP JSON-RPC 2.0 Protocol")
struct MCPProtocolTests {

    private static let expectedToolNames: Set<String> = [
        "get_studio_state",
        "list_photos",
        "get_photo_metadata",
        "get_photo_analysis",
        "render_photo_preview",
        "propose_edit",
        "clear_proposals",
        "list_film_profiles",
        "save_recipe_preset",
        "propose_batch_edits",
        "propose_culling_flags",
        "export_photos",
    ]

    private func makeServer() -> MCPStdioServer {
        let service = KomaMCPService(
            socketURL: URL(fileURLWithPath: "/tmp/koma-nonexistent-\(UUID().uuidString.prefix(8)).sock"),
            forceHeadless: true
        )
        return MCPStdioServer(handler: service)
    }

    private func decodeResponse(_ line: String) throws -> IPCResponse {
        try JSONDecoder().decode(IPCResponse.self, from: Data(line.utf8))
    }

    @Test("initialize negotiates both 2024-11-05 and 2025-03-26 protocol versions")
    func testInitializeProtocolVersions() async throws {
        let server = makeServer()

        for version in ["2024-11-05", "2025-03-26"] {
            let req = #"{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"\#(version)","capabilities":{},"clientInfo":{"name":"test-client","version":"1.0"}}}"#
            let replyLine = try #require(await server.handleLine(req))
            #expect(!replyLine.contains("\n"))

            let resp = try decodeResponse(replyLine)
            #expect(resp.error == nil)
            #expect(resp.id == .int(1))
            let result = try #require(resp.result?.objectValue)
            #expect(result["protocolVersion"]?.stringValue == version)

            let caps = try #require(result["capabilities"]?.objectValue)
            let toolsCap = try #require(caps["tools"]?.objectValue)
            #expect(toolsCap["listChanged"]?.boolValue == false)

            let info = try #require(result["serverInfo"]?.objectValue)
            #expect(info["name"]?.stringValue == "koma-mcp")
            #expect(info["version"]?.stringValue == "0.2.0")
        }
    }

    @Test("notifications/initialized produces no reply and ping returns empty object")
    func testNotificationsAndPing() async throws {
        let server = makeServer()

        let notif = #"{"jsonrpc":"2.0","method":"notifications/initialized"}"#
        let notifReply = await server.handleLine(notif)
        #expect(notifReply == nil)

        let blankReply = await server.handleLine("   \t  ")
        #expect(blankReply == nil)

        let pingReq = #"{"jsonrpc":"2.0","id":"p-1","method":"ping"}"#
        let pingLine = try #require(await server.handleLine(pingReq))
        let pingResp = try decodeResponse(pingLine)
        #expect(pingResp.error == nil)
        #expect(pingResp.id == .string("p-1"))
        #expect(pingResp.result == .object([:]))
    }

    @Test("tools/list exposes all 12 spec §7.2 tools with valid JSON object schemas")
    func testToolsListMatchesSpec() async throws {
        let server = makeServer()
        let req = #"{"jsonrpc":"2.0","id":2,"method":"tools/list","params":{}}"#
        let replyLine = try #require(await server.handleLine(req))
        let resp = try decodeResponse(replyLine)
        #expect(resp.error == nil)

        let result = try #require(resp.result?.objectValue)
        let tools = try #require(result["tools"]?.arrayValue)
        #expect(tools.count == 12)

        var seenNames: Set<String> = []
        for toolVal in tools {
            let toolObj = try #require(toolVal.objectValue)
            let name = try #require(toolObj["name"]?.stringValue)
            let desc = try #require(toolObj["description"]?.stringValue)
            #expect(!desc.isEmpty)

            let schema = try #require(toolObj["inputSchema"]?.objectValue)
            #expect(schema["type"]?.stringValue == "object")
            #expect(schema["properties"]?.objectValue != nil)

            seenNames.insert(name)
        }

        #expect(seenNames == Self.expectedToolNames)
    }

    @Test("Unknown method returns -32601, invalid JSON returns -32700, and unknown tool returns isError=true")
    func testErrorHandling() async throws {
        let server = makeServer()

        // Unknown JSON-RPC method -> -32601
        let badMethodReq = #"{"jsonrpc":"2.0","id":9,"method":"koma/does_not_exist"}"#
        let badMethodLine = try #require(await server.handleLine(badMethodReq))
        let badMethodResp = try decodeResponse(badMethodLine)
        #expect(badMethodResp.result == nil)
        #expect(badMethodResp.error?.code == IPCErrorObject.methodNotFoundCode)

        // Malformed JSON -> -32700
        let malformedLine = try #require(await server.handleLine("{not valid json"))
        let malformedResp = try decodeResponse(malformedLine)
        #expect(malformedResp.error?.code == IPCErrorObject.parseErrorCode)

        // Unknown tool -> MCP tool call result with isError = true
        let badToolReq = #"{"jsonrpc":"2.0","id":10,"method":"tools/call","params":{"name":"nonexistent_tool","arguments":{}}}"#
        let badToolLine = try #require(await server.handleLine(badToolReq))
        let badToolResp = try decodeResponse(badToolLine)
        #expect(badToolResp.error == nil)
        let toolResult = try #require(badToolResp.result?.objectValue)
        #expect(toolResult["isError"]?.boolValue == true)
        let content = try #require(toolResult["content"]?.arrayValue)
        #expect(!content.isEmpty)
    }
}
