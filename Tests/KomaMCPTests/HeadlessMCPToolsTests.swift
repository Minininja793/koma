import CoreGraphics
import CryptoKit
import Foundation
import ImageIO
import KomaCore
import KomaMCPLib
import KomaMetal
import Testing

@Suite("Headless MCP Tools (All 12 Tools + Non-Destructive Guardrails)")
struct HeadlessMCPToolsTests {

    // MARK: - Helpers

    private static func projectRootURL() -> URL {
        // Tests/KomaMCPTests/HeadlessMCPToolsTests.swift -> repo root
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
    }

    private static func rawDirectoryURL() -> URL {
        projectRootURL().appendingPathComponent("raw", isDirectory: true)
    }

    private static func assetsLutsURL() -> URL {
        projectRootURL().appendingPathComponent("assets/luts", isDirectory: true)
    }

    private static func sha256Hex(of url: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var hasher = SHA256()
        while true {
            let chunk = try handle.read(upToCount: 1024 * 1024) ?? Data()
            if chunk.isEmpty { break }
            hasher.update(data: chunk)
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    private static func snapshotRawHashes() throws -> [String: String] {
        let root = rawDirectoryURL().standardizedFileURL.resolvingSymlinksInPath()
        guard let enumerator = FileManager.default.enumerator(
            at: root,
            includingPropertiesForKeys: [.isRegularFileKey],
            options: []
        ) else {
            return [:]
        }
        var hashes: [String: String] = [:]
        let prefix = root.path.hasSuffix("/") ? root.path : root.path + "/"
        for case let item as URL in enumerator {
            let resolved = item.standardizedFileURL.resolvingSymlinksInPath()
            guard (try? resolved.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true else {
                continue
            }
            let rel = resolved.path.hasPrefix(prefix) ? String(resolved.path.dropFirst(prefix.count)) : resolved.lastPathComponent
            hashes[rel] = try sha256Hex(of: resolved)
        }
        return hashes
    }

    private func withTempWorkspace<T>(_ body: (URL, URL, URL, URL, URL) async throws -> T) async throws -> T {
        let base = FileManager.default.temporaryDirectory
            .appendingPathComponent("koma-mcp-headless-\(UUID().uuidString)", isDirectory: true)
        let photosDir = base.appendingPathComponent("photos", isDirectory: true)
        let presetsDir = base.appendingPathComponent("presets", isDirectory: true)
        let exportsDir = base.appendingPathComponent("exports", isDirectory: true)
        let lutsDir = base.appendingPathComponent("luts", isDirectory: true)
        try FileManager.default.createDirectory(at: photosDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: presetsDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: exportsDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: lutsDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: base) }

        // Self-contained test LUT fixtures (zero dependency on removed synthetic assets/luts/)
        for (name, title) in [
            ("classic_neg", "Test Classic Neg"),
            ("acros", "Test Acros"),
            ("provia", "Test Provia"),
        ] {
            let lut = try CubeLUT.identity(size: 9, id: name, title: title)
            try lut.write(to: lutsDir.appendingPathComponent("\(name).cube"))
        }

        // Copy DSCF0475.raf and DSCF0475.JPG into isolated temp workspace (never touch raw/)
        let rawDir = Self.rawDirectoryURL()
        for name in ["DSCF0475.raf", "DSCF0475.JPG"] {
            try FileManager.default.copyItem(
                at: rawDir.appendingPathComponent(name),
                to: photosDir.appendingPathComponent(name)
            )
        }
        return try await body(base, photosDir, presetsDir, exportsDir, lutsDir)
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

    // MARK: - End-to-End Headless Test Across All 12 Tools

    @Test("All 12 MCP tools work in headless mode with strict non-destructive guardrails and raw/ immutability")
    func testAllTwelveHeadlessTools() async throws {
        let beforeRawHashes = try Self.snapshotRawHashes()
        #expect(beforeRawHashes["DSCF0475.raf"] != nil)

        try await withTempWorkspace { _, photosDir, presetsDir, exportsDir, lutsDir in
            let rafURL = photosDir.appendingPathComponent("DSCF0475.raf").standardizedFileURL.resolvingSymlinksInPath()
            let jpgURL = photosDir.appendingPathComponent("DSCF0475.JPG").standardizedFileURL.resolvingSymlinksInPath()
            let rafBeforeHash = try Self.sha256Hex(of: rafURL)

            let service = KomaMCPService(
                socketURL: URL(fileURLWithPath: "/tmp/koma-no-ipc-\(UUID().uuidString.prefix(8)).sock"),
                forceHeadless: true,
                defaultFolderURL: photosDir,
                presetStore: PresetStore(presetsDirectory: presetsDir),
                lutRegistry: LutRegistry(extraDirs: [lutsDir], includeDefaultSearchPaths: false)
            )

            // 1. get_studio_state
            let stateRes = try await service.callTool(name: "get_studio_state", arguments: [:])
            #expect(stateRes.isError == false)
            let stateObj = try parseJSONText(from: stateRes)
            #expect(stateObj["mode"]?.stringValue == "headless")
            #expect(stateObj["open_folder"]?.stringValue == photosDir.standardizedFileURL.resolvingSymlinksInPath().path)
            #expect(stateObj["active_photo"] == .null)
            #expect(stateObj["selected_photos"]?.arrayValue?.isEmpty == true)

            // 2. list_photos (RAW + JPEG companion detection)
            let listRes = try await service.callTool(
                name: "list_photos",
                arguments: ["folder_path": .string(photosDir.path)]
            )
            #expect(listRes.isError == false)
            let listObj = try parseJSONText(from: listRes)
            #expect(listObj["mode"]?.stringValue == "headless")
            #expect(listObj["total_count"]?.intValue == 2)
            let listedPhotos = try #require(listObj["photos"]?.arrayValue)
            #expect(listedPhotos.count == 2)
            let rafEntry = listedPhotos.compactMap(\.objectValue).first { $0["filename"]?.stringValue == "DSCF0475.raf" }
            #expect(rafEntry?["file_type"]?.stringValue == "raw")
            #expect(rafEntry?["paired_companion"]?.stringValue == "DSCF0475.JPG")

            // 3. get_photo_metadata (Fujifilm X-E5 MakerNotes + active_recipe)
            let metaRes = try await service.callTool(
                name: "get_photo_metadata",
                arguments: ["photo_path": .string(rafURL.path)]
            )
            #expect(metaRes.isError == false)
            let metaObj = try parseJSONText(from: metaRes)
            let metaInner = try #require(metaObj["metadata"]?.objectValue)
            #expect(metaInner["camera_make"]?.stringValue == "FUJIFILM")
            #expect(metaInner["camera_model"]?.stringValue == "X-E5")
            let fuji = try #require(metaInner["fuji"]?.objectValue)
            #expect(fuji["film_mode"]?.stringValue == "Classic Neg")
            #expect(metaObj["active_recipe"]?.objectValue != nil)
            let initialActiveHash = try #require(metaObj["active_recipe_hash"]?.stringValue)

            // 4. get_photo_analysis (256-bin histograms, stats, dominant colors, hypothetical recipe_patch)
            let analysisBaseRes = try await service.callTool(
                name: "get_photo_analysis",
                arguments: [
                    "photo_path": .string(rafURL.path),
                    "max_long_edge": .int(512),
                ]
            )
            #expect(analysisBaseRes.isError == false)
            let analysisBase = try parseJSONText(from: analysisBaseRes)
            let histLuma = try #require(analysisBase["histogram_luma"]?.arrayValue)
            #expect(histLuma.count == 256)
            let aW = try #require(analysisBase["width"]?.intValue)
            let aH = try #require(analysisBase["height"]?.intValue)
            let lumaSum = histLuma.compactMap(\.intValue).reduce(0, +)
            #expect(lumaSum == aW * aH)
            let domColors = try #require(analysisBase["dominant_colors"]?.arrayValue)
            #expect(!domColors.isEmpty)
            let baseMeanLuma = try #require(analysisBase["mean_luminance"]?.doubleValue)

            let analysisBrightRes = try await service.callTool(
                name: "get_photo_analysis",
                arguments: [
                    "photo_path": .string(rafURL.path),
                    "max_long_edge": .int(512),
                    "recipe_patch": .object(["light": .object(["exposure": .double(1.2)])]),
                ]
            )
            #expect(analysisBrightRes.isError == false)
            let analysisBright = try parseJSONText(from: analysisBrightRes)
            let brightMeanLuma = try #require(analysisBright["mean_luminance"]?.doubleValue)
            #expect(brightMeanLuma > baseMeanLuma + 0.05)

            // 5. render_photo_preview (returns valid base64 JPEG image block + metadata, supports hypothetical patch)
            let previewRes = try await service.callTool(
                name: "render_photo_preview",
                arguments: [
                    "photo_path": .string(rafURL.path),
                    "max_long_edge": .int(512),
                    "format": .string("jpeg"),
                    "quality": .int(85),
                    "recipe_patch": .object([
                        "film_sim": .object(["profile_id": .string("classic_neg"), "strength": .double(0.9)]),
                        "light": .object(["shadows": .double(20)]),
                    ]),
                ]
            )
            #expect(previewRes.isError == false)
            let previewMeta = try parseJSONText(from: previewRes)
            #expect(previewMeta["format"]?.stringValue == "jpeg")
            #expect(previewMeta["profile_id"]?.stringValue == "classic_neg")
            #expect(previewMeta["recipe_hash"]?.stringValue != initialActiveHash)

            var decodedPreviewCG: CGImage?
            for block in previewRes.content {
                if case .image(let base64, let mime) = block {
                    #expect(mime == "image/jpeg")
                    let imgData = try #require(Data(base64Encoded: base64))
                    let imgSrc = try #require(CGImageSourceCreateWithData(imgData as CFData, nil))
                    decodedPreviewCG = CGImageSourceCreateImageAtIndex(imgSrc, 0, nil)
                }
            }
            let previewCG = try #require(decodedPreviewCG)
            #expect(max(previewCG.width, previewCG.height) <= 512)
            #expect(max(previewCG.width, previewCG.height) >= 480)
            #expect(previewCG.height > previewCG.width)

            // 6. propose_edit (single + A/B variants; NEVER mutates active_recipe!)
            let propSingleRes = try await service.callTool(
                name: "propose_edit",
                arguments: [
                    "photo_path": .string(rafURL.path),
                    "title": .string("Lift Shadows"),
                    "rationale": .string("Opens up shadow detail while keeping Classic Neg contrast."),
                    "recipe_patch": .object([
                        "film_sim": .object(["profile_id": .string("classic_neg")]),
                        "light": .object(["shadows": .double(25)]),
                    ]),
                ]
            )
            #expect(propSingleRes.isError == false)
            let propSingleObj = try parseJSONText(from: propSingleRes)
            #expect(propSingleObj["pending_proposal_count"]?.intValue == 1)
            let firstProposal = try #require(propSingleObj["proposals"]?.arrayValue?.first?.objectValue)
            let firstPropId = try #require(firstProposal["proposal_id"]?.stringValue)
            let changedFields = try #require(firstProposal["changed_fields"]?.arrayValue).compactMap(\.stringValue)
            #expect(changedFields.contains("film_sim.profile_id"))
            #expect(changedFields.contains("light.shadows"))

            // Submit A/B variants
            let propABRes = try await service.callTool(
                name: "propose_edit",
                arguments: [
                    "photo_path": .string(rafURL.path),
                    "variants": .array([
                        .object([
                            "title": .string("Variant A — Classic Chrome"),
                            "rationale": .string("Muted documentary tones."),
                            "recipe_patch": .object(["film_sim": .object(["profile_id": .string("classic_chrome")])]),
                        ]),
                        .object([
                            "title": .string("Variant B — Acros"),
                            "rationale": .string("High-contrast monochrome."),
                            "recipe_patch": .object(["film_sim": .object(["profile_id": .string("acros")])]),
                        ]),
                    ]),
                ]
            )
            #expect(propABRes.isError == false)
            let propABObj = try parseJSONText(from: propABRes)
            #expect(propABObj["pending_proposal_count"]?.intValue == 3)

            // Verify active_recipe was NEVER mutated by proposals!
            let sidecarAfterProp = try SidecarStore().loadSidecar(for: rafURL)
            #expect(sidecarAfterProp.activeRecipe.canonicalHash() == initialActiveHash)
            #expect(sidecarAfterProp.pendingProposals.count == 3)

            // 7. clear_proposals (dismiss single by ID, then clear remaining)
            let clearOneRes = try await service.callTool(
                name: "clear_proposals",
                arguments: [
                    "photo_path": .string(rafURL.path),
                    "proposal_id": .string(firstPropId),
                ]
            )
            #expect(clearOneRes.isError == false)
            let clearOneObj = try parseJSONText(from: clearOneRes)
            #expect(clearOneObj["removed_count"]?.intValue == 1)
            #expect(clearOneObj["remaining_proposal_count"]?.intValue == 2)

            let clearAllRes = try await service.callTool(
                name: "clear_proposals",
                arguments: ["photo_path": .string(rafURL.path)]
            )
            #expect(clearAllRes.isError == false)
            let clearAllObj = try parseJSONText(from: clearAllRes)
            #expect(clearAllObj["removed_count"]?.intValue == 2)
            #expect(clearAllObj["remaining_proposal_count"]?.intValue == 0)

            // 8. list_film_profiles & 9. save_recipe_preset
            let profilesBeforeRes = try await service.callTool(name: "list_film_profiles", arguments: [:])
            #expect(profilesBeforeRes.isError == false)
            let profilesBefore = try parseJSONText(from: profilesBeforeRes)
            let luts = try #require(profilesBefore["film_profiles"]?.arrayValue)
            let lutIds = Set(luts.compactMap { $0.objectValue?["profile_id"]?.stringValue })
            #expect(lutIds.contains("classic_neg"))
            #expect(lutIds.contains("acros"))
            #expect(lutIds.contains("provia"))
            #expect(profilesBefore["presets"]?.arrayValue?.isEmpty == true)

            let savePresetRes = try await service.callTool(
                name: "save_recipe_preset",
                arguments: [
                    "name": .string("Tokyo Dusk"),
                    "description": .string("Warm Classic Neg with lifted shadows."),
                    "tags": .array([.string("street"), .string("warm")]),
                    "recipe_patch": .object([
                        "film_sim": .object(["profile_id": .string("classic_neg")]),
                        "white_balance": .object(["fuji_wb_r": .int(2), "fuji_wb_b": .int(-3)]),
                    ]),
                ]
            )
            #expect(savePresetRes.isError == false)
            let savePresetObj = try parseJSONText(from: savePresetRes)
            let savedPresetId = try #require(savePresetObj["preset"]?.objectValue?["preset_id"]?.stringValue)
            #expect(savedPresetId == "tokyo_dusk")

            // Confirm saved preset shows up in list_film_profiles
            let profilesAfterRes = try await service.callTool(name: "list_film_profiles", arguments: [:])
            let profilesAfter = try parseJSONText(from: profilesAfterRes)
            let savedPresets = try #require(profilesAfter["presets"]?.arrayValue)
            #expect(savedPresets.count == 1)
            #expect(savedPresets.first?.objectValue?["preset_id"]?.stringValue == "tokyo_dusk")

            // 10. propose_batch_edits (shared batch_id across both photos, active_recipe untouched)
            let batchRes = try await service.callTool(
                name: "propose_batch_edits",
                arguments: [
                    "photo_paths": .array([.string(rafURL.path), .string(jpgURL.path)]),
                    "title": .string("Match Shoot WB"),
                    "rationale": .string("Consistent daylight warmth across the sequence."),
                    "recipe_patch": .object([
                        "white_balance": .object(["temp_shift": .double(300)]),
                    ]),
                ]
            )
            #expect(batchRes.isError == false)
            let batchObj = try parseJSONText(from: batchRes)
            let batchId = try #require(batchObj["batch_id"]?.stringValue)
            #expect(batchObj["count"]?.intValue == 2)

            let rafScBatch = try SidecarStore().loadSidecar(for: rafURL)
            let jpgScBatch = try SidecarStore().loadSidecar(for: jpgURL)
            #expect(rafScBatch.pendingProposals.contains { $0.batchId == batchId })
            #expect(jpgScBatch.pendingProposals.contains { $0.batchId == batchId })
            #expect(rafScBatch.activeRecipe.canonicalHash() == initialActiveHash)

            // 11. propose_culling_flags (NEVER overwrites user's existing rating or flag!)
            let store = SidecarStore()
            var preCullSidecar = try store.loadSidecar(for: rafURL)
            preCullSidecar.culling.rating = 4
            preCullSidecar.culling.flag = .pick
            _ = try store.saveSidecar(preCullSidecar, for: rafURL)

            let cullRes = try await service.callTool(
                name: "propose_culling_flags",
                arguments: [
                    "suggestions": .array([
                        .object([
                            "photo_path": .string(rafURL.path),
                            "suggested_flag": .string("reject"),
                            "suggested_rating": .int(2),
                            "reason": .string("Slight motion blur in background."),
                            "confidence": .double(0.72),
                        ]),
                    ]),
                ]
            )
            #expect(cullRes.isError == false)
            let postCullSidecar = try store.loadSidecar(for: rafURL)
            #expect(postCullSidecar.culling.rating == 4, "Agent must NEVER overwrite user rating")
            #expect(postCullSidecar.culling.flag == .pick, "Agent must NEVER overwrite user flag")
            let suggestion = try #require(postCullSidecar.culling.agentCullSuggestion)
            #expect(suggestion.suggestedFlag == .reject)
            #expect(suggestion.suggestedRating == 2)
            #expect(suggestion.rationale.contains("motion blur"))

            // 12. export_photos:
            // (a) Must REFUSE when confirm_export is omitted
            let expMissingConfirm = try await service.callTool(
                name: "export_photos",
                arguments: [
                    "photo_path": .string(rafURL.path),
                    "output_dir": .string(exportsDir.path),
                ]
            )
            #expect(expMissingConfirm.isError == true)

            // (b) Must REFUSE when confirm_export == false
            let expFalseConfirm = try await service.callTool(
                name: "export_photos",
                arguments: [
                    "photo_path": .string(rafURL.path),
                    "output_dir": .string(exportsDir.path),
                    "confirm_export": .bool(false),
                ]
            )
            #expect(expFalseConfirm.isError == true)

            // (c) Must REFUSE overwriting original source image (output_dir == photosDir, JPEG over DSCF0475.JPG)
            let expOverwriteSource = try await service.callTool(
                name: "export_photos",
                arguments: [
                    "photo_path": .string(jpgURL.path),
                    "output_dir": .string(photosDir.path),
                    "confirm_export": .bool(true),
                    "format": .string("jpeg"),
                    "overwrite": .bool(true),
                    "max_long_edge": .int(400),
                ]
            )
            #expect(expOverwriteSource.isError == true)

            // (d) Succeeds when confirm_export == true to clean temp output_dir
            let expOK = try await service.callTool(
                name: "export_photos",
                arguments: [
                    "photo_paths": .array([.string(rafURL.path)]),
                    "output_dir": .string(exportsDir.path),
                    "confirm_export": .bool(true),
                    "format": .string("jpeg"),
                    "quality": .int(90),
                    "color_space": .string("display_p3"),
                    "max_long_edge": .int(600),
                    "preserve_exif": .bool(true),
                    "filename_suffix": .string("_mcp"),
                ]
            )
            #expect(expOK.isError == false)
            let expObj = try parseJSONText(from: expOK)
            #expect(expObj["exported_count"]?.intValue == 1)
            let exportedFileURL = exportsDir.appendingPathComponent("DSCF0475_mcp.jpg")
            #expect(FileManager.default.fileExists(atPath: exportedFileURL.path))

            let expSrc = try #require(CGImageSourceCreateWithURL(exportedFileURL as CFURL, nil))
            let expCG = try #require(CGImageSourceCreateImageAtIndex(expSrc, 0, nil))
            #expect(max(expCG.width, expCG.height) == 600)
            #expect(expCG.colorSpace?.name == CGColorSpace.displayP3)
            let expProps = try #require(CGImageSourceCopyPropertiesAtIndex(expSrc, 0, nil) as? [CFString: Any])
            let expTIFF = try #require(expProps[kCGImagePropertyTIFFDictionary] as? [CFString: Any])
            #expect((expTIFF[kCGImagePropertyTIFFSoftware] as? String) == "Koma")

            // Copied source RAF inside temp workspace itself was never modified
            #expect(try Self.sha256Hex(of: rafURL) == rafBeforeHash)
        }

        // Real workspace raw/ and raw/.koma/ must remain 100% byte-identical
        let afterRawHashes = try Self.snapshotRawHashes()
        #expect(afterRawHashes == beforeRawHashes)
    }
}
