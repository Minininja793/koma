import Foundation
import KomaCore
import KomaMetal

/// Validation and argument extraction errors for Koma MCP tool calls.
public enum KomaMCPToolError: Error, LocalizedError, Sendable {
    case unknownTool(String)
    case missingArgument(String)
    case invalidArgument(name: String, reason: String)
    case photoNotFound(String)
    case folderNotFound(String)
    case proposalNotFound(id: String, photoPath: String)
    case exportConfirmationRequired
    case encodingFailed(String)

    public var errorDescription: String? {
        switch self {
        case .unknownTool(let name):
            return "Unknown MCP tool: '\(name)'."
        case .missingArgument(let name):
            return "Missing required argument '\(name)'."
        case .invalidArgument(let name, let reason):
            return "Invalid argument '\(name)': \(reason)"
        case .photoNotFound(let path):
            return "Photo file not found: \(path)"
        case .folderNotFound(let path):
            return "Folder not found: \(path)"
        case .proposalNotFound(let id, let photoPath):
            return "Proposal '\(id)' not found for photo: \(photoPath)"
        case .exportConfirmationRequired:
            return "Export refused: 'confirm_export' must be explicitly set to true."
        case .encodingFailed(let reason):
            return "Failed to encode preview image: \(reason)"
        }
    }
}

/// Static catalog of all 12 Koma MCP tool names and JSON schemas (`specification.md` §7.2),
/// plus typed argument parsing helpers for `KomaMCPService`.
public enum KomaMCPTools {
    public enum Name {
        public static let getStudioState = "get_studio_state"
        public static let listPhotos = "list_photos"
        public static let getPhotoMetadata = "get_photo_metadata"
        public static let getPhotoAnalysis = "get_photo_analysis"
        public static let renderPhotoPreview = "render_photo_preview"
        public static let proposeEdit = "propose_edit"
        public static let clearProposals = "clear_proposals"
        public static let listFilmProfiles = "list_film_profiles"
        public static let saveRecipePreset = "save_recipe_preset"
        public static let proposeBatchEdits = "propose_batch_edits"
        public static let proposeCullingFlags = "propose_culling_flags"
        public static let exportPhotos = "export_photos"
    }

