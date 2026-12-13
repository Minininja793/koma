import Foundation
import KomaCore

/// Bridges `KomaCore.KomaIPCServer` (POSIX `AF_UNIX` JSON-RPC 2.0 at `~/Library/Caches/koma/ipc.sock`)
/// onto `@MainActor StudioModel` so `koma-mcp` agent calls update the running Studio GUI live without polling.
@MainActor
final class StudioIPCBridge {
    let socketURL: URL
    private let model: StudioModel
    private var server: KomaIPCServer?

    var isRunning: Bool {
        server?.isRunning ?? false
    }

    init(model: StudioModel, socketURL: URL = KomaIPCPaths.socketURL) {
        self.model = model
        self.socketURL = socketURL.standardizedFileURL
    }

    /// Start listening on the Unix domain socket. Safe to call multiple times.
    func start() throws {
        if let existing = server, existing.isRunning {
            model.ipcServerActive = true
            return
        }

        let targetModel = self.model
        let ipcServer = KomaIPCServer(socketURL: socketURL) { request in
            await MainActor.run {
                Self.dispatch(request: request, on: targetModel)
            }
        }
        try ipcServer.start()
        self.server = ipcServer
        model.ipcServerActive = true
    }

    /// Stop listening and unlink the socket file cleanly.
    func stop() {
        server?.stop()
        server = nil
        model.ipcServerActive = false
    }

    // MARK: - JSON-RPC 2.0 Dispatch on @MainActor

    private static func dispatch(request: IPCRequest, on model: StudioModel) -> IPCResponse {
        guard let method = request.knownMethod else {
            return IPCResponse.failure(
                id: request.id,
                code: IPCErrorObject.methodNotFoundCode,
                message: "Unknown IPC method '\(request.method)'."
            )
        }

        do {
            let result: JSONValue
            switch method {
            case .getStudioState:
                result = model.handleIPCGetStudioState()
            case .listPhotos:
                result = try model.handleIPCListPhotos(params: request.params)
            case .proposeEdit:
                result = try model.handleIPCProposeEdit(params: request.params)
            case .clearProposals:
                result = try model.handleIPCClearProposals(params: request.params)
            case .proposeBatchEdits:
                result = try model.handleIPCProposeBatchEdits(params: request.params)
            case .proposeCullingFlags:
                result = try model.handleIPCProposeCullingFlags(params: request.params)
            case .notifyPresetsChanged:
                result = model.handleIPCNotifyPresetsChanged()
            }
            return IPCResponse.success(id: request.id, result: result)
        } catch let rpcError as IPCErrorObject {
            return IPCResponse.failure(id: request.id, error: rpcError)
        } catch {
            return IPCResponse.failure(
                id: request.id,
                code: IPCErrorObject.internalErrorCode,
                message: error.localizedDescription
            )
        }
    }
}
