import CoreGraphics
import Darwin
import Foundation
import ImageIO
import KomaCore
import KomaMetal
import Metal
import MetalPerformanceShaders
import UniformTypeIdentifiers

/// Core Koma MCP service implementing all 12 tools (`specification.md` §7.2) with automatic
/// Live GUI Unix-socket IPC forwarding and seamless Headless GPU/Sidecar fallback.
public final class KomaMCPService: MCPToolHandler, @unchecked Sendable {
    public let socketURL: URL
    public let forceHeadless: Bool
    public let defaultFolderURL: URL?
    public let sidecarStore: SidecarStore
    public let presetStore: PresetStore
    public let lutRegistry: LutRegistry
    public let ipcClient: KomaIPCClient

    private struct GPUResources {
        let engine: MetalRenderEngine
        let decoder: ImageDecoder
        let analyzer: PhotoAnalyzer
        let exporter: ImageExporter
    }

    private struct ExecutableIdentity: Sendable {
        let path: String
        let dev: dev_t
        let ino: ino_t
        let mtimeSec: Int
        let mtimeNsec: Int

        static func capture(url: URL?) -> ExecutableIdentity? {
            let resolvedURL: URL?
            if let url {
                resolvedURL = url.standardizedFileURL.resolvingSymlinksInPath()
            } else if let bundleExec = Bundle.main.executableURL {
                resolvedURL = bundleExec.standardizedFileURL.resolvingSymlinksInPath()
            } else if let arg0 = CommandLine.arguments.first, !arg0.isEmpty {
                resolvedURL = URL(fileURLWithPath: arg0).standardizedFileURL.resolvingSymlinksInPath()
            } else {
                resolvedURL = nil
            }
            guard let targetPath = resolvedURL?.path else { return nil }
            var st = Darwin.stat()
            guard Darwin.lstat(targetPath, &st) == 0 else { return nil }
            return ExecutableIdentity(
                path: targetPath,
                dev: st.st_dev,
                ino: st.st_ino,
                mtimeSec: st.st_mtimespec.tv_sec,
                mtimeNsec: st.st_mtimespec.tv_nsec
            )
        }

        func isStale() -> Bool {
            var st = Darwin.stat()
            guard Darwin.lstat(path, &st) == 0 else { return true }
            return st.st_dev != dev
                || st.st_ino != ino
                || st.st_mtimespec.tv_sec != mtimeSec
                || st.st_mtimespec.tv_nsec != mtimeNsec
        }
    }

    private let executableIdentity: ExecutableIdentity?
    private let gpuLock = NSLock()
    private var cachedGPU: GPUResources?

    public init(
        socketURL: URL = KomaIPCPaths.socketURL,
        forceHeadless: Bool = false,
        defaultFolderURL: URL? = nil,
        presetStore: PresetStore = PresetStore(),
        lutRegistry: LutRegistry = LutRegistry(),
        ipcTimeout: TimeInterval = 2.0,
        executableURL: URL? = nil
    ) {
        self.socketURL = socketURL.standardizedFileURL
        self.forceHeadless = forceHeadless
        self.defaultFolderURL = defaultFolderURL?.standardizedFileURL.resolvingSymlinksInPath()
        self.sidecarStore = SidecarStore()
        self.presetStore = presetStore
        self.lutRegistry = lutRegistry
        self.ipcClient = KomaIPCClient(socketURL: self.socketURL, timeout: ipcTimeout)
        self.executableIdentity = ExecutableIdentity.capture(url: executableURL)
    }

    // MARK: - MCPToolHandler

    public func listTools() -> [MCPToolDefinition] {
        KomaMCPTools.allDefinitions
    }

    public func callTool(
        name: String,
        arguments: [String: JSONValue]
    ) async throws -> MCPToolCallResult {
        do {
            switch name {
            case KomaMCPTools.Name.getStudioState:
                return try handleGetStudioState()
            case KomaMCPTools.Name.listPhotos:
                return try handleListPhotos(arguments)
            case KomaMCPTools.Name.getPhotoMetadata:
                return try handleGetPhotoMetadata(arguments)
            case KomaMCPTools.Name.getPhotoAnalysis:
                return try handleGetPhotoAnalysis(arguments)
            case KomaMCPTools.Name.renderPhotoPreview:
                return try handleRenderPhotoPreview(arguments)
            case KomaMCPTools.Name.proposeEdit:
                return try handleProposeEdit(arguments)
            case KomaMCPTools.Name.clearProposals:
                return try handleClearProposals(arguments)
            case KomaMCPTools.Name.listFilmProfiles:
                return try handleListFilmProfiles()
            case KomaMCPTools.Name.saveRecipePreset:
                return try handleSaveRecipePreset(arguments)
            case KomaMCPTools.Name.proposeBatchEdits:
                return try handleProposeBatchEdits(arguments)
            case KomaMCPTools.Name.proposeCullingFlags:
                return try handleProposeCullingFlags(arguments)
            case KomaMCPTools.Name.exportPhotos:
                return try handleExportPhotos(arguments)
            default:
                throw KomaMCPToolError.unknownTool(name)
            }
        } catch let err as KomaMCPToolError {
            return .error(err.localizedDescription)
        } catch let err as KomaMetalError {
            return .error(err.localizedDescription)
        } catch let err as KomaValidationError {
            return .error(err.localizedDescription)
        } catch let err as SidecarStoreError {
            return .error(err.localizedDescription)
        } catch let err as FujiExifError {
            return .error(err.localizedDescription)
        } catch let err as KomaIPCError {
            return .error(err.localizedDescription)
        }
    }

    // MARK: - 1. get_studio_state

    private func handleGetStudioState() throws -> MCPToolCallResult {
        if let liveResult = try tryLiveIPC(method: .getStudioState, params: nil) {
            return .json(enrichStudioStateWithVersionInfo(ensuringMode("live", in: liveResult)))
        }

        let payload: JSONValue = .object([
            "mode": .string("headless"),
            "open_folder": defaultFolderURL.map { .string($0.path) } ?? .null,
            "active_photo": .null,
            "selected_photos": .array([]),
        ])
        return .json(enrichStudioStateWithVersionInfo(payload))
    }