    public static let allDefinitions: [MCPToolDefinition] = [
        MCPToolDefinition(
            name: Name.getStudioState,
            description: "Returns open folder, active photo, selected photos, and whether Koma MCP is operating in live GUI IPC mode or headless mode.",
            inputSchema: schemaObject(properties: [:], required: [])
        ),
        MCPToolDefinition(
            name: Name.listPhotos,
            description: "Lists photos in a folder with filenames, file type, RAW+JPEG companion pairing, rating, flag, edit status, pending proposal count, and agent cull suggestion.",
            inputSchema: schemaObject(
                properties: [
                    "folder_path": propString("Optional path to a photo folder. Uses the active studio folder or default folder when omitted."),
                    "file_type": propEnum("Optional file type filter.", values: ["all", "raw", "raster"]),
                    "min_rating": propInt("Optional minimum star rating filter (0-5).", minimum: 0, maximum: 5),
                    "flag": propEnum("Optional culling flag filter.", values: ["all", "pick", "reject", "unflagged"]),
                    "has_proposals": propBool("If true, return only photos with pending agent proposals; if false, only photos without pending proposals."),
                ],
                required: []
            )
        ),
        MCPToolDefinition(
            name: Name.getPhotoMetadata,
            description: "Returns standard EXIF, parsed Fujifilm MakerNotes (FilmMode, WB shift, DR, lens, exposure), active EditRecipe, culling state, pending proposals, and snapshots.",
            inputSchema: schemaObject(
                properties: [
                    "photo_path": propString("Path to the photo file (.RAF, .JPG, .PNG, .TIFF, .HEIC, etc.)."),
                ],
                required: ["photo_path"]
            )
        ),
        MCPToolDefinition(
            name: Name.getPhotoAnalysis,
            description: "Renders the photo (optionally with a hypothetical recipe_patch or proposal_id) on GPU and computes 256-bin RGB/Luminance histograms, clipping stats, dynamic range utilization, and dominant colors.",
            inputSchema: schemaObject(
                properties: [
                    "photo_path": propString("Path to the photo file."),
                    "max_long_edge": propInt("Optional proxy long edge in pixels (default 1024).", minimum: 128, maximum: 4096),
                    "color_space": propEnum("Target analysis color space (default srgb).", values: ["srgb", "display_p3"]),
                    "recipe_patch": propFreeObject("Optional partial EditRecipe JSON patch to evaluate hypothetically without saving."),
                    "recipe": propFreeObject("Optional full EditRecipe JSON object to evaluate hypothetically."),
                    "proposal_id": propString("Optional pending proposal ID from the photo's sidecar to evaluate."),
                ],
                required: ["photo_path"]
            )
        ),
        MCPToolDefinition(
            name: Name.renderPhotoPreview,
            description: "Renders the current or a hypothetical proposed EditRecipe as a downscaled JPEG or PNG returned as an image content block plus metadata for visual inspection.",
            inputSchema: schemaObject(
                properties: [
                    "photo_path": propString("Path to the photo file."),
                    "max_long_edge": propInt("Maximum output long edge in pixels (default 1024, clamped 256..2048).", minimum: 256, maximum: 2048),
                    "format": propEnum("Preview image format (default jpeg).", values: ["jpeg", "png"]),
                    "quality": propInt("JPEG quality 1..100 (default 85).", minimum: 1, maximum: 100),
                    "color_space": propEnum("Output color space (default display_p3).", values: ["display_p3", "srgb"]),
                    "recipe_patch": propFreeObject("Optional partial EditRecipe patch to preview non-destructively."),
                    "recipe": propFreeObject("Optional full EditRecipe object to preview."),
                    "proposal_id": propString("Optional pending proposal ID to preview."),
                ],
                required: ["photo_path"]
            )
        ),
        MCPToolDefinition(
            name: Name.proposeEdit,
            description: "Submits one or more non-destructive edit proposals (single edit or A/B variants) with title and plain-English rationale into pending_proposals. Never mutates active_recipe or source image files.",
            inputSchema: schemaObject(
                properties: [
                    "photo_path": propString("Path to the target photo file."),
                    "title": propString("Short descriptive title for a single proposal."),
                    "rationale": propString("Plain-English explanation of why the edit improves the photo."),
                    "recipe_patch": propFreeObject("Partial EditRecipe JSON patch merged on top of the current active_recipe."),
                    "recipe": propFreeObject("Optional full EditRecipe JSON object."),
                    "agent_name": propString("Optional agent identifier (default 'antigravity')."),
                    "variants": .object([
                        "type": .string("array"),
                        "description": .string("Optional list of A/B variant objects [{title, rationale, recipe_patch?, recipe?}] submitted together."),
                        "items": schemaObject(
                            properties: [
                                "title": propString("Variant title (e.g. 'Variant A — Classic Neg')."),
                                "rationale": propString("Plain-English rationale for this variant."),
                                "recipe_patch": propFreeObject("Partial EditRecipe patch for this variant."),
                                "recipe": propFreeObject("Optional full EditRecipe for this variant."),
                            ],
                            required: ["title", "rationale"]
                        ),
                    ]),
                ],
                required: ["photo_path"]
            )
        ),
        MCPToolDefinition(
            name: Name.clearProposals,
            description: "Dismisses a single pending proposal by proposal_id or clears all pending proposals for a photo.",
            inputSchema: schemaObject(
                properties: [
                    "photo_path": propString("Path to the target photo file."),
                    "proposal_id": propString("Optional proposal_id to dismiss. If omitted, clears all pending proposals."),
                ],
                required: ["photo_path"]
            )
        ),
        MCPToolDefinition(
            name: Name.listFilmProfiles,
            description: "Lists all discovered built-in/custom .cube 3D LUT Film Simulation profiles and saved recipe presets.",
            inputSchema: schemaObject(properties: [:], required: [])
        ),
        MCPToolDefinition(
            name: Name.saveRecipePreset,
            description: "Saves a reusable named Fujifilm-style EditRecipe preset to the preset library and notifies a live Koma GUI if connected.",
            inputSchema: schemaObject(
                properties: [
                    "name": propString("Display name for the preset."),
                    "description": propString("Optional description of the look and intended lighting."),
                    "tags": .object([
                        "type": .string("array"),
                        "description": .string("Optional list of descriptive tags."),
                        "items": .object(["type": .string("string")]),
                    ]),
                    "author": propString("Optional preset author (default 'agent')."),
                    "preset_id": propString("Optional explicit preset slug identifier."),
                    "recipe": propFreeObject("Optional full EditRecipe JSON object."),
                    "recipe_patch": propFreeObject("Optional partial EditRecipe patch (merged onto neutral recipe or source_photo_path's active_recipe)."),
                    "source_photo_path": propString("Optional photo path whose active_recipe is captured as the base recipe."),
                ],
                required: ["name"]
            )
        ),
        MCPToolDefinition(
            name: Name.proposeBatchEdits,
            description: "Submits a grouped batch of non-destructive edit proposals sharing a batch_id across multiple photos. Never mutates active_recipe.",
            inputSchema: schemaObject(
                properties: [
                    "photo_paths": .object([
                        "type": .string("array"),
                        "description": .string("List of photo file paths to receive the shared recipe_patch."),
                        "items": .object(["type": .string("string")]),
                    ]),
                    "items": .object([
                        "type": .string("array"),
                        "description": .string("Optional per-photo batch items [{photo_path, recipe_patch?, recipe?, title?, rationale?}]."),
                        "items": schemaObject(
                            properties: [
                                "photo_path": propString("Photo file path."),
                                "recipe_patch": propFreeObject("Per-photo partial EditRecipe patch."),
                                "recipe": propFreeObject("Optional full EditRecipe for this photo."),
                                "title": propString("Optional per-photo title override."),
                                "rationale": propString("Optional per-photo rationale override."),
                            ],
                            required: ["photo_path"]
                        ),
                    ]),
                    "title": propString("Batch proposal title."),
                    "rationale": propString("Plain-English rationale for the batch adjustment."),
                    "recipe_patch": propFreeObject("Shared partial EditRecipe patch applied to photo_paths or items without a per-item patch."),
                    "recipe": propFreeObject("Optional shared full EditRecipe."),
                    "batch_id": propString("Optional explicit batch identifier; auto-generated UUID when omitted."),
                    "agent_name": propString("Optional agent identifier (default 'antigravity')."),
                ],
                required: []
            )
        ),
        MCPToolDefinition(
            name: Name.proposeCullingFlags,
            description: "Submits reviewable Pick/Reject or star-rating culling suggestions with per-photo reasoning into agent_cull_suggestion. Never overwrites the user's existing flag or rating.",
            inputSchema: schemaObject(
                properties: [
                    "suggestions": .object([
                        "type": .string("array"),
                        "description": .string("List of culling suggestions for photos."),
                        "items": schemaObject(
                            properties: [
                                "photo_path": propString("Path to the photo file."),
                                "suggested_flag": propEnum("Suggested culling flag.", values: ["pick", "reject", "unflagged"]),
                                "suggested_rating": propInt("Suggested star rating (0-5).", minimum: 0, maximum: 5),
                                "reason": propString("Plain-English explanation for the culling suggestion."),
                                "rationale": propString("Alias for reason."),
                                "confidence": .object([
                                    "type": .string("number"),
                                    "description": .string("Optional confidence score in [0, 1]."),
                                ]),
                            ],
                            required: ["photo_path"]
                        ),
                    ]),
                    "agent_name": propString("Optional agent identifier (default 'antigravity')."),
                ],
                required: ["suggestions"]
            )
        ),
        MCPToolDefinition(
            name: Name.exportPhotos,
            description: "Exports one or more photos non-destructively to output_dir with format, quality, ICC color space, resize, and EXIF options. Requires explicit confirm_export=true and refuses overwriting originals.",
            inputSchema: schemaObject(
                properties: [
                    "photo_paths": .object([
                        "type": .string("array"),
                        "description": .string("List of source photo paths to export."),
                        "items": .object(["type": .string("string")]),
                    ]),
                    "photo_path": propString("Convenience single source photo path."),
                    "output_dir": propString("Destination directory for exported files."),
                    "confirm_export": propBool("Safety confirmation flag. MUST be explicitly true to perform disk export."),
                    "format": propEnum("Output image format (default jpeg).", values: ["jpeg", "png", "tiff16", "heic"]),
                    "quality": propInt("Compression quality 1..100 for jpeg/heic (default 92).", minimum: 1, maximum: 100),
                    "color_space": propEnum("Output ICC color space (default display_p3).", values: ["display_p3", "srgb"]),
                    "max_long_edge": propInt("Optional maximum long edge in pixels.", minimum: 64, maximum: 16384),
                    "preserve_exif": propBool("Preserve sanitized EXIF metadata (default true)."),
                    "overwrite": propBool("Allow replacing existing non-source files in output_dir (default false)."),
                    "lens_correction": propBool("Apply lens correction during RAW decode (default true)."),
                    "filename_suffix": propString("Optional suffix appended before file extension (e.g. '_edited')."),
                    "recipe_patch": propFreeObject("Optional partial EditRecipe patch applied for this export only."),
                    "recipe": propFreeObject("Optional full EditRecipe used for this export only."),
                ],
                required: ["output_dir", "confirm_export"]
            )
        ),
    ]

