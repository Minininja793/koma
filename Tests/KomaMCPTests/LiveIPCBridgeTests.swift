import Foundation
import KomaCore
import KomaMCPLib
import Testing

@Suite("Live Unix Socket IPC Bridge & Headless Fallback")
struct LiveIPCBridgeTests {

    private final class RecordedRequests: @unchecked Sendable {
        private let lock = NSLock()
        private var entries: [(method: String, params: [String: JSONValue]?)] = []

        func record(method: String, params: [String: JSONValue]?) {
            lock.lock()
            entries.append((method, params))
            lock.unlock()
        }

        func methods() -> [String] {
            lock.lock()
            defer { lock.unlock() }
            return entries.map(\.method)
        }

        func lastParams(for method: String) -> [String: JSONValue]? {
            lock.lock()
            defer { lock.unlock() }
            return entries.last(where: { $0.method == method })?.params
        }
    }

    private func parseJSONText(from result: MCPToolCallResult) throws -> [String: JSONValue] {
        for block in result.content {
            if case .text(let str) = block {
                let value = try JSONDecoder().decode(JSONValue.self, from: Data(str.utf8))
                if case .object(let dict) = value {
                    return dict
                }
            }
        }
        Issue.record("Expected JSON object text block in MCPToolCallResult")
        return [:]
    }

