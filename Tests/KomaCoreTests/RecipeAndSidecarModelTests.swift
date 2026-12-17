import Foundation
import Testing
@testable import KomaCore

@Suite("Models, Sidecar & IPC Schema Tests")
struct RecipeAndSidecarModelTests {
    private static var repoRootURL: URL {
        // Tests/KomaCoreTests/RecipeAndSidecarModelTests.swift -> repo root
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
    }

    // MARK: - JSONValue

    @Test func jsonValueRoundTripAllCases() throws {
        let original: JSONValue = [
            "null_val": nil,
            "bool_true": true,
            "bool_false": false,
            "int_val": -42,
            "double_val": 3.1415,
            "string_val": "classic_neg",
            "array_val": [1, 2.5, "three", true, nil],
            "nested": ["k": "v"],
        ]
        let data = try JSONEncoder().encode(original)
        let decoded = try JSONDecoder().decode(JSONValue.self, from: data)
        #expect(decoded == original)
        #expect(decoded.objectValue?["null_val"]?.isNull == true)
        #expect(decoded.objectValue?["bool_true"]?.boolValue == true)
        #expect(decoded.objectValue?["bool_false"]?.boolValue == false)
        #expect(decoded.objectValue?["int_val"]?.intValue == -42)
        #expect(decoded.objectValue?["double_val"]?.doubleValue == 3.1415)
        #expect(decoded.objectValue?["string_val"]?.stringValue == "classic_neg")
        #expect(decoded.objectValue?["array_val"]?.arrayValue?.count == 5)
    }

    // MARK: - EditRecipe Defaults, Canonical Hash & Null Encoding

    @Test func neutralRecipeDefaultsAndHashDeterminism() throws {
        let r1 = EditRecipe()
        let r2 = EditRecipe()
        #expect(r1.isNeutral)
        #expect(r1.filmSim.profileId == nil)
        #expect(r1.whiteBalance.fujiWbR == 0)
        #expect(r1.whiteBalance.fujiWbB == 0)
        #expect(r1.toneCurve.isIdentity)
        #expect(r1.geometry.isIdentity)
        #expect(r1.canonicalHash() == r2.canonicalHash())
        #expect(r1.canonicalHash().hasPrefix("sha256:"))
        #expect(r1.canonicalHash().count == "sha256:".count + 64)

        // Verify explicit null encoding for optional fields
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let data = try encoder.encode(r1)
        let jsonString = String(decoding: data, as: UTF8.self)
        #expect(jsonString.contains("\"profile_id\":null"))
        #expect(jsonString.contains("\"r\":null"))
        #expect(jsonString.contains("\"g\":null"))
        #expect(jsonString.contains("\"b\":null"))
    }

    @Test func recipePatchAndDiffFields() throws {
        let base = EditRecipe()
        let patched = try base.applyingPatch([
            "film_sim": ["profile_id": "classic_chrome", "strength": 0.85],
            "white_balance": ["fuji_wb_r": 2, "fuji_wb_b": -3],
            "light": ["highlights": -30, "shadows": 25],
            "hsl": ["RED": ["hue": 5, "saturation": -10, "luminance": 0]],
        ])
        #expect(!patched.isNeutral)
        #expect(patched.filmSim.profileId == "classic_chrome")
        #expect(patched.filmSim.strength == 0.85)
        #expect(patched.whiteBalance.fujiWbR == 2)
        #expect(patched.whiteBalance.fujiWbB == -3)
        #expect(patched.light.highlights == -30)
        #expect(patched.light.shadows == 25)
        #expect(patched.hsl["red"]?.hue == 5)
        #expect(patched.hsl["red"]?.saturation == -10)
        #expect(patched.canonicalHash() != base.canonicalHash())

        let diff = base.diffFields(against: patched)
        #expect(diff.contains("film_sim.profile_id"))
        #expect(diff.contains("film_sim.strength"))
        #expect(diff.contains("white_balance.fuji_wb_r"))
        #expect(diff.contains("white_balance.fuji_wb_b"))
        #expect(diff.contains("light.highlights"))
        #expect(diff.contains("light.shadows"))
        #expect(diff.contains("hsl.red.hue"))
        #expect(diff.contains("hsl.red.saturation"))
        #expect(diff == diff.sorted())

        // Resetting an HSL band back to neutral via patch prunes it
        let resetHSL = try patched.applyingPatch([
            "hsl": ["red": ["hue": 0, "saturation": 0, "luminance": 0]],
            "film_sim": ["profile_id": .null],
        ])
        #expect(resetHSL.hsl.isEmpty)
        #expect(resetHSL.filmSim.profileId == nil)
    }

