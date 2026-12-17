import Foundation
import KomaCore
import KomaMCPLib
import KomaMetal
@testable import KomaStudio
import Testing

@Suite("KomaApp StudioModel & Live IPC Integration")
struct KomaAppTests {
    private func makeTempFixture() throws -> (root: URL, photosDir: URL, presetsDir: URL, rawA: URL, jpgA: URL, jpgB: URL) {
        let shortId = String(UUID().uuidString.replacingOccurrences(of: "-", with: "").prefix(8))
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("koma-app-test-\(shortId)", isDirectory: true)
        let photosDir = root.appendingPathComponent("photos", isDirectory: true)
        let presetsDir = root.appendingPathComponent("presets", isDirectory: true)
        try FileManager.default.createDirectory(at: photosDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: presetsDir, withIntermediateDirectories: true)

        let canonicalPhotosDir = photosDir.standardizedFileURL.resolvingSymlinksInPath()
        let canonicalPresetsDir = presetsDir.standardizedFileURL.resolvingSymlinksInPath()

        // Minimal dummy image files in isolated temp directory (never touches project raw/)
        let rawA = canonicalPhotosDir.appendingPathComponent("DSCF0100.RAF")
        let jpgA = canonicalPhotosDir.appendingPathComponent("DSCF0100.JPG")
        let jpgB = canonicalPhotosDir.appendingPathComponent("DSCF0200.JPG")
        try Data("FUJIFILMCCD-RAW-DUMMY".utf8).write(to: rawA)
        try Data([0xFF, 0xD8, 0xFF, 0xD9]).write(to: jpgA)
        try Data([0xFF, 0xD8, 0xFF, 0xD9]).write(to: jpgB)

        return (root, canonicalPhotosDir, canonicalPresetsDir, rawA, jpgA, jpgB)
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

    @Test("StudioModel browsing, RAW+JPEG stacking, culling, Undo/Redo coalescing, Snapshots, Presets, and Sync")
    @MainActor
    func testStudioModelCoreWorkflow() throws {
        let fx = try makeTempFixture()
        defer { try? FileManager.default.removeItem(at: fx.root) }

        let model = StudioModel(
            sidecarStore: SidecarStore(),
            presetStore: PresetStore(presetsDirectory: fx.presetsDir),
            initializeGPU: false
        )

        model.openFolder(fx.photosDir)
        #expect(model.entries.count == 3)
        #expect(model.filteredEntries.count == 3)

        // Stack RAW+JPEG collapses paired companion JPEG
        model.stackRawAndJpeg = true
        #expect(model.filteredEntries.count == 2)
        #expect(model.filteredEntries.contains { $0.path == fx.rawA.path })
        #expect(!model.filteredEntries.contains { $0.path == fx.jpgA.path })
        model.stackRawAndJpeg = false

        // Select rawA and perform a coalesced drag edit session
        model.selectActivePhoto(path: fx.rawA.path, openDevelop: true)
        #expect(model.activePath == fx.rawA.path)
        #expect(model.workspaceMode == .develop)

        model.beginEditSession(label: "Exposure")
        model.updateDisplayedRecipe { $0.light.exposure = 0.25 }
        model.updateDisplayedRecipe { $0.light.exposure = 0.65 }
        model.commitEditSession()

        #expect(model.activeRecipe.light.exposure == 0.65)
        #expect(model.canUndo == true)
        #expect(model.undoLabel == "Exposure")

        // Undo reverts the entire drag session in a single step
        model.undo()
        #expect(model.activeRecipe.light.exposure == 0.0)
        #expect(model.canRedo == true)

        // Redo restores 0.65 EV
        model.redo()
        #expect(model.activeRecipe.light.exposure == 0.65)

        // Culling rating & flag persist to sidecar and filter bar respects them
        model.setRating(4, for: [fx.rawA.path])
        model.setFlag(.pick, for: [fx.rawA.path])
        model.minRatingFilter = 4
        model.flagFilter = .pick
        #expect(model.filteredEntries.map(\.path) == [fx.rawA.path])
        model.minRatingFilter = 0
        model.flagFilter = .all

        // Snapshot creation & restore
        model.createSnapshot(name: "Warm Checkpoint")
        #expect(model.activeSidecar?.snapshots.count == 1)
        model.performAtomicEdit(label: "Contrast Boost") { $0.light.contrast = 35 }
        #expect(model.activeRecipe.light.contrast == 35)
        if let snap = model.activeSidecar?.snapshots.first {
            model.restoreSnapshot(snap)
        }
        #expect(model.activeRecipe.light.contrast == 0)
        #expect(model.activeRecipe.light.exposure == 0.65)

        // Save preset and sync selected categories to jpgB
        model.savePreset(name: "Studio Test Look", description: "Unit test preset")
        #expect(model.presets.contains { $0.name == "Studio Test Look" })

        model.syncRecipe(model.activeRecipe, categories: [.light], to: [fx.jpgB.path])
        let syncedSidecar = try model.sidecarStore.loadSidecar(for: fx.jpgB)
        #expect(syncedSidecar.activeRecipe.light.exposure == 0.65)
    }

    @Test("Live StudioIPCBridge <-> KomaMCPService end-to-end proposal review, tweaking, Undo, batch & culling")
    func testLiveStudioIPCIntegration() async throws {
        let fx = try makeTempFixture()
        let shortId = String(UUID().uuidString.replacingOccurrences(of: "-", with: "").prefix(8))
        let socketURL = URL(fileURLWithPath: "/tmp/koma-app-ipc-\(shortId).sock")

        defer {
            try? FileManager.default.removeItem(at: fx.root)
            try? FileManager.default.removeItem(at: socketURL)
        }

        let (model, bridge) = await MainActor.run {
            let m = StudioModel(
                sidecarStore: SidecarStore(),
                presetStore: PresetStore(presetsDirectory: fx.presetsDir),
                initializeGPU: false
            )
            m.openFolder(fx.photosDir, selectPhotoPath: fx.rawA.path, enterDevelop: true)
            m.setRating(3, for: [fx.rawA.path])
            m.setFlag(.pick, for: [fx.rawA.path])
            let b = StudioIPCBridge(model: m, socketURL: socketURL)
            return (m, b)
        }

        try await MainActor.run {
            try bridge.start()
        }
        defer {
            Task { @MainActor in
                bridge.stop()
            }
        }

        let service = KomaMCPService(
            socketURL: socketURL,
            forceHeadless: false,
            defaultFolderURL: fx.photosDir,
            presetStore: PresetStore(presetsDirectory: fx.presetsDir),
            ipcTimeout: 3.0
        )
        #expect(service.ipcClient.isServerAlive() == true)

        // 1. get_studio_state reflects live StudioModel
        let stateRes = try await service.callTool(name: "get_studio_state", arguments: [:])
        #expect(stateRes.isError == false)
        let stateObj = try parseJSONText(from: stateRes)
        #expect(stateObj["mode"]?.stringValue == "live")
        #expect(stateObj["active_photo"]?.stringValue == fx.rawA.path)

        // 2. list_photos forwards live with rating filter
        let listRes = try await service.callTool(
            name: "list_photos",
            arguments: ["min_rating": .int(3)]
        )
        #expect(listRes.isError == false)
        let listObj = try parseJSONText(from: listRes)
        #expect(listObj["mode"]?.stringValue == "live")
        #expect(listObj["filtered_count"]?.intValue == 1)

        // 3. propose_edit with A/B variants updates StudioModel live
        let propRes = try await service.callTool(
            name: "propose_edit",
            arguments: [
                "photo_path": .string(fx.rawA.path),
                "variants": .array([
                    .object([
                        "title": .string("Classic Chrome Moody"),
                        "rationale": .string("Lift shadows slightly and add subtle warmth."),
                        "recipe_patch": .object([
                            "light": .object([
                                "exposure": .double(0.35),
                                "shadows": .double(18),
                            ]),
                            "white_balance": .object([
                                "fuji_wb_r": .int(2),
                                "fuji_wb_b": .int(-1),
                            ]),
                        ]),
                    ]),
                    .object([
                        "title": .string("Acros High Contrast"),
                        "rationale": .string("Punchy monochrome look."),
                        "recipe_patch": .object([
                            "light": .object(["contrast": .double(28)]),
                        ]),
                    ]),
                ]),
            ]
        )
        #expect(propRes.isError == false)
        let propObj = try parseJSONText(from: propRes)
        #expect(propObj["mode"]?.stringValue == "live")
        #expect(propObj["accepted_by_gui"]?.boolValue == true)

        // Verify live UI state, delta badges, live slider tweak, Accept -> single Undo step
        await MainActor.run {
            #expect(model.pendingProposals.count == 2)
            #expect(model.activeProposal?.title == "Classic Chrome Moody")
            #expect(model.beforeAfterMode == .split)
            #expect(model.beforeSource == .activeBeforeProposal)
            #expect(model.activeChangedFields.contains("light.exposure"))
            #expect(model.activeChangedFields.contains("light.shadows"))
            #expect(model.displayedRecipe.light.exposure == 0.35)

            // User tweaks exposure slightly before accepting
            model.updateDisplayedRecipe { $0.light.exposure = 0.45 }
            #expect(model.isProposalTweaked == true)
            #expect(model.activeRecipe.light.exposure == 0.0) // base untouched until Accept

            // Save proposal as snapshot without committing
            model.saveActiveProposalAsSnapshot()
            #expect(model.activeSidecar?.snapshots.count == 1)

            // Accept commits tweaked recipe in a single Undo step
            model.acceptActiveProposal()
            #expect(model.activeRecipe.light.exposure == 0.45)
            #expect(model.activeRecipe.light.shadows == 18)
            #expect(model.pendingProposals.count == 1)
            #expect(model.canUndo == true)
            #expect(model.undoLabel == "Accept Proposal: Classic Chrome Moody")
        }

        // 4. clear_proposals removes remaining B proposal live
        let clearRes = try await service.callTool(
            name: "clear_proposals",
            arguments: ["photo_path": .string(fx.rawA.path)]
        )
        #expect(clearRes.isError == false)
        await MainActor.run {
            #expect(model.pendingProposals.isEmpty)
            // Single Undo restores exact pre-proposal neutral recipe
            model.undo()
            #expect(model.activeRecipe.light.exposure == 0.0)
            #expect(model.activeRecipe.light.shadows == 0.0)
        }

        // 5. propose_batch_edits populates batchGroups and selective accept works
        let batchRes = try await service.callTool(
            name: "propose_batch_edits",
            arguments: [
                "photo_paths": .array([.string(fx.rawA.path), .string(fx.jpgB.path)]),
                "title": .string("Evening Series Match"),
                "rationale": .string("Unify highlight rolloff across the set."),
                "recipe_patch": .object(["light": .object(["highlights": .double(-22)])]),
            ]
        )
        #expect(batchRes.isError == false)
        let batchObj = try parseJSONText(from: batchRes)
        #expect(batchObj["queued_in_gui"]?.boolValue == true)

        await MainActor.run {
            #expect(model.batchGroups.count == 1)
            let group = model.batchGroups[0]
            #expect(group.items.count == 2)
            // Accept only jpgB from the batch
            if let itemB = group.items.first(where: { $0.photoPath == fx.jpgB.path }) {
                model.acceptBatchProposals(batchId: group.batchId, selectedItemIds: [itemB.id])
            }
            let scB = try? model.sidecarStore.loadSidecar(for: fx.jpgB)
            #expect(scB?.activeRecipe.light.highlights == -22)
        }

        // 6. propose_culling_flags never overwrites user rating/flag and surfaces suggestion live
        let cullRes = try await service.callTool(
            name: "propose_culling_flags",
            arguments: [
                "suggestions": .array([
                    .object([
                        "photo_path": .string(fx.rawA.path),
                        "suggested_flag": .string("reject"),
                        "suggested_rating": .int(1),
                        "rationale": .string("Slight motion blur detected."),
                    ]),
                ]),
            ]
        )
        #expect(cullRes.isError == false)
        await MainActor.run {
            // Existing user rating (3) & flag (.pick) MUST be intact
            #expect(model.activeSidecar?.culling.rating == 3)
            #expect(model.activeSidecar?.culling.flag == .pick)
            #expect(model.activeCullSuggestion?.suggestedFlag == .reject)
            #expect(model.activeCullSuggestion?.suggestedRating == 1)

            // User explicitly applies suggestion
            model.applyCullSuggestion(for: fx.rawA.path)
            #expect(model.activeSidecar?.culling.flag == .reject)
            #expect(model.activeSidecar?.culling.rating == 1)
            #expect(model.activeCullSuggestion == nil)
        }

        // 7. save_recipe_preset notifies GUI via notify_presets_changed and reloads preset library live
        let presetRes = try await service.callTool(
            name: "save_recipe_preset",
            arguments: [
                "name": .string("Agent Golden Hour"),
                "description": .string("Warm late-afternoon grade"),
                "recipe": .object(["light": .object(["exposure": .double(0.2)])]),
            ]
        )
        #expect(presetRes.isError == false)
        await MainActor.run {
            #expect(model.presets.contains { $0.name == "Agent Golden Hour" })
            bridge.stop()
            #expect(model.ipcServerActive == false)
        }
    }

    @Test("ToneCurveInteraction click inserts interior point without dragging outer highlight endpoint")
    func testToneCurveClickInsertsAndDragsInteriorPoint() throws {
        let plotSize = CGSize(width: 260, height: 150)
        let pad: CGFloat = 10
        let linear = ToneCurveSettings.defaultLinearCurve // [(0, 0), (1, 1)]

        // Click near highlights (x = 0.75, y = 0.70)
        let clickLoc = CGPoint(
            x: pad + 0.75 * plotSize.width,
            y: pad + (1.0 - 0.70) * plotSize.height
        )
        let started = ToneCurveInteraction.beginDrag(
            at: clickLoc,
            plotSize: plotSize,
            pad: pad,
            points: linear
        )
        #expect(started.insertedNewPoint == true)
        #expect(started.points.count == 3)
        #expect(started.draggedIndex == 1)
        // Outer endpoints must remain untouched
        #expect(abs(started.points[0].x - 0.0) < 1e-6 && abs(started.points[0].y - 0.0) < 1e-6)
        #expect(abs(started.points[2].x - 1.0) < 1e-6 && abs(started.points[2].y - 1.0) < 1e-6)
        #expect(abs(started.points[1].x - 0.75) < 1e-3 && abs(started.points[1].y - 0.70) < 1e-3)

        // Drag the newly inserted point downward to soften highlights (x = 0.72, y = 0.58)
        let dragLoc = CGPoint(
            x: pad + 0.72 * plotSize.width,
            y: pad + (1.0 - 0.58) * plotSize.height
        )
        let dragged = ToneCurveInteraction.updateDrag(
            at: dragLoc,
            plotSize: plotSize,
            pad: pad,
            points: started.points,
            draggedIndex: started.draggedIndex
        )
        #expect(dragged.count == 3)
        #expect(abs(dragged[0].x - 0.0) < 1e-6 && abs(dragged[0].y - 0.0) < 1e-6)
        #expect(abs(dragged[1].x - 0.72) < 1e-3 && abs(dragged[1].y - 0.58) < 1e-3)
        #expect(abs(dragged[2].x - 1.0) < 1e-6 && abs(dragged[2].y - 1.0) < 1e-6)

        // Clicking a second time in shadows (x = 0.25, y = 0.30) inserts a 4th point at index 1
        let shadowClick = CGPoint(
            x: pad + 0.25 * plotSize.width,
            y: pad + (1.0 - 0.30) * plotSize.height
        )
        let second = ToneCurveInteraction.beginDrag(
            at: shadowClick,
            plotSize: plotSize,
            pad: pad,
            points: dragged
        )
        #expect(second.insertedNewPoint == true)
        #expect(second.points.count == 4)
        #expect(second.draggedIndex == 1)

        // Validate resulting curve satisfies KomaCore strict monotonicity rules
        let curve = ToneCurveSettings(master: second.points)
        try curve.validate()

        // Clicking right on the top-right outer endpoint (1, 1) grabs index 3 without adding a point
        let outerClick = CGPoint(x: pad + plotSize.width, y: pad)
        let outerHit = ToneCurveInteraction.beginDrag(
            at: outerClick,
            plotSize: plotSize,
            pad: pad,
            points: second.points
        )
        #expect(outerHit.insertedNewPoint == false)
        #expect(outerHit.draggedIndex == 3)
        #expect(outerHit.points.count == 4)
    }

    @Test("StudioModel zoom toggle and ExportSheet sibling exports/ destination resolution")
    @MainActor
    func testZoomToggleAndExportDestinationDefaults() throws {
        let fx = try makeTempFixture()
        defer { try? FileManager.default.removeItem(at: fx.root) }

        let siblingExports = fx.root.appendingPathComponent("exports", isDirectory: true)
        try FileManager.default.createDirectory(at: siblingExports, withIntermediateDirectories: true)

        let resolvedExportDir = ExportSheet.defaultDestinationFolder(for: fx.photosDir)
        #expect(
            resolvedExportDir.standardizedFileURL.resolvingSymlinksInPath().path
                == siblingExports.standardizedFileURL.resolvingSymlinksInPath().path
        )

        let model = StudioModel(
            sidecarStore: SidecarStore(),
            presetStore: PresetStore(presetsDirectory: fx.presetsDir),
            initializeGPU: false
        )
        #expect(model.zoomMode == .fit)
        model.toggleZoomFit100()
        #expect(model.zoomMode == .actualPixels)
        model.toggleZoomFit100()
        #expect(model.zoomMode == .fit)
    }