    // MARK: - JSON Schema Builders

    private static func schemaObject(
        properties: [String: JSONValue],
        required: [String]
    ) -> JSONValue {
        var obj: [String: JSONValue] = [
            "type": .string("object"),
            "properties": .object(properties),
        ]
        if !required.isEmpty {
            obj["required"] = .array(required.map { .string($0) })
        }
        return .object(obj)
    }

    private static func propString(_ description: String) -> JSONValue {
        .object([
            "type": .string("string"),
            "description": .string(description),
        ])
    }

    private static func propBool(_ description: String) -> JSONValue {
        .object([
            "type": .string("boolean"),
            "description": .string(description),
        ])
    }

    private static func propInt(_ description: String, minimum: Int? = nil, maximum: Int? = nil) -> JSONValue {
        var obj: [String: JSONValue] = [
            "type": .string("integer"),
            "description": .string(description),
        ]
        if let minimum { obj["minimum"] = .int(minimum) }
        if let maximum { obj["maximum"] = .int(maximum) }
        return .object(obj)
    }

    private static func propEnum(_ description: String, values: [String]) -> JSONValue {
        .object([
            "type": .string("string"),
            "description": .string(description),
            "enum": .array(values.map { .string($0) }),
        ])
    }

    private static func propFreeObject(_ description: String) -> JSONValue {
        .object([
            "type": .string("object"),
            "description": .string(description),
        ])
    }