    private func enrichStudioStateWithVersionInfo(_ value: JSONValue) -> JSONValue {
        var dict: [String: JSONValue]
        if case .object(let existing) = value {
            dict = existing
        } else {
            dict = ["result": value]
        }

        let stale = executableIdentity?.isStale() ?? false
        let mcpRevision = KomaCoreVersion.recipeSchemaRevision
        dict["koma_mcp_version"] = .string(MCPStdioServer.serverVersion)
        dict["mcp_recipe_schema_revision"] = .int(mcpRevision)
        dict["mcp_binary_stale"] = .bool(stale)

        var warnings: [String] = []
        if stale {
            warnings.append("koma-mcp binary on disk was updated since this server process started; reload the Koma MCP server.")
        }
        if let appRevision = dict["app_recipe_schema_revision"]?.intValue, appRevision != mcpRevision {
            warnings.append("Recipe schema revision mismatch: Koma.app is rev \(appRevision), koma-mcp is rev \(mcpRevision); reload the Koma MCP server.")
        }
        if !warnings.isEmpty {
            dict["version_warning"] = .string(warnings.joined(separator: " "))
        }

        return .object(dict)
    }

    // MARK: - 2. list_photos

    private func handleListPhotos(_ args: [String: JSONValue]) throws -> MCPToolCallResult {
        let explicitFolderPath = try KomaMCPTools.optionalString("folder_path", in: args)
        let fileTypeFilter = try KomaMCPTools.optionalString("file_type", in: args)?.lowercased()
        let minRating = try KomaMCPTools.optionalInt("min_rating", in: args)
        let flagFilter = try KomaMCPTools.optionalString("flag", in: args)?.lowercased()
        let hasProposalsFilter = try KomaMCPTools.optionalBool("has_proposals", in: args)

        if let minRating, !(0...5).contains(minRating) {
            throw KomaMCPToolError.invalidArgument(name: "min_rating", reason: "Expected integer in 0...5.")
        }
        if let fileTypeFilter, !["all", "raw", "raster"].contains(fileTypeFilter) {
            throw KomaMCPToolError.invalidArgument(name: "file_type", reason: "Expected 'all', 'raw', or 'raster'.")
        }
        if let flagFilter, !["all", "pick", "reject", "unflagged"].contains(flagFilter) {
            throw KomaMCPToolError.invalidArgument(name: "flag", reason: "Expected 'all', 'pick', 'reject', or 'unflagged'.")
        }

        // Forward over live IPC unless the caller explicitly targets a different folder than the live GUI's open folder.
        if isLiveIPCAvailable() {
            var shouldForwardToLive = true
            if let explicitFolderPath {
                if let liveState = try tryLiveIPC(method: .getStudioState, params: nil),
                   case .object(let stateObj) = liveState,
                   let liveOpenFolder = stateObj["open_folder"]?.stringValue,
                   !liveOpenFolder.isEmpty
                {
                    let reqCanonical = URL(fileURLWithPath: (explicitFolderPath as NSString).expandingTildeInPath)
                        .standardizedFileURL.resolvingSymlinksInPath().path
                    let liveCanonical = URL(fileURLWithPath: (liveOpenFolder as NSString).expandingTildeInPath)
                        .standardizedFileURL.resolvingSymlinksInPath().path
                    if reqCanonical != liveCanonical {
                        shouldForwardToLive = false
                    }
                }
            }

            if shouldForwardToLive,
               let liveResult = try tryLiveIPC(method: .listPhotos, params: args.isEmpty ? nil : args)
            {
                return .json(ensuringMode("live", in: liveResult))
            }
        }

        let targetFolder: URL
        if let explicitFolderPath {
            targetFolder = try KomaMCPTools.resolveExistingFolderURL(explicitFolderPath)
        } else if let defaultFolderURL {
            targetFolder = defaultFolderURL
        } else {
            throw KomaMCPToolError.missingArgument("folder_path")
        }

        let entries = try sidecarStore.listFolderPhotos(in: targetFolder)
        var photoObjects: [JSONValue] = []
        photoObjects.reserveCapacity(entries.count)

        for entry in entries {
            if let fileTypeFilter, fileTypeFilter != "all", entry.fileType.rawValue != fileTypeFilter {
                continue
            }
            if let minRating, entry.rating < minRating {
                continue
            }
            if let flagFilter, flagFilter != "all", entry.flag.rawValue != flagFilter {
                continue
            }
            if let hasProposalsFilter {
                let hasPending = entry.pendingProposalCount > 0
                if hasPending != hasProposalsFilter {
                    continue
                }
            }

            var cullSuggestionJSON: JSONValue = .null
            if entry.hasSidecar,
               let sc = try? sidecarStore.loadSidecar(for: URL(fileURLWithPath: entry.path)),
               let suggestion = sc.culling.agentCullSuggestion
            {
                cullSuggestionJSON = try JSONValue.fromEncodable(suggestion)
            }

            var itemObj: [String: JSONValue]
            if case .object(let encoded) = try JSONValue.fromEncodable(entry) {
                itemObj = encoded
            } else {
                itemObj = [:]
            }
            itemObj["agent_cull_suggestion"] = cullSuggestionJSON
            photoObjects.append(.object(itemObj))
        }

        return .json(.object([
            "mode": .string("headless"),
            "folder_path": .string(targetFolder.path),
            "total_count": .int(entries.count),
            "filtered_count": .int(photoObjects.count),
            "photos": .array(photoObjects),
        ]))
    }

    // MARK: - 3. get_photo_metadata