    // MARK: - Strict Validation Bounds & Unknown Key Rejection

    @Test func validationRejectsOutOfRangeValues() {
        let base = EditRecipe()

        #expect(throws: KomaValidationError.self) {
            _ = try base.applyingPatch(["film_sim": ["strength": 1.2]])
        }
        #expect(throws: KomaValidationError.self) {
            _ = try base.applyingPatch(["white_balance": ["fuji_wb_r": 10]])
        }
        #expect(throws: KomaValidationError.self) {
            _ = try base.applyingPatch(["white_balance": ["fuji_wb_b": -10]])
        }
        #expect(throws: KomaValidationError.self) {
            _ = try base.applyingPatch(["white_balance": ["temp_shift": 4500]])
        }
        #expect(throws: KomaValidationError.self) {
            _ = try base.applyingPatch(["light": ["exposure": 6.0]])
        }
        #expect(throws: KomaValidationError.self) {
            _ = try base.applyingPatch(["light": ["shadows": -120.0]])
        }
        #expect(throws: KomaValidationError.self) {
            _ = try base.applyingPatch(["color": ["vibrance": 150.0]])
        }
        #expect(throws: KomaValidationError.self) {
            _ = try base.applyingPatch(["detail": ["sharpening": -1.0]])
        }
        #expect(throws: KomaValidationError.self) {
            _ = try base.applyingPatch(["detail": ["grain_strength": 101.0]])
        }
        #expect(throws: KomaValidationError.self) {
            _ = try base.applyingPatch(["hsl": ["chartreuse": ["hue": 10]]])
        }
        #expect(throws: KomaValidationError.self) {
            _ = try base.applyingPatch(["geometry": ["straighten_deg": 46.0]])
        }
        #expect(throws: KomaValidationError.self) {
            _ = try base.applyingPatch(["geometry": ["rotate_90": 45]])
        }
        #expect(throws: KomaValidationError.self) {
            _ = try base.applyingPatch(["geometry": ["perspective_vertical": 105.0]])
        }
        #expect(throws: KomaValidationError.self) {
            _ = try base.applyingPatch(["geometry": ["perspective_horizontal": -105.0]])
        }
        #expect(throws: KomaValidationError.self) {
            _ = try base.applyingPatch(["geometry": ["perspective_aspect": 120.0]])
        }
        #expect(throws: KomaValidationError.self) {
            _ = try base.applyingPatch(["geometry": ["perspective_scale": 40.0]])
        }
        #expect(throws: KomaValidationError.self) {
            _ = try base.applyingPatch(["geometry": ["perspective_scale": 160.0]])
        }
    }

    @Test func geometryPerspectiveBackwardCompatibilityAndPatchDiff() throws {
        // Legacy sidecar JSON without any Milestone 7 perspective keys decodes cleanly to neutral defaults
        let legacyJSON = Data(#"{"crop":[0,0,1,1],"straighten_deg":0,"rotate_90":0,"flip_h":false,"flip_v":false}"#.utf8)
        let decoded = try JSONDecoder().decode(GeometrySettings.self, from: legacyJSON)
        #expect(decoded.perspectiveVertical == 0.0)
        #expect(decoded.perspectiveHorizontal == 0.0)
        #expect(decoded.perspectiveAspect == 0.0)
        #expect(decoded.perspectiveScale == 100.0)
        #expect(decoded.constrainCrop == true)
        #expect(!decoded.hasPerspective)
        #expect(decoded.isIdentity)

        // Patching perspective fields updates values, marks non-identity, and reports exact diff fields
        let base = EditRecipe()
        let patched = try base.applyingPatch([
            "geometry": [
                "perspective_vertical": 42.5,
                "perspective_horizontal": -18.0,
                "perspective_aspect": 12.0,
                "perspective_scale": 92.0,
                "constrain_crop": false,
            ],
        ])
        #expect(patched.geometry.hasPerspective)
        #expect(!patched.geometry.isIdentity)
        #expect(patched.geometry.perspectiveVertical == 42.5)
        #expect(patched.geometry.perspectiveHorizontal == -18.0)
        #expect(patched.geometry.perspectiveAspect == 12.0)
        #expect(patched.geometry.perspectiveScale == 92.0)
        #expect(patched.geometry.constrainCrop == false)

        let diff = base.diffFields(against: patched)
        #expect(diff.contains("geometry.perspective_vertical"))
        #expect(diff.contains("geometry.perspective_horizontal"))
        #expect(diff.contains("geometry.perspective_aspect"))
        #expect(diff.contains("geometry.perspective_scale"))
        #expect(diff.contains("geometry.constrain_crop"))

        // Round-trip encode -> decode preserves all perspective settings
        let encoded = try JSONEncoder().encode(patched)
        let roundTripped = try JSONDecoder().decode(EditRecipe.self, from: encoded)
        #expect(roundTripped == patched)
    }

    @Test func validationRejectsInvalidCurvesAndCrops() throws {
        let base = EditRecipe()

        // Duplicate x coordinate
        #expect(throws: KomaValidationError.self) {
            _ = try base.applyingPatch([
                "tone_curve": ["master": [[0.0, 0.0], [0.0, 1.0]]],
            ])
        }
        // Fewer than 2 control points
        #expect(throws: KomaValidationError.self) {
            _ = try base.applyingPatch([
                "tone_curve": ["master": [[0.5, 0.5]]],
            ])
        }
        // Point out of [0, 1]
        #expect(throws: KomaValidationError.self) {
            _ = try base.applyingPatch([
                "tone_curve": ["r": [[0.0, 0.0], [1.0, 1.2]]],
            ])
        }

        // Unsorted distinct points get sorted automatically
        let sortedCurve = try base.applyingPatch([
            "tone_curve": ["master": [[1.0, 1.0], [0.5, 0.6], [0.0, 0.0]]],
        ])
        #expect(sortedCurve.toneCurve.master == [
            CurvePoint(x: 0.0, y: 0.0),
            CurvePoint(x: 0.5, y: 0.6),
            CurvePoint(x: 1.0, y: 1.0),
        ])
        #expect(!sortedCurve.toneCurve.isIdentity)

        // Crop exceeds [0, 1]
        #expect(throws: KomaValidationError.self) {
            _ = try base.applyingPatch(["geometry": ["crop": [0.8, 0.0, 0.5, 1.0]]])
        }
        // Crop width == 0
        #expect(throws: KomaValidationError.self) {
            _ = try base.applyingPatch(["geometry": ["crop": [0.0, 0.0, 0.0, 1.0]]])
        }
        // Crop wrong array length
        #expect(throws: KomaValidationError.self) {
            _ = try base.applyingPatch(["geometry": ["crop": [0.0, 0.0, 1.0]]])
        }

        // Valid crop
        let cropped = try base.applyingPatch(["geometry": ["crop": [0.1, 0.1, 0.8, 0.8]]])
        #expect(cropped.geometry.crop == CropRect(x: 0.1, y: 0.1, width: 0.8, height: 0.8))
        #expect(!cropped.geometry.isIdentity)
    }

    @Test func unknownKeysRejectedAcrossSchemas() {
        let badRecipeJSON = Data(#"{"light": {"exposure": 0.5, "unknown_slider": 10}}"#.utf8)
        #expect(throws: KomaValidationError.self) {
            _ = try JSONDecoder().decode(EditRecipe.self, from: badRecipeJSON)
        }

        let badTopLevelJSON = Data(#"{"extra_section": {}}"#.utf8)
        #expect(throws: KomaValidationError.self) {
            _ = try JSONDecoder().decode(EditRecipe.self, from: badTopLevelJSON)
        }

        let badSidecarJSON = Data(#"{"source_file": "a.raf", "unexpected": true}"#.utf8)
        #expect(throws: KomaValidationError.self) {
            _ = try JSONDecoder().decode(Sidecar.self, from: badSidecarJSON)
        }

        let badCullingRating = Data(#"{"rating": 6, "flag": "pick"}"#.utf8)
        #expect(throws: KomaValidationError.self) {
            _ = try JSONDecoder().decode(CullingState.self, from: badCullingRating)
        }

        let badFolderRating = Data(#"{"min_rating": -1}"#.utf8)
        #expect(throws: KomaValidationError.self) {
            _ = try JSONDecoder().decode(FolderState.self, from: badFolderRating)
        }
    }

    // MARK: - Sidecar, Preset, FolderState Round-Trip

    @Test func sidecarAndPresetJSONRoundTrip() throws {
        let ts = utcNowISO8601()
        #expect(ts.hasSuffix("Z"))
        #expect(ts.count == 20)

        let base = EditRecipe()
        let proposed = try base.applyingPatch(["light": ["exposure": 0.5]])
        let sidecar = Sidecar(
            sourceFile: "DSCF0475.raf",
            culling: CullingState(
                rating: 4,
                flag: .pick,
                agentCullSuggestion: AgentCullSuggestion(
                    sourceAgent: "antigravity",
                    suggestedFlag: .pick,
                    suggestedRating: 5,
                    rationale: "Sharp focus and balanced composition."
                )
            ),
            activeRecipe: base,
            snapshots: [Snapshot(id: "snap_01", name: "Neutral", recipe: base)],
            pendingProposals: [
                EditProposal(
                    proposalId: "prop_01",
                    sourceAgent: "antigravity",
                    title: "Lift Exposure",
                    rationale: "Brightens midtones by +0.5 EV.",
                    baseRecipeHash: base.canonicalHash(),
                    proposedRecipe: proposed,
                    changedFields: base.diffFields(against: proposed),
                    batchId: "batch_01"
                ),
            ]
        )

        let encoded = try JSONEncoder().encode(sidecar)
        let restored = try JSONDecoder().decode(Sidecar.self, from: encoded)
        #expect(restored == sidecar)

        let neutralSidecar = Sidecar(sourceFile: "IMG_0001.RAF")
        let neutralJSON = String(decoding: try JSONEncoder().encode(neutralSidecar), as: UTF8.self)
        #expect(neutralJSON.contains("\"agent_cull_suggestion\":null"))
        #expect(neutralJSON.contains("\"schema_version\":\"1.0\""))

        let folderState = FolderState(
            sortBy: .rating,
            sortDesc: true,
            minRating: 3,
            flagFilter: .pick,
            fileTypeFilter: .raw
        )
        let restoredFolder = try JSONDecoder().decode(
            FolderState.self,
            from: try JSONEncoder().encode(folderState)
        )
        #expect(restoredFolder == folderState)

        let preset = RecipePreset(
            presetId: "warm_chrome",
            name: "Warm Chrome",
            description: "Warm Classic Chrome recipe",
            author: "user",
            recipe: proposed
        )
        let restoredPreset = try JSONDecoder().decode(
            RecipePreset.self,
            from: try JSONEncoder().encode(preset)
        )
        #expect(restoredPreset == preset)
    }

    // MARK: - Real Sidecars in raw/.koma/*.json

    @Test(
        "Decodes and round-trips local raw/.koma/*.json sidecars",
        .enabled(if: FileManager.default.fileExists(atPath: Self.repoRootURL.appendingPathComponent("raw/.koma/DSCF0475.JPG.json").path))
    )
    func decodeAndRoundTripAllRealSidecars() throws {
        let komaDir = Self.repoRootURL
            .appendingPathComponent("raw", isDirectory: true)
            .appendingPathComponent(".koma", isDirectory: true)

        let filenames = [
            "DSCF0475.JPG.json",
            "DSCF0859.JPG.json",
            "IMG_0071.jpeg.json",
        ]

        let decoder = JSONDecoder()
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]

        for filename in filenames {
            let fileURL = komaDir.appendingPathComponent(filename)
            let rawData = try Data(contentsOf: fileURL)
            let sidecar = try decoder.decode(Sidecar.self, from: rawData)
            #expect(sidecar.schemaVersion == "1.0")
            #expect(!sidecar.sourceFile.isEmpty)

            // Re-encode and decode; verify full semantic equality and identical JSONValue tree
            let reencoded = try encoder.encode(sidecar)
            let roundTripped = try decoder.decode(Sidecar.self, from: reencoded)
            #expect(roundTripped == sidecar)

            let originalTree = try decoder.decode(JSONValue.self, from: rawData)
            let reencodedTree = try decoder.decode(JSONValue.self, from: reencoded)
            #expect(originalTree == reencodedTree)

            if filename == "DSCF0475.JPG.json" {
                #expect(sidecar.sourceFile == "DSCF0475.JPG")
                #expect(sidecar.activeRecipe.light.exposure == -0.15)
                #expect(sidecar.activeRecipe.light.highlights == 6.0)
                #expect(sidecar.activeRecipe.light.blacks == 3.0)
                #expect(sidecar.activeRecipe.color.colorChrome == .weak)
                #expect(sidecar.activeRecipe.hsl["red"] == HSLBandAdjustment(hue: 3.0, saturation: 0.0, luminance: 1.0))
                #expect(!sidecar.activeRecipe.isNeutral)
            } else {
                #expect(sidecar.activeRecipe.isNeutral)
            }
        }
    }

    // MARK: - Metadata, Image Format & Fujifilm Recipe Mapping

    @Test func imageFormatHelpersAndStemKeys() {
        #expect(KomaImageFormat.isRawFile(URL(fileURLWithPath: "/photos/DSCF0475.RAF")))
        #expect(KomaImageFormat.isRawFile(URL(fileURLWithPath: "/photos/DSCF0475.raf")))
        #expect(!KomaImageFormat.isRawFile(URL(fileURLWithPath: "/photos/DSCF0475.JPG")))
        #expect(KomaImageFormat.isSupportedImage(URL(fileURLWithPath: "/photos/IMG_0071.jpeg")))
        #expect(KomaImageFormat.isSupportedImage(URL(fileURLWithPath: "/photos/shot.HEIC")))
        #expect(!KomaImageFormat.isSupportedImage(URL(fileURLWithPath: "/photos/notes.txt")))
        #expect(
            KomaImageFormat.photoStemKey(URL(fileURLWithPath: "/photos/DSCF0475.RAF"))
                == KomaImageFormat.photoStemKey(URL(fileURLWithPath: "/photos/dscf0475.jpg"))
        )
    }

    @Test func recipeFromCameraMetadataAvoidsDoubleWBShift() throws {
        let meta = PhotoMetadata(
            filePath: "/tmp/DSCF0475.raf",
            filename: "DSCF0475.raf",
            fileType: .raw,
            fileExtension: ".raf",
            fileSizeBytes: 1234,
            cameraMake: "FUJIFILM",
            cameraModel: "X-E5",
            fuji: FujiMakerNotes(
                filmMode: "Classic Neg",
                wbShiftR: 3,
                wbShiftB: -4,
                grainRoughness: "Strong",
                grainSize: "Large",
                colorChromeEffect: "Weak"
            )
        )
        let recipe = recipeFromCameraMetadata(meta)
        #expect(recipe.filmSim.profileId == "classic_neg")
        #expect(recipe.color.colorChrome == .weak)
        #expect(recipe.detail.grainStrength == 50.0)
        #expect(recipe.detail.grainSize == .coarse)
        // Critical invariant: WB shift remains relative (0, 0)
        #expect(recipe.whiteBalance.fujiWbR == 0)
        #expect(recipe.whiteBalance.fujiWbB == 0)

        // Verify JSON key mapping for `extension`
        let metaJSON = String(decoding: try JSONEncoder().encode(meta), as: UTF8.self)
        #expect(metaJSON.contains("\"extension\":\".raf\""))
        let restoredMeta = try JSONDecoder().decode(PhotoMetadata.self, from: Data(metaJSON.utf8))
        #expect(restoredMeta == meta)

        // Additional FilmMode mappings
        #expect(mapFujiFilmModeToProfile("Provia/Standard") == "provia")
        #expect(mapFujiFilmModeToProfile("Classic Chrome") == "classic_chrome")
        #expect(mapFujiFilmModeToProfile("Eterna Bleach Bypass") == "classic_chrome")
        #expect(mapFujiFilmModeToProfile("Eterna/Cinema") == "eterna")
        #expect(mapFujiFilmModeToProfile("Acros+R") == "acros")
        #expect(mapFujiFilmModeToProfile("Reala Ace") == "provia")
        #expect(mapFujiFilmModeToProfile(nil) == nil)
    }

    @Test func photoEntryAndPhotoAnalysisRoundTrip() throws {
        let entry = PhotoEntry(
            filename: "DSCF0475.raf",
            path: "/tmp/DSCF0475.raf",
            fileType: .raw,
            fileExtension: ".raf",
            fileSizeBytes: 42_000_000,
            mtime: 1_700_000_000.5,
            pairedCompanion: "DSCF0475.JPG",
            hasSidecar: true,
            rating: 4,
            flag: .pick,
            isEdited: true,
            pendingProposalCount: 2
        )
        let entryData = try JSONEncoder().encode(entry)
        let entryJSON = String(decoding: entryData, as: UTF8.self)
        #expect(entryJSON.contains("\"extension\":\".raf\""))
        #expect(try JSONDecoder().decode(PhotoEntry.self, from: entryData) == entry)

        let analysis = PhotoAnalysis(
            width: 1600,
            height: 1067,
            histogramR: Array(repeating: 0, count: 256),
            histogramG: Array(repeating: 0, count: 256),
            histogramB: Array(repeating: 0, count: 256),
            histogramLuma: Array(repeating: 0, count: 256),
            meanLuminance: 0.45,
            medianLuminance: 0.44,
            stdLuminance: 0.18,
            shadowClipPct: 0.2,
            highlightClipPct: 0.1,
            dynamicRangeP01: 0.04,
            dynamicRangeP99: 0.92,
            dynamicRangeSpan: 0.88,
            meanSaturation: 0.31,
            dominantColors: [
                DominantColor(hex: "#3A5F7D", r: 58, g: 95, b: 125, proportion: 0.42),
            ]
        )
        let analysisData = try JSONEncoder().encode(analysis)
        #expect(try JSONDecoder().decode(PhotoAnalysis.self, from: analysisData) == analysis)
    }

    // MARK: - IPC JSON-RPC 2.0 Protocol

    @Test func ipcProtocolRoundTripAndSocketPath() throws {
        #expect(KomaIPCPaths.socketURL.path.hasSuffix("/Library/Caches/koma/ipc.sock"))
        #expect(IPCMethod.allCases.count == 7)

        let request = IPCRequest(
            id: .string("req-1"),
            method: .proposeEdit,
            params: [
                "photo_path": "/photos/DSCF0475.raf",
                "title": "Warm Film Look",
                "patch": ["light": ["exposure": 0.25]],
            ]
        )
        #expect(request.knownMethod == .proposeEdit)
        let reqData = try JSONEncoder().encode(request)
        let decodedReq = try JSONDecoder().decode(IPCRequest.self, from: reqData)
        #expect(decodedReq == request)

        let okResponse = IPCResponse.success(
            id: .int(7),
            result: ["accepted": true, "count": 2]
        )
        let okData = try JSONEncoder().encode(okResponse)
        let okStr = String(decoding: okData, as: UTF8.self)
        #expect(!okStr.contains("\"error\""))
        #expect(try JSONDecoder().decode(IPCResponse.self, from: okData) == okResponse)

        let errResponse = IPCResponse.failure(
            id: .string("req-2"),
            code: IPCErrorObject.methodNotFoundCode,
            message: "Method not found",
            data: ["method": "bogus"]
        )
        let errData = try JSONEncoder().encode(errResponse)
        let errStr = String(decoding: errData, as: UTF8.self)
        #expect(!errStr.contains("\"result\""))
        #expect(try JSONDecoder().decode(IPCResponse.self, from: errData) == errResponse)
    }

    // MARK: - Full Perspective Round-Trip & Tolerant vs. Strict Decoding

    @Test("Full perspective EditRecipe round-trips through strict JSONDecoder, applyingPatch, and SidecarStore")
    func fullPerspectiveRoundTripAcrossAllDecoders() throws {
        let fullGeom = GeometrySettings(
            crop: CropRect(x: 0.05, y: 0.08, width: 0.85, height: 0.82),
            straightenDeg: -2.75,
            rotate90: 90,
            flipH: true,
            flipV: true,
            perspectiveVertical: 38.5,
            perspectiveHorizontal: -24.25,
            perspectiveAspect: 16.0,
            perspectiveScale: 112.5,
            constrainCrop: false
        )
        let recipe = EditRecipe(
            light: LightSettings(exposure: 0.35, contrast: 12),
            geometry: fullGeom
        )

        // 1. Strict JSONDecoder round-trip
        let data = try JSONEncoder().encode(recipe)
        let strictDecoded = try JSONDecoder().decode(EditRecipe.self, from: data)
        #expect(strictDecoded == recipe)
        #expect(strictDecoded.geometry.constrainCrop == false)

        // 2. Patching all 5 perspective fields via applyingPatch (strict path)
        let patched = try EditRecipe().applyingPatch([
            "geometry": [
                "crop": [0.05, 0.08, 0.85, 0.82],
                "straighten_deg": -2.75,
                "rotate_90": 90,
                "flip_h": true,
                "flip_v": true,
                "perspective_vertical": 38.5,
                "perspective_horizontal": -24.25,
                "perspective_aspect": 16.0,
                "perspective_scale": 112.5,
                "constrain_crop": false,
            ],
            "light": ["exposure": 0.35, "contrast": 12.0],
        ])
        #expect(patched == recipe)

        // 3. SidecarStore save & tolerant load round-trip
        let tmpDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("koma-persp-rt-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        let photoURL = tmpDir.appendingPathComponent("DSCF9999.RAF")
        try Data().write(to: photoURL)
        let store = SidecarStore()
        var sidecar = Sidecar(sourceFile: photoURL.lastPathComponent)
        sidecar.activeRecipe = recipe
        try store.saveSidecar(sidecar, for: photoURL)

        let loaded = try store.loadSidecar(for: photoURL)
        #expect(loaded.activeRecipe == recipe)
    }

    @Test("Tolerant decoder ignores unknown future keys while strict decoder rejects them and bounds always apply")
    func tolerantVsStrictDecodingMode() throws {
        let futureSidecarJSON = Data(
            #"""
            {
              "schema_version": "1.0",
              "source_file": "DSCF0475.raf",
              "future_sidecar_meta": { "author": "koma-v3" },
              "active_recipe": {
                "future_module": { "strength": 0.5 },
                "light": { "exposure": 0.4, "future_dehaze": 25.0 },
                "hsl": {
                  "red": { "hue": 4.0, "saturation": -8.0, "luminance": 2.0, "future_rolloff": 0.3 },
                  "infrared": { "hue": 10.0, "saturation": 20.0, "luminance": 0.0 }
                },
                "geometry": {
                  "crop": [0, 0, 1, 1],
                  "straighten_deg": -1.2,
                  "rotate_90": 0,
                  "flip_h": false,
                  "flip_v": false,
                  "perspective_vertical": 15.0,
                  "perspective_aspect": -5.0,
                  "perspective_scale": 104.0,
                  "constrain_crop": false,
                  "future_keystone_z": 9.5
                }
              },
              "culling": { "rating": 4, "flag": "pick", "future_color_label": "emerald" },
              "pending_proposals": [],
              "snapshots": []
            }
            """#.utf8
        )

        // Strict default JSONDecoder MUST reject unknown keys
        #expect(throws: KomaValidationError.self) {
            _ = try JSONDecoder().decode(Sidecar.self, from: futureSidecarJSON)
        }

        // Tolerant decoder MUST succeed and preserve all known fields
        let decoded = try JSONDecoder.komaTolerant().decode(Sidecar.self, from: futureSidecarJSON)
        #expect(decoded.sourceFile == "DSCF0475.raf")
        #expect(decoded.activeRecipe.light.exposure == 0.4)
        #expect(decoded.activeRecipe.hsl["red"]?.saturation == -8.0)
        #expect(decoded.activeRecipe.hsl["infrared"] == nil)
        #expect(decoded.activeRecipe.geometry.perspectiveVertical == 15.0)
        #expect(decoded.activeRecipe.geometry.perspectiveAspect == -5.0)
        #expect(decoded.activeRecipe.geometry.perspectiveScale == 104.0)
        #expect(decoded.activeRecipe.geometry.constrainCrop == false)
        #expect(decoded.culling.rating == 4)
        #expect(decoded.culling.flag == .pick)

        // Tolerant decoder MUST STILL enforce value bounds on known fields
        let outOfRangeJSON = Data(
            #"""
            {
              "schema_version": "1.0",
              "source_file": "DSCF0475.raf",
              "future_key": true,
              "active_recipe": {
                "light": { "exposure": 99.0 }
              }
            }
            """#.utf8
        )
        #expect(throws: KomaValidationError.self) {
            _ = try JSONDecoder.komaTolerant().decode(Sidecar.self, from: outOfRangeJSON)
        }
    }
}