    @Test("KomaMCPService forwards live IPC calls over Unix domain socket and falls back to headless on server stop")
    func testLiveIPCForwardingAndFallback() async throws {
        // Keep socket path well under macOS 104-byte sun_path limit
        let shortId = String(UUID().uuidString.replacingOccurrences(of: "-", with: "").prefix(8))
        let socketURL = URL(fileURLWithPath: "/tmp/koma-ipc-\(shortId).sock")
        let tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("koma-live-ipc-\(shortId)", isDirectory: true)
        let photosDir = tempRoot.appendingPathComponent("photos", isDirectory: true)
        let presetsDir = tempRoot.appendingPathComponent("presets", isDirectory: true)
        try FileManager.default.createDirectory(at: photosDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: presetsDir, withIntermediateDirectories: true)

        // Create tiny dummy valid-extension photo files in temp dir so path validation succeeds without touching raw/
        let photoA = photosDir.appendingPathComponent("frame_001.jpg").standardizedFileURL.resolvingSymlinksInPath()
        let photoB = photosDir.appendingPathComponent("frame_002.jpg").standardizedFileURL.resolvingSymlinksInPath()
        try Data([0xFF, 0xD8, 0xFF, 0xD9]).write(to: photoA)
        try Data([0xFF, 0xD8, 0xFF, 0xD9]).write(to: photoB)

        let recorder = RecordedRequests()
        let liveFolderPath = photosDir.standardizedFileURL.resolvingSymlinksInPath().path
        let activePhotoPath = photoA.path

        let server = KomaIPCServer(socketURL: socketURL) { request in
            recorder.record(method: request.method, params: request.params)
            switch request.knownMethod {
            case .getStudioState:
                return .success(id: request.id, result: .object([
                    "mode": .string("live"),
                    "open_folder": .string(liveFolderPath),
                    "active_photo": .string(activePhotoPath),
                    "selected_photos": .array([.string(activePhotoPath)]),
                ]))
            case .listPhotos:
                return .success(id: request.id, result: .object([
                    "folder_path": .string(liveFolderPath),
                    "photos": .array([
                        .object(["filename": .string("frame_001.jpg"), "path": .string(activePhotoPath)]),
                    ]),
                ]))
            case .proposeEdit:
                return .success(id: request.id, result: .object([
                    "accepted_by_gui": .bool(true),
                    "photo_path": request.params?["photo_path"] ?? .null,
                ]))
            case .clearProposals:
                return .success(id: request.id, result: .object([
                    "cleared": .bool(true),
                ]))
            case .proposeBatchEdits:
                return .success(id: request.id, result: .object([
                    "batch_id": request.params?["batch_id"] ?? .null,
                    "queued_in_gui": .bool(true),
                ]))
            case .proposeCullingFlags:
                return .success(id: request.id, result: .object([
                    "cull_suggestions_queued": .bool(true),
                ]))
            case .notifyPresetsChanged:
                return .success(id: request.id, result: .object([
                    "refreshed": .bool(true),
                ]))
            case nil:
                return .failure(
                    id: request.id,
                    code: IPCErrorObject.methodNotFoundCode,
                    message: "Unknown IPC method \(request.method)"
                )
            }
        }

        defer {
            server.stop()
            try? FileManager.default.removeItem(at: tempRoot)
        }

        try server.start()
        #expect(server.isRunning == true)

        let service = KomaMCPService(
            socketURL: socketURL,
            forceHeadless: false,
            defaultFolderURL: photosDir,
            presetStore: PresetStore(presetsDirectory: presetsDir),
            ipcTimeout: 2.0
        )
        #expect(service.ipcClient.isServerAlive() == true)

        // 1. get_studio_state -> live
        let stateRes = try await service.callTool(name: "get_studio_state", arguments: [:])
        #expect(stateRes.isError == false)
        let stateObj = try parseJSONText(from: stateRes)
        #expect(stateObj["mode"]?.stringValue == "live")
        #expect(stateObj["active_photo"]?.stringValue == activePhotoPath)

        // 2. list_photos -> forwarded over IPC
        let listRes = try await service.callTool(name: "list_photos", arguments: [:])
        #expect(listRes.isError == false)
        let listObj = try parseJSONText(from: listRes)
        #expect(listObj["mode"]?.stringValue == "live")

        // 3. propose_edit -> forwarded over IPC
        let propRes = try await service.callTool(
            name: "propose_edit",
            arguments: [
                "photo_path": .string(photoA.path),
                "title": .string("Live Warmth"),
                "rationale": .string("Warm highlights slightly."),
                "recipe_patch": .object(["white_balance": .object(["temp_shift": .double(250)])]),
            ]
        )
        #expect(propRes.isError == false)
        let propObj = try parseJSONText(from: propRes)
        #expect(propObj["mode"]?.stringValue == "live")
        #expect(propObj["accepted_by_gui"]?.boolValue == true)

        // 4. clear_proposals -> forwarded over IPC
        let clearRes = try await service.callTool(
            name: "clear_proposals",
            arguments: ["photo_path": .string(photoA.path)]
        )
        #expect(clearRes.isError == false)
        let clearObj = try parseJSONText(from: clearRes)
        #expect(clearObj["mode"]?.stringValue == "live")
        #expect(clearObj["cleared"]?.boolValue == true)

        // 5. propose_batch_edits -> forwarded over IPC
        let batchRes = try await service.callTool(
            name: "propose_batch_edits",
            arguments: [
                "photo_paths": .array([.string(photoA.path), .string(photoB.path)]),
                "title": .string("Live Batch"),
                "rationale": .string("Consistent exposure."),
                "recipe_patch": .object(["light": .object(["exposure": .double(0.3)])]),
            ]
        )
        #expect(batchRes.isError == false)
        let batchObj = try parseJSONText(from: batchRes)
        #expect(batchObj["mode"]?.stringValue == "live")
        #expect(batchObj["queued_in_gui"]?.boolValue == true)

        // 6. propose_culling_flags -> forwarded over IPC
        let cullRes = try await service.callTool(
            name: "propose_culling_flags",
            arguments: [
                "suggestions": .array([
                    .object([
                        "photo_path": .string(photoA.path),
                        "suggested_flag": .string("pick"),
                        "reason": .string("Sharp focus."),
                    ]),
                ]),
            ]
        )
        #expect(cullRes.isError == false)
        let cullObj = try parseJSONText(from: cullRes)
        #expect(cullObj["mode"]?.stringValue == "live")
        #expect(cullObj["cull_suggestions_queued"]?.boolValue == true)

        // 7. save_recipe_preset -> persists AND sends notify_presets_changed over IPC
        let presetRes = try await service.callTool(
            name: "save_recipe_preset",
            arguments: [
                "name": .string("Live Preset"),
                "recipe_patch": .object(["color": .object(["vibrance": .double(12)])]),
            ]
        )
        #expect(presetRes.isError == false)
        let presetObj = try parseJSONText(from: presetRes)
        #expect(presetObj["notified_live_gui"]?.boolValue == true)

        // Confirm every expected IPC method arrived at the server
        let seenMethods = Set(recorder.methods())
        #expect(seenMethods.contains("get_studio_state"))
        #expect(seenMethods.contains("list_photos"))
        #expect(seenMethods.contains("propose_edit"))
        #expect(seenMethods.contains("clear_proposals"))
        #expect(seenMethods.contains("propose_batch_edits"))
        #expect(seenMethods.contains("propose_culling_flags"))
        #expect(seenMethods.contains("notify_presets_changed"))

        // Stop the live IPC server -> verify seamless automatic fallback to headless mode
        server.stop()
        #expect(server.isRunning == false)
        #expect(FileManager.default.fileExists(atPath: socketURL.path) == false)
        #expect(service.ipcClient.isServerAlive() == false)

        let fallbackStateRes = try await service.callTool(name: "get_studio_state", arguments: [:])
        #expect(fallbackStateRes.isError == false)
        let fallbackState = try parseJSONText(from: fallbackStateRes)
        #expect(fallbackState["mode"]?.stringValue == "headless")
        #expect(fallbackState["open_folder"]?.stringValue == liveFolderPath)

        let fallbackListRes = try await service.callTool(name: "list_photos", arguments: [:])
        #expect(fallbackListRes.isError == false)
        let fallbackList = try parseJSONText(from: fallbackListRes)
        #expect(fallbackList["mode"]?.stringValue == "headless")
        #expect(fallbackList["total_count"]?.intValue == 2)
    }