    private func handleGetPhotoMetadata(_ args: [String: JSONValue]) throws -> MCPToolCallResult {
        let photoPath = try KomaMCPTools.requiredString("photo_path", in: args)
        let photoURL = try KomaMCPTools.resolveExistingPhotoURL(photoPath)

        let metadata = try FujiExifReader.readPhotoMetadata(at: photoURL)
        let sidecar = try sidecarStore.loadSidecar(for: photoURL)

        let snapshotsSummary: [JSONValue] = sidecar.snapshots.map { snap in
            .object([
                "id": .string(snap.id),
                "name": .string(snap.name),
                "created_at": .string(snap.createdAt),
            ])
        }

        let payload: JSONValue = .object([
            "metadata": try JSONValue.fromEncodable(metadata),
            "active_recipe": try JSONValue.fromEncodable(sidecar.activeRecipe),
            "active_recipe_hash": .string(sidecar.activeRecipe.canonicalHash()),
            "culling": try JSONValue.fromEncodable(sidecar.culling),
            "pending_proposals": try JSONValue.fromEncodable(sidecar.pendingProposals),
            "snapshots": .array(snapshotsSummary),
        ])
        return .json(payload)
    }

    // MARK: - 4. get_photo_analysis

    private func handleGetPhotoAnalysis(_ args: [String: JSONValue]) throws -> MCPToolCallResult {
        let photoPath = try KomaMCPTools.requiredString("photo_path", in: args)
        let photoURL = try KomaMCPTools.resolveExistingPhotoURL(photoPath)

        let rawMaxEdge = try KomaMCPTools.optionalInt("max_long_edge", in: args) ?? 1024
        let maxLongEdge = min(max(rawMaxEdge, 128), 4096)
        let colorSpace = try KomaMCPTools.parseOutputColorSpace(
            try KomaMCPTools.optionalString("color_space", in: args),
            default: .sRGB
        )

        let effectiveRecipe = try resolveEffectiveRecipe(for: photoURL, args: args)
        let gpu = try gpuResources()

        let decoded = try gpu.decoder.decode(
            url: photoURL,
            maxLongEdge: maxLongEdge,
            lensCorrection: true
        )
        let rendered = try gpu.engine.render(
            sourceTexture: decoded.texture,
            recipe: effectiveRecipe,
            options: RenderOptions(
                outputColorSpace: colorSpace,
                pixelFormat: .rgba8Unorm,
                applyHighlightRolloff: true,
                computeHistogram: true
            )
        )
        let analysis = try gpu.analyzer.analyze(rendered: rendered, engine: gpu.engine)

        var responseObj: [String: JSONValue]
        if case .object(let encoded) = try JSONValue.fromEncodable(analysis) {
            responseObj = encoded
        } else {
            responseObj = [:]
        }
        responseObj["photo_path"] = .string(photoURL.path)
        responseObj["color_space"] = .string(colorSpace.rawValue)
        responseObj["recipe_hash"] = .string(effectiveRecipe.canonicalHash())
        return .json(.object(responseObj))
    }

    // MARK: - 5. render_photo_preview

    private func handleRenderPhotoPreview(_ args: [String: JSONValue]) throws -> MCPToolCallResult {
        let photoPath = try KomaMCPTools.requiredString("photo_path", in: args)
        let photoURL = try KomaMCPTools.resolveExistingPhotoURL(photoPath)

        let requestedMaxEdge = try KomaMCPTools.optionalInt("max_long_edge", in: args) ?? 1024
        let maxLongEdge = min(max(requestedMaxEdge, 256), 2048)

        let rawFormat = (try KomaMCPTools.optionalString("format", in: args) ?? "jpeg").lowercased()
        let isPNG: Bool
        let formatLabel: String
        let mimeType: String
        let utType: UTType
        switch rawFormat {
        case "jpeg", "jpg":
            isPNG = false
            formatLabel = "jpeg"
            mimeType = "image/jpeg"
            utType = .jpeg
        case "png":
            isPNG = true
            formatLabel = "png"
            mimeType = "image/png"
            utType = .png
        default:
            throw KomaMCPToolError.invalidArgument(
                name: "format",
                reason: "Preview format must be 'jpeg' or 'png', got '\(rawFormat)'."
            )
        }

        let requestedQuality = try KomaMCPTools.optionalInt("quality", in: args) ?? 85
        let quality = min(max(requestedQuality, 1), 100)
        let colorSpace = try KomaMCPTools.parseOutputColorSpace(
            try KomaMCPTools.optionalString("color_space", in: args),
            default: .displayP3
        )

        let effectiveRecipe = try resolveEffectiveRecipe(for: photoURL, args: args)
        let gpu = try gpuResources()

        // Account for crop factor so cropped previews retain full requested resolution.
        let cropFactor = max(min(effectiveRecipe.geometry.crop.width, effectiveRecipe.geometry.crop.height), 0.1)
        let decodeEdge = cropFactor < 0.99
            ? Int((Double(maxLongEdge) * 1.25 / cropFactor).rounded())
            : maxLongEdge

        let decoded = try gpu.decoder.decode(
            url: photoURL,
            maxLongEdge: decodeEdge,
            lensCorrection: true
        )
        let rendered = try gpu.engine.render(
            sourceTexture: decoded.texture,
            recipe: effectiveRecipe,
            options: RenderOptions(
                outputColorSpace: colorSpace,
                pixelFormat: .rgba8Unorm,
                applyHighlightRolloff: true,
                computeHistogram: false
            )
        )

        let finalTexture: MTLTexture
        if max(rendered.width, rendered.height) > maxLongEdge {
            finalTexture = try downscaleTexture(
                rendered.texture,
                maxLongEdge: maxLongEdge,
                engine: gpu.engine
            )
        } else {
            finalTexture = rendered.texture
        }

        let encodedData = try encodePreviewImage(
            texture: finalTexture,
            colorSpace: colorSpace,
            utType: utType,
            quality: isPNG ? nil : Double(quality) / 100.0
        )

        let metadataJSON: JSONValue = .object([
            "photo_path": .string(photoURL.path),
            "width": .int(finalTexture.width),
            "height": .int(finalTexture.height),
            "format": .string(formatLabel),
            "mime_type": .string(mimeType),
            "color_space": .string(colorSpace.rawValue),
            "byte_size": .int(encodedData.count),
            "profile_id": effectiveRecipe.filmSim.profileId.map { .string($0) } ?? .null,
            "recipe_hash": .string(effectiveRecipe.canonicalHash()),
        ])

        return MCPToolCallResult(
            content: [
                .image(dataBase64: encodedData.base64EncodedString(), mimeType: mimeType),
                .text(KomaMCPTools.encodeJSONString(metadataJSON)),
            ],
            isError: false
        )
    }