    // MARK: - Typed Argument Extractors

    static func requiredString(_ key: String, in args: [String: JSONValue]) throws -> String {
        guard let value = args[key] else {
            throw KomaMCPToolError.missingArgument(key)
        }
        guard let str = value.stringValue, !str.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw KomaMCPToolError.invalidArgument(name: key, reason: "Expected a non-empty string.")
        }
        return str
    }

    static func optionalString(_ key: String, in args: [String: JSONValue]) throws -> String? {
        guard let value = args[key], !value.isNull else {
            return nil
        }
        guard let str = value.stringValue else {
            throw KomaMCPToolError.invalidArgument(name: key, reason: "Expected a string.")
        }
        return str
    }

    static func optionalInt(_ key: String, in args: [String: JSONValue]) throws -> Int? {
        guard let value = args[key], !value.isNull else {
            return nil
        }
        if let intVal = value.intValue {
            return intVal
        }
        if let dblVal = value.doubleValue, dblVal.isFinite, dblVal.rounded() == dblVal {
            return Int(dblVal)
        }
        throw KomaMCPToolError.invalidArgument(name: key, reason: "Expected an integer.")
    }

    static func optionalDouble(_ key: String, in args: [String: JSONValue]) throws -> Double? {
        guard let value = args[key], !value.isNull else {
            return nil
        }
        guard let dblVal = value.doubleValue, dblVal.isFinite else {
            throw KomaMCPToolError.invalidArgument(name: key, reason: "Expected a finite number.")
        }
        return dblVal
    }

    static func optionalBool(_ key: String, in args: [String: JSONValue]) throws -> Bool? {
        guard let value = args[key], !value.isNull else {
            return nil
        }
        guard let boolVal = value.boolValue else {
            throw KomaMCPToolError.invalidArgument(name: key, reason: "Expected a boolean.")
        }
        return boolVal
    }

    static func optionalObject(_ key: String, in args: [String: JSONValue]) throws -> [String: JSONValue]? {
        guard let value = args[key], !value.isNull else {
            return nil
        }
        guard let obj = value.objectValue else {
            throw KomaMCPToolError.invalidArgument(name: key, reason: "Expected a JSON object.")
        }
        return obj
    }

    static func optionalArray(_ key: String, in args: [String: JSONValue]) throws -> [JSONValue]? {
        guard let value = args[key], !value.isNull else {
            return nil
        }
        guard let arr = value.arrayValue else {
            throw KomaMCPToolError.invalidArgument(name: key, reason: "Expected a JSON array.")
        }
        return arr
    }

    static func optionalStringArray(_ key: String, in args: [String: JSONValue]) throws -> [String]? {
        guard let arr = try optionalArray(key, in: args) else {
            return nil
        }
        var result: [String] = []
        result.reserveCapacity(arr.count)
        for item in arr {
            guard let str = item.stringValue, !str.isEmpty else {
                throw KomaMCPToolError.invalidArgument(name: key, reason: "Expected an array of non-empty strings.")
            }
            result.append(str)
        }
        return result
    }

    static func parseOutputColorSpace(
        _ raw: String?,
        default defaultValue: OutputColorSpace
    ) throws -> OutputColorSpace {
        guard let raw else { return defaultValue }
        switch raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "display_p3", "displayp3", "p3":
            return .displayP3
        case "srgb":
            return .sRGB
        default:
            throw KomaMCPToolError.invalidArgument(
                name: "color_space",
                reason: "Expected 'display_p3' or 'srgb', got '\(raw)'."
            )
        }
    }

    static func parseExportFormat(
        _ raw: String?,
        default defaultValue: ExportFormat
    ) throws -> ExportFormat {
        guard let raw else { return defaultValue }
        guard let format = ExportFormat(alias: raw) else {
            throw KomaMCPToolError.invalidArgument(
                name: "format",
                reason: "Expected 'jpeg', 'png', 'tiff16', or 'heic', got '\(raw)'."
            )
        }
        return format
    }

    static func resolveExistingPhotoURL(_ path: String) throws -> URL {
        let expanded = (path as NSString).expandingTildeInPath
        let url = URL(fileURLWithPath: expanded).standardizedFileURL.resolvingSymlinksInPath()
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir), !isDir.boolValue else {
            throw KomaMCPToolError.photoNotFound(path)
        }
        return url
    }

    static func resolveExistingFolderURL(_ path: String) throws -> URL {
        let expanded = (path as NSString).expandingTildeInPath
        let url = URL(fileURLWithPath: expanded).standardizedFileURL.resolvingSymlinksInPath()
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir), isDir.boolValue else {
            throw KomaMCPToolError.folderNotFound(path)
        }
        return url
    }

    static func shortID(prefix: String) -> String {
        let hex = UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased().prefix(8)
        return "\(prefix)_\(hex)"
    }

    static func encodeJSONString(_ value: JSONValue) -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        guard let data = try? encoder.encode(value),
              let str = String(data: data, encoding: .utf8)
        else {
            return "{}"
        }
        return str
    }
}