    @Test("get_studio_state surfaces version_warning when live Koma.app reports a mismatched recipe schema revision")
    func testLiveStudioStateSchemaMismatchWarning() async throws {
        let shortId = String(UUID().uuidString.replacingOccurrences(of: "-", with: "").prefix(8))
        let socketURL = URL(fileURLWithPath: "/tmp/koma-ipc-skew-\(shortId).sock")
        let tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("koma-live-skew-\(shortId)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempRoot, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempRoot) }

        let fakeExec = tempRoot.appendingPathComponent("koma-mcp")
        try Data("exec".utf8).write(to: fakeExec)

        let futureRevision = KomaCoreVersion.recipeSchemaRevision + 1
        let server = KomaIPCServer(socketURL: socketURL) { request in
            switch request.knownMethod {
            case .getStudioState:
                return IPCResponse.success(
                    id: request.id,
                    result: .object([
                        "mode": .string("live"),
                        "open_folder": .null,
                        "active_photo": .null,
                        "selected_photos": .array([]),
                        "koma_app_version": .string("2.1.0"),
                        "app_recipe_schema_revision": .int(futureRevision),
                    ])
                )
            default:
                return IPCResponse.failure(id: request.id, code: IPCErrorObject.methodNotFoundCode, message: "Unused")
            }
        }
        try server.start()
        defer { server.stop() }

        let service = KomaMCPService(
            socketURL: socketURL,
            forceHeadless: false,
            executableURL: fakeExec
        )

        let stateRes = try await service.callTool(name: "get_studio_state", arguments: [:])
        #expect(stateRes.isError == false)
        let state = try parseJSONText(from: stateRes)
        #expect(state["mode"]?.stringValue == "live")
        #expect(state["koma_app_version"]?.stringValue == "2.1.0")
        #expect(state["app_recipe_schema_revision"]?.intValue == futureRevision)
        #expect(state["mcp_recipe_schema_revision"]?.intValue == KomaCoreVersion.recipeSchemaRevision)
        #expect(state["mcp_binary_stale"]?.boolValue == false)
        #expect(state["version_warning"]?.stringValue?.contains("mismatch") == true)
    }
}