    // MARK: - 6. propose_edit

    private func handleProposeEdit(_ args: [String: JSONValue]) throws -> MCPToolCallResult {
        let photoPath = try KomaMCPTools.requiredString("photo_path", in: args)
        let photoURL = try KomaMCPTools.resolveExistingPhotoURL(photoPath)
        let sourceAgent = try KomaMCPTools.optionalString("agent_name", in: args)
            ?? KomaMCPTools.optionalString("source_agent", in: args)
            ?? "antigravity"

        let sidecar = try sidecarStore.loadSidecar(for: photoURL)
        let baseRecipe = sidecar.activeRecipe
        let baseHash = baseRecipe.canonicalHash()

        var proposals: [EditProposal] = []

        if let variants = try KomaMCPTools.optionalArray("variants", in: args), !variants.isEmpty {
            for (index, item) in variants.enumerated() {
                guard case .object(let variantObj) = item else {
                    throw KomaMCPToolError.invalidArgument(
                        name: "variants[\(index)]",
                        reason: "Each variant must be a JSON object."
                    )
                }
                let title = try KomaMCPTools.requiredString("title", in: variantObj)
                let rationale = try KomaMCPTools.requiredString("rationale", in: variantObj)
                let proposed = try buildProposedRecipe(base: baseRecipe, args: variantObj, context: "variants[\(index)]")
                let changedFields = baseRecipe.diffFields(against: proposed)
                proposals.append(
                    EditProposal(
                        proposalId: KomaMCPTools.shortID(prefix: "prop"),
                        sourceAgent: sourceAgent,
                        title: title,
                        rationale: rationale,
                        baseRecipeHash: baseHash,
                        proposedRecipe: proposed,
                        changedFields: changedFields,
                        batchId: nil
                    )
                )
            }
        } else {
            let title = try KomaMCPTools.requiredString("title", in: args)
            let rationale = try KomaMCPTools.requiredString("rationale", in: args)
            let proposed = try buildProposedRecipe(base: baseRecipe, args: args, context: "propose_edit")
            let changedFields = baseRecipe.diffFields(against: proposed)
            proposals.append(
                EditProposal(
                    proposalId: KomaMCPTools.shortID(prefix: "prop"),
                    sourceAgent: sourceAgent,
                    title: title,
                    rationale: rationale,
                    baseRecipeHash: baseHash,
                    proposedRecipe: proposed,
                    changedFields: changedFields,
                    batchId: nil
                )
            )
        }

        let encodedProposals = try proposals.map { try JSONValue.fromEncodable($0) }

        if isLiveIPCAvailable() {
            var ipcParams: [String: JSONValue] = [
                "photo_path": .string(photoURL.path),
                "proposals": .array(encodedProposals),
            ]
            if encodedProposals.count == 1 {
                ipcParams["proposal"] = encodedProposals[0]
            }
            if let liveResult = try tryLiveIPC(method: .proposeEdit, params: ipcParams) {
                return .json(ensuringMode("live", in: liveResult))
            }
        }

        // Headless persistence: ONLY writes into pending_proposals; NEVER touches active_recipe.
        var updatedSidecar = sidecar
        for proposal in proposals {
            updatedSidecar = try sidecarStore.addProposal(proposal, for: photoURL)
        }

        return .json(.object([
            "mode": .string("headless"),
            "photo_path": .string(photoURL.path),
            "base_recipe_hash": .string(baseHash),
            "proposals": .array(encodedProposals),
            "pending_proposal_count": .int(updatedSidecar.pendingProposals.count),
        ]))
    }

    // MARK: - 7. clear_proposals

    private func handleClearProposals(_ args: [String: JSONValue]) throws -> MCPToolCallResult {
        let photoPath = try KomaMCPTools.requiredString("photo_path", in: args)
        let photoURL = try KomaMCPTools.resolveExistingPhotoURL(photoPath)
        let proposalId = try KomaMCPTools.optionalString("proposal_id", in: args)

        if isLiveIPCAvailable() {
            var ipcParams: [String: JSONValue] = [
                "photo_path": .string(photoURL.path),
            ]
            if let proposalId {
                ipcParams["proposal_id"] = .string(proposalId)
            }
            if let liveResult = try tryLiveIPC(method: .clearProposals, params: ipcParams) {
                return .json(ensuringMode("live", in: liveResult))
            }
        }

        let before = try sidecarStore.loadSidecar(for: photoURL)
        let after: Sidecar
        if let proposalId {
            after = try sidecarStore.dismissProposal(id: proposalId, for: photoURL)
        } else {
            after = try sidecarStore.clearProposals(for: photoURL)
        }
        let removedCount = max(0, before.pendingProposals.count - after.pendingProposals.count)

        return .json(.object([
            "mode": .string("headless"),
            "photo_path": .string(photoURL.path),
            "cleared_proposal_id": proposalId.map { .string($0) } ?? .null,
            "removed_count": .int(removedCount),
            "remaining_proposal_count": .int(after.pendingProposals.count),
        ]))
    }

    // MARK: - 8. list_film_profiles

    private func handleListFilmProfiles() throws -> MCPToolCallResult {
        let profiles = lutRegistry.listProfiles()
        let presets = presetStore.listPresets()

        let profileJSON: [JSONValue] = profiles.map { p in
            .object([
                "profile_id": .string(p.profileId),
                "name": .string(p.name),
                "source": .string(p.source.rawValue),
                "size": .int(p.size),
                "path": .string(p.url.path),
            ])
        }
        let presetsJSON = try presets.map { try JSONValue.fromEncodable($0) }

        return .json(.object([
            "film_profiles": .array(profileJSON),
            "presets": .array(presetsJSON),
        ]))
    }