    @Test("Milestone 7: StudioModel mutually exclusive overlay modes, Guided Upright solve, and selective-category Develop presets")
    @MainActor
    func testMilestone7OverlayModesGuidedSolveAndSelectivePresets() throws {
        let fx = try makeTempFixture()
        defer { try? FileManager.default.removeItem(at: fx.root) }

        let model = StudioModel(
            sidecarStore: SidecarStore(),
            presetStore: PresetStore(presetsDirectory: fx.presetsDir),
            initializeGPU: false
        )
        model.openFolder(fx.photosDir, selectPhotoPath: fx.rawA.path, enterDevelop: true)

        // 1. Mutually exclusive overlay toggles (Crop, Color Eyedropper, Guided Perspective) + Esc exit
        model.toggleCropMode()
        #expect(model.isCropMode == true)
        #expect(model.isColorPickerMode == false)
        #expect(model.isGuidedPerspectiveMode == false)

        model.toggleColorPickerMode()
        #expect(model.isCropMode == false)
        #expect(model.isColorPickerMode == true)
        #expect(model.isGuidedPerspectiveMode == false)

        model.toggleGuidedPerspectiveMode()
        #expect(model.isCropMode == false)
        #expect(model.isColorPickerMode == false)
        #expect(model.isGuidedPerspectiveMode == true)

        #expect(model.exitActiveCanvasModes() == true)
        #expect(model.isCropMode == false && model.isColorPickerMode == false && model.isGuidedPerspectiveMode == false)
        #expect(model.exitActiveCanvasModes() == false)

        // 2. Multi-band eyedropper style HSL drag session coalesces into a single Undo step
        let tealSample = ColorBandSampler.sample(srgb: SIMD3<Float>(0.10, 0.50, 0.85))
        model.beginEditSession(label: "Eyedropper Saturation")
        for stepDelta in [15.0, 40.0] {
            model.updateDisplayedRecipe { r in
                for (band, w) in tealSample.bandWeights {
                    var adj = HSLBandAdjustment()
                    adj.saturation = (stepDelta * w).rounded()
                    r.hsl[band.rawValue] = adj
                }
            }
        }
        model.commitEditSession()
        #expect((model.activeRecipe.hsl["blue"]?.saturation ?? 0) > 5)
        #expect((model.activeRecipe.hsl["aqua"]?.saturation ?? 0) > 5)
        #expect(model.undoLabel == "Eyedropper Saturation")
        model.undo()
        #expect(model.activeRecipe.hsl.isEmpty)

        // 3. applyGuidedPerspectiveSolve computes & persists vertical keystone + straighten in 1 Undo step
        let truth = GeometrySettings(straightenDeg: 3.0, perspectiveVertical: 48.0, constrainCrop: false)
        let dims = model.activeRotatedDimensions()
        let l0 = try #require(PerspectiveTransform.inverseMap(normalizedPoint: CGPoint(x: 0.25, y: 0.2), width: dims.width, height: dims.height, geometry: truth))
        let l1 = try #require(PerspectiveTransform.inverseMap(normalizedPoint: CGPoint(x: 0.25, y: 0.8), width: dims.width, height: dims.height, geometry: truth))
        let r0 = try #require(PerspectiveTransform.inverseMap(normalizedPoint: CGPoint(x: 0.75, y: 0.2), width: dims.width, height: dims.height, geometry: truth))
        let r1 = try #require(PerspectiveTransform.inverseMap(normalizedPoint: CGPoint(x: 0.75, y: 0.8), width: dims.width, height: dims.height, geometry: truth))
        model.guidedLines = [GuidedLine(start: l0, end: l1), GuidedLine(start: r0, end: r1)]
        model.applyGuidedPerspectiveSolve()

        #expect(abs(model.activeRecipe.geometry.straightenDeg - 3.0) < 0.5)
        #expect(abs(model.activeRecipe.geometry.perspectiveVertical - 48.0) < 2.0)
        #expect(model.undoLabel == "Guided Upright")

        // 4. Selective-category savePreset (default excludes Geometry; explicit [.geometry] includes it)
        model.performAtomicEdit(label: "Color Look") { r in
            r.light.exposure = 0.4
            r.color.vibrance = 18
        }

        // Default selection (defaultSyncSelection) omits Geometry/Perspective
        model.savePreset(name: "Architectural Color", description: "Look only")
        let lookOnly = try #require(model.presets.first { $0.name == "Architectural Color" })
        #expect(lookOnly.recipe.light.exposure == 0.4)
        #expect(lookOnly.recipe.color.vibrance == 18)
        #expect(lookOnly.recipe.geometry.isIdentity, "Default preset selection must exclude Crop/Perspective")

        // Updating same name with .geometry included overwrites cleanly
        model.savePreset(
            name: "Architectural Color",
            description: "Look + Upright",
            categories: Set(RecipeCategory.allCases)
        )
        let updated = try #require(model.presets.first { $0.name == "Architectural Color" })
        #expect(updated.description == "Look + Upright")
        #expect(abs(updated.recipe.geometry.perspectiveVertical - 48.0) < 2.0)
        #expect(model.presets.filter { $0.name == "Architectural Color" }.count == 1)
    }
}