    // MARK: - 9. save_recipe_preset

    private func handleSaveRecipePreset(_ args: [String: JSONValue]) throws -> MCPToolCallResult {
        let name = try KomaMCPTools.requiredString("name", in: args)
        let description = try KomaMCPTools.optionalString("description", in: args) ?? ""
        let tags = try KomaMCPTools.optionalStringArray("tags", in: args) ?? []
        let author = try KomaMCPTools.optionalString("author", in: args) ?? "agent"
        let presetId = try KomaMCPTools.optionalString("preset_id", in: args)

        let baseRecipe: EditRecipe
        if let sourcePhotoPath = try KomaMCPTools.optionalString("source_photo_path", in: args) {
            let sourcePhotoURL = try KomaMCPTools.resolveExistingPhotoURL(sourcePhotoPath)
            baseRecipe = try sidecarStore.loadSidecar(for: sourcePhotoURL).activeRecipe
        } else {
            baseRecipe = EditRecipe()
        }

        let hasRecipe = try KomaMCPTools.optionalObject("recipe", in: args) != nil
        let hasPatch = try KomaMCPTools.optionalObject("recipe_patch", in: args) != nil
        let hasSourcePhoto = try KomaMCPTools.optionalString("source_photo_path", in: args) != nil

        guard hasRecipe || hasPatch || hasSourcePhoto else {
            throw KomaMCPToolError.invalidArgument(
                name: "recipe",
                reason: "Provide at least one of 'recipe', 'recipe_patch', or 'source_photo_path'."
            )
        }

        let finalRecipe: EditRecipe
        if hasRecipe || hasPatch {
            finalRecipe = try buildProposedRecipe(base: baseRecipe, args: args, context: "save_recipe_preset")
        } else {
            try baseRecipe.validate()
            finalRecipe = baseRecipe
        }

        let saved = try presetStore.savePreset(
            name: name,
            recipe: finalRecipe,
            description: description,
            author: author,
            presetId: presetId
        )

        // Best-effort notification to live GUI if connected.
        var notifiedLiveGUI = false
        if isLiveIPCAvailable() {
            let notifyParams: [String: JSONValue] = [
                "preset_id": .string(saved.presetId),
                "name": .string(saved.name),
            ]
            if (try? tryLiveIPC(method: .notifyPresetsChanged, params: notifyParams)) != nil {
                notifiedLiveGUI = true
            }
        }

        return .json(.object([
            "preset": try JSONValue.fromEncodable(saved),
            "tags": .array(tags.map { .string($0) }),
            "notified_live_gui": .bool(notifiedLiveGUI),
        ]))
    }

    // MARK: - 10. propose_batch_edits

    private func handleProposeBatchEdits(_ args: [String: JSONValue]) throws -> MCPToolCallResult {
        let batchId = try KomaMCPTools.optionalString("batch_id", in: args)
            ?? KomaMCPTools.shortID(prefix: "batch")
        let defaultTitle = try KomaMCPTools.optionalString("title", in: args)
        let defaultRationale = try KomaMCPTools.optionalString("rationale", in: args)
        let sourceAgent = try KomaMCPTools.optionalString("agent_name", in: args)
            ?? KomaMCPTools.optionalString("source_agent", in: args)
            ?? "antigravity"
        let sharedPatch = try KomaMCPTools.optionalObject("recipe_patch", in: args)
        let sharedRecipeObj = try KomaMCPTools.optionalObject("recipe", in: args)

        struct PreparedItem {
            let photoURL: URL
            let proposal: EditProposal
        }

        var prepared: [PreparedItem] = []

        if let rawItems = try KomaMCPTools.optionalArray("items", in: args), !rawItems.isEmpty {
            for (index, rawItem) in rawItems.enumerated() {
                guard case .object(let itemObj) = rawItem else {
                    throw KomaMCPToolError.invalidArgument(
                        name: "items[\(index)]",
                        reason: "Each batch item must be a JSON object."
                    )
                }
                let photoPath = try KomaMCPTools.requiredString("photo_path", in: itemObj)
                let photoURL = try KomaMCPTools.resolveExistingPhotoURL(photoPath)
                let title = try KomaMCPTools.optionalString("title", in: itemObj) ?? defaultTitle
                let rationale = try KomaMCPTools.optionalString("rationale", in: itemObj) ?? defaultRationale
                guard let resolvedTitle = title, !resolvedTitle.isEmpty else {
                    throw KomaMCPToolError.missingArgument("title")
                }
                guard let resolvedRationale = rationale, !resolvedRationale.isEmpty else {
                    throw KomaMCPToolError.missingArgument("rationale")
                }

                let sidecar = try sidecarStore.loadSidecar(for: photoURL)
                let baseRecipe = sidecar.activeRecipe

                var effectiveArgs = itemObj
                if effectiveArgs["recipe_patch"] == nil, let sharedPatch {
                    effectiveArgs["recipe_patch"] = .object(sharedPatch)
                }
                if effectiveArgs["recipe"] == nil, let sharedRecipeObj {
                    effectiveArgs["recipe"] = .object(sharedRecipeObj)
                }

                let proposed = try buildProposedRecipe(
                    base: baseRecipe,
                    args: effectiveArgs,
                    context: "items[\(index)]"
                )
                let proposal = EditProposal(
                    proposalId: KomaMCPTools.shortID(prefix: "prop"),
                    sourceAgent: sourceAgent,
                    title: resolvedTitle,
                    rationale: resolvedRationale,
                    baseRecipeHash: baseRecipe.canonicalHash(),
                    proposedRecipe: proposed,
                    changedFields: baseRecipe.diffFields(against: proposed),
                    batchId: batchId
                )
                prepared.append(PreparedItem(photoURL: photoURL, proposal: proposal))
            }
        } else if let photoPaths = try KomaMCPTools.optionalStringArray("photo_paths", in: args), !photoPaths.isEmpty {
            let resolvedTitle = try KomaMCPTools.requiredString("title", in: args)
            let resolvedRationale = try KomaMCPTools.requiredString("rationale", in: args)

            for photoPath in photoPaths {
                let photoURL = try KomaMCPTools.resolveExistingPhotoURL(photoPath)
                let sidecar = try sidecarStore.loadSidecar(for: photoURL)
                let baseRecipe = sidecar.activeRecipe
                let proposed = try buildProposedRecipe(
                    base: baseRecipe,
                    args: args,
                    context: "propose_batch_edits"
                )
                let proposal = EditProposal(
                    proposalId: KomaMCPTools.shortID(prefix: "prop"),
                    sourceAgent: sourceAgent,
                    title: resolvedTitle,
                    rationale: resolvedRationale,
                    baseRecipeHash: baseRecipe.canonicalHash(),
                    proposedRecipe: proposed,
                    changedFields: baseRecipe.diffFields(against: proposed),
                    batchId: batchId
                )
                prepared.append(PreparedItem(photoURL: photoURL, proposal: proposal))
            }
        } else {
            throw KomaMCPToolError.missingArgument("photo_paths or items")
        }

        let encodedItems: [JSONValue] = try prepared.map { item in
            .object([
                "photo_path": .string(item.photoURL.path),
                "proposal": try JSONValue.fromEncodable(item.proposal),
            ])
        }

        if isLiveIPCAvailable() {
            let ipcParams: [String: JSONValue] = [
                "batch_id": .string(batchId),
                "items": .array(encodedItems),
            ]
            if let liveResult = try tryLiveIPC(method: .proposeBatchEdits, params: ipcParams) {
                return .json(ensuringMode("live", in: liveResult))
            }
        }

        // Headless persistence: NEVER modifies active_recipe.
        for item in prepared {
            _ = try sidecarStore.addProposal(item.proposal, for: item.photoURL)
        }

        return .json(.object([
            "mode": .string("headless"),
            "batch_id": .string(batchId),
            "count": .int(prepared.count),
            "items": .array(encodedItems),
        ]))
    }

    // MARK: - 11. propose_culling_flags

    private func handleProposeCullingFlags(_ args: [String: JSONValue]) throws -> MCPToolCallResult {
        guard let rawSuggestions = try KomaMCPTools.optionalArray("suggestions", in: args), !rawSuggestions.isEmpty else {
            throw KomaMCPToolError.missingArgument("suggestions")
        }
        let sourceAgent = try KomaMCPTools.optionalString("agent_name", in: args)
            ?? KomaMCPTools.optionalString("source_agent", in: args)
            ?? "antigravity"

        struct PreparedSuggestion {
            let photoURL: URL
            let suggestion: AgentCullSuggestion
            let confidence: Double?
        }

        var prepared: [PreparedSuggestion] = []
        prepared.reserveCapacity(rawSuggestions.count)

        for (index, item) in rawSuggestions.enumerated() {
            guard case .object(let obj) = item else {
                throw KomaMCPToolError.invalidArgument(
                    name: "suggestions[\(index)]",
                    reason: "Each suggestion must be a JSON object."
                )
            }
            let photoPath = try KomaMCPTools.requiredString("photo_path", in: obj)
            let photoURL = try KomaMCPTools.resolveExistingPhotoURL(photoPath)

            let flag: CullingFlag?
            if let flagStr = try KomaMCPTools.optionalString("suggested_flag", in: obj) {
                guard let parsedFlag = CullingFlag(rawValue: flagStr.lowercased()) else {
                    throw KomaMCPToolError.invalidArgument(
                        name: "suggestions[\(index)].suggested_flag",
                        reason: "Expected 'pick', 'reject', or 'unflagged', got '\(flagStr)'."
                    )
                }
                flag = parsedFlag
            } else {
                flag = nil
            }

            let rating = try KomaMCPTools.optionalInt("suggested_rating", in: obj)
            if let rating, !(0...5).contains(rating) {
                throw KomaMCPToolError.invalidArgument(
                    name: "suggestions[\(index)].suggested_rating",
                    reason: "Expected integer in 0...5, got \(rating)."
                )
            }

            let reason = try KomaMCPTools.optionalString("reason", in: obj)
                ?? KomaMCPTools.optionalString("rationale", in: obj)
                ?? ""
            let confidence = try KomaMCPTools.optionalDouble("confidence", in: obj)
            if let confidence, !(0.0...1.0).contains(confidence) {
                throw KomaMCPToolError.invalidArgument(
                    name: "suggestions[\(index)].confidence",
                    reason: "Expected number in 0.0...1.0, got \(confidence)."
                )
            }

            guard flag != nil || rating != nil else {
                throw KomaMCPToolError.invalidArgument(
                    name: "suggestions[\(index)]",
                    reason: "Provide at least 'suggested_flag' or 'suggested_rating'."
                )
            }

            let suggestion = AgentCullSuggestion(
                sourceAgent: sourceAgent,
                suggestedFlag: flag,
                suggestedRating: rating,
                rationale: reason
            )
            try suggestion.validate()
            prepared.append(PreparedSuggestion(photoURL: photoURL, suggestion: suggestion, confidence: confidence))
        }

        let ipcSuggestions: [JSONValue] = try prepared.map { item in
            .object([
                "photo_path": .string(item.photoURL.path),
                "agent_cull_suggestion": try JSONValue.fromEncodable(item.suggestion),
                "confidence": item.confidence.map { .double($0) } ?? .null,
            ])
        }

        if isLiveIPCAvailable() {
            let ipcParams: [String: JSONValue] = [
                "suggestions": .array(ipcSuggestions),
            ]
            if let liveResult = try tryLiveIPC(method: .proposeCullingFlags, params: ipcParams) {
                return .json(ensuringMode("live", in: liveResult))
            }
        }

        // Headless persistence: STRICTLY preserves user's existing culling.flag and culling.rating!
        var resultsJSON: [JSONValue] = []
        resultsJSON.reserveCapacity(prepared.count)

        for item in prepared {
            var sidecar = try sidecarStore.loadSidecar(for: item.photoURL)
            let existingFlag = sidecar.culling.flag
            let existingRating = sidecar.culling.rating
            sidecar.culling.agentCullSuggestion = item.suggestion
            _ = try sidecarStore.saveSidecar(sidecar, for: item.photoURL)

            resultsJSON.append(.object([
                "photo_path": .string(item.photoURL.path),
                "existing_flag": .string(existingFlag.rawValue),
                "existing_rating": .int(existingRating),
                "agent_cull_suggestion": try JSONValue.fromEncodable(item.suggestion),
                "confidence": item.confidence.map { .double($0) } ?? .null,
            ]))
        }

        return .json(.object([
            "mode": .string("headless"),
            "count": .int(resultsJSON.count),
            "suggestions": .array(resultsJSON),
        ]))
    }

    // MARK: - 12. export_photos

    private func handleExportPhotos(_ args: [String: JSONValue]) throws -> MCPToolCallResult {
        // Strict explicit confirmation guard: must be present and literally `true`.
        guard let confirm = try KomaMCPTools.optionalBool("confirm_export", in: args), confirm == true else {
            throw KomaMCPToolError.exportConfirmationRequired
        }

        var photoPathStrings = try KomaMCPTools.optionalStringArray("photo_paths", in: args) ?? []
        if let single = try KomaMCPTools.optionalString("photo_path", in: args), !single.isEmpty {
            photoPathStrings.append(single)
        }
        guard !photoPathStrings.isEmpty else {
            throw KomaMCPToolError.missingArgument("photo_paths")
        }

        let outputDirRaw = try KomaMCPTools.requiredString("output_dir", in: args)
        let outputDirURL = URL(fileURLWithPath: (outputDirRaw as NSString).expandingTildeInPath).standardizedFileURL

        let format = try KomaMCPTools.parseExportFormat(
            try KomaMCPTools.optionalString("format", in: args),
            default: .jpeg
        )
        let quality = try KomaMCPTools.optionalInt("quality", in: args) ?? 92
        let colorSpace = try KomaMCPTools.parseOutputColorSpace(
            try KomaMCPTools.optionalString("color_space", in: args),
            default: .displayP3
        )
        let maxLongEdge = try KomaMCPTools.optionalInt("max_long_edge", in: args)
        let preserveExif = try KomaMCPTools.optionalBool("preserve_exif", in: args) ?? true
        let overwrite = try KomaMCPTools.optionalBool("overwrite", in: args) ?? false
        let lensCorrection = try KomaMCPTools.optionalBool("lens_correction", in: args) ?? true
        let filenameSuffix = try KomaMCPTools.optionalString("filename_suffix", in: args) ?? ""

        let exportOptions = ExportOptions(
            format: format,
            quality: quality,
            colorSpace: colorSpace,
            maxLongEdge: maxLongEdge,
            preserveExif: preserveExif,
            overwrite: overwrite,
            lensCorrection: lensCorrection
        )

        let sourceURLs = try photoPathStrings.map { try KomaMCPTools.resolveExistingPhotoURL($0) }
        let gpu = try gpuResources()

        var results: [ExportResult] = []
        results.reserveCapacity(sourceURLs.count)

        for sourceURL in sourceURLs {
            let effectiveRecipe = try resolveEffectiveRecipe(for: sourceURL, args: args)
            let stem = sourceURL.deletingPathExtension().lastPathComponent
            let destName = "\(stem)\(filenameSuffix).\(format.fileExtension)"
            let destURL = outputDirURL.appendingPathComponent(destName, isDirectory: false)

            let exported = try gpu.exporter.export(
                sourceURL: sourceURL,
                outputURL: destURL,
                recipe: effectiveRecipe,
                options: exportOptions
            )
            results.append(exported)
        }

        return .json(.object([
            "output_dir": .string(outputDirURL.path),
            "exported_count": .int(results.count),
            "results": .array(try results.map { try JSONValue.fromEncodable($0) }),
        ]))
    }

    // MARK: - Live IPC Helpers

    private func isLiveIPCAvailable() -> Bool {
        guard !forceHeadless else { return false }
        return ipcClient.isServerAlive()
    }

    private func tryLiveIPC(
        method: IPCMethod,
        params: [String: JSONValue]?
    ) throws -> JSONValue? {
        guard !forceHeadless else { return nil }
        guard ipcClient.isServerAlive() else { return nil }

        do {
            return try ipcClient.send(method: method, params: params)
        } catch let err as KomaIPCError {
            switch err {
            case .connectionFailed, .invalidSocketPath, .ioFailed, .timeout:
                // Seamless fallback to headless mode if the GUI closed between ping and send.
                return nil
            case .remoteError, .invalidResponse, .socketCreationFailed, .bindFailed, .listenFailed:
                throw err
            }
        }
    }

    private func ensuringMode(_ mode: String, in value: JSONValue) -> JSONValue {
        guard case .object(var dict) = value else {
            return .object([
                "mode": .string(mode),
                "result": value,
            ])
        }
        if dict["mode"] == nil {
            dict["mode"] = .string(mode)
        }
        return .object(dict)
    }

    // MARK: - Recipe Resolution Helpers

    private func resolveEffectiveRecipe(
        for photoURL: URL,
        args: [String: JSONValue]
    ) throws -> EditRecipe {
        let proposalId = try KomaMCPTools.optionalString("proposal_id", in: args)
        let recipeObj = try KomaMCPTools.optionalObject("recipe", in: args)
        let patchObj = try KomaMCPTools.optionalObject("recipe_patch", in: args)

        var recipe: EditRecipe
        if let proposalId {
            let sidecar = try sidecarStore.loadSidecar(for: photoURL)
            guard let proposal = sidecar.pendingProposals.first(where: { $0.proposalId == proposalId }) else {
                throw KomaMCPToolError.proposalNotFound(id: proposalId, photoPath: photoURL.path)
            }
            recipe = proposal.proposedRecipe
        } else if let recipeObj {
            // Explicit full recipe override: strictly validate without touching the on-disk sidecar.
            recipe = try JSONValue.object(recipeObj).decode(EditRecipe.self)
        } else {
            recipe = try sidecarStore.loadSidecar(for: photoURL).activeRecipe
        }

        if let patchObj {
            recipe = try recipe.applyingPatch(patchObj)
        }

        try recipe.validate()
        return recipe
    }

    private func buildProposedRecipe(
        base: EditRecipe,
        args: [String: JSONValue],
        context: String
    ) throws -> EditRecipe {
        let recipeObj = try KomaMCPTools.optionalObject("recipe", in: args)
        let patchObj = try KomaMCPTools.optionalObject("recipe_patch", in: args)

        guard recipeObj != nil || patchObj != nil else {
            throw KomaMCPToolError.invalidArgument(
                name: context,
                reason: "Provide 'recipe_patch' and/or 'recipe'."
            )
        }

        var working = base
        if let recipeObj {
            working = try JSONValue.object(recipeObj).decode(EditRecipe.self)
        }
        if let patchObj {
            working = try working.applyingPatch(patchObj)
        }
        try working.validate()
        return working
    }

    // MARK: - Lazy GPU Resources & Preview Image Encoding

    private func gpuResources() throws -> GPUResources {
        gpuLock.lock()
        defer { gpuLock.unlock() }

        if let existing = cachedGPU {
            return existing
        }

        let engine = try MetalRenderEngine(lutRegistry: lutRegistry)
        let decoder = ImageDecoder(device: engine.device, commandQueue: engine.commandQueue)
        let analyzer = PhotoAnalyzer()
        let exporter = ImageExporter(engine: engine, decoder: decoder)
        let resources = GPUResources(
            engine: engine,
            decoder: decoder,
            analyzer: analyzer,
            exporter: exporter
        )
        cachedGPU = resources
        return resources
    }

    private func downscaleTexture(
        _ sourceTexture: MTLTexture,
        maxLongEdge: Int,
        engine: MetalRenderEngine
    ) throws -> MTLTexture {
        let srcW = sourceTexture.width
        let srcH = sourceTexture.height
        let currentLong = max(srcW, srcH)
        guard currentLong > maxLongEdge else {
            return sourceTexture
        }

        let scale = Double(maxLongEdge) / Double(currentLong)
        let dstW = max(1, Int((Double(srcW) * scale).rounded()))
        let dstH = max(1, Int((Double(srcH) * scale).rounded()))

        let descriptor = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: sourceTexture.pixelFormat,
            width: dstW,
            height: dstH,
            mipmapped: false
        )
        descriptor.usage = [.shaderRead, .shaderWrite]
        descriptor.storageMode = .shared

        guard let dstTexture = engine.device.makeTexture(descriptor: descriptor) else {
            throw KomaMetalError.textureCreationFailed(
                width: dstW,
                height: dstH,
                format: "\(sourceTexture.pixelFormat.rawValue)"
            )
        }
        guard let commandBuffer = engine.commandQueue.makeCommandBuffer() else {
            throw KomaMetalError.commandBufferFailed("Failed to create command buffer for preview resize.")
        }

        let scaler = MPSImageLanczosScale(device: engine.device)
        var transform = MPSScaleTransform(
            scaleX: Double(dstW) / Double(srcW),
            scaleY: Double(dstH) / Double(srcH),
            translateX: 0.0,
            translateY: 0.0
        )
        withUnsafePointer(to: &transform) { ptr in
            scaler.scaleTransform = ptr
            scaler.encode(
                commandBuffer: commandBuffer,
                sourceTexture: sourceTexture,
                destinationTexture: dstTexture
            )
        }
        commandBuffer.commit()
        commandBuffer.waitUntilCompleted()

        if let error = commandBuffer.error {
            throw KomaMetalError.commandBufferFailed(
                "Preview resize failed: \(error.localizedDescription)"
            )
        }
        return dstTexture
    }

    private func encodePreviewImage(
        texture: MTLTexture,
        colorSpace: OutputColorSpace,
        utType: UTType,
        quality: Double?
    ) throws -> Data {
        let width = texture.width
        let height = texture.height
        var rgba = [UInt8](repeating: 0, count: width * height * 4)
        texture.getBytes(
            &rgba,
            bytesPerRow: width * 4,
            from: MTLRegionMake2D(0, 0, width, height),
            mipmapLevel: 0
        )

        let csName: CFString = (colorSpace == .sRGB) ? CGColorSpace.sRGB : CGColorSpace.displayP3
        guard let cgColorSpace = CGColorSpace(name: csName) else {
            throw KomaMCPToolError.encodingFailed("Unable to create CGColorSpace \(colorSpace.rawValue).")
        }
        guard let provider = CGDataProvider(data: Data(rgba) as CFData) else {
            throw KomaMCPToolError.encodingFailed("Unable to create CGDataProvider for preview image.")
        }
        guard let cgImage = CGImage(
            width: width,
            height: height,
            bitsPerComponent: 8,
            bitsPerPixel: 32,
            bytesPerRow: width * 4,
            space: cgColorSpace,
            bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue),
            provider: provider,
            decode: nil,
            shouldInterpolate: true,
            intent: .defaultIntent
        ) else {
            throw KomaMCPToolError.encodingFailed("Unable to construct CGImage for preview (\(width)x\(height)).")
        }

        let mutableData = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(
            mutableData,
            utType.identifier as CFString,
            1,
            nil
        ) else {
            throw KomaMCPToolError.encodingFailed("Unable to create CGImageDestination for \(utType.identifier).")
        }

        var props: [CFString: Any] = [
            kCGImagePropertyOrientation: 1,
            kCGImageDestinationEmbedThumbnail: false,
        ]
        if let quality {
            props[kCGImageDestinationLossyCompressionQuality] = quality
        }
        CGImageDestinationAddImage(destination, cgImage, props as CFDictionary)

        guard CGImageDestinationFinalize(destination) else {
            throw KomaMCPToolError.encodingFailed("CGImageDestinationFinalize failed for \(utType.identifier).")
        }
        return mutableData as Data
    }
}
