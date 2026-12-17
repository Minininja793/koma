import Foundation
import Testing
@testable import KomaCore

@Suite("Storage Tests")
struct StorageTests {
    private static func makeTempDir() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("koma-storage-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private static var repoRootURL: URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent() // KomaCoreTests
            .deletingLastPathComponent() // Tests
            .deletingLastPathComponent() // repo root
    }

    @Test("Lazy sidecar creation and RAW+JPEG pairing")
    func lazySidecarAndPairing() throws {
        let tmp = try Self.makeTempDir()
        defer { try? FileManager.default.removeItem(at: tmp) }

        try Data("fake-raf".utf8).write(to: tmp.appendingPathComponent("DSCF0475.raf"))
        try Data("fake-jpg".utf8).write(to: tmp.appendingPathComponent("DSCF0475.JPG"))
        try Data("fake-raf-2".utf8).write(to: tmp.appendingPathComponent("IMG_0071.RAF"))
        try Data("fake-jpeg-2".utf8).write(to: tmp.appendingPathComponent("IMG_0071.jpeg"))
        try Data("solo-jpg".utf8).write(to: tmp.appendingPathComponent("DSCF0859.JPG"))
        try Data("hidden".utf8).write(to: tmp.appendingPathComponent(".DS_Store"))

        let store = SidecarStore()
        let entries = try store.listFolderPhotos(in: tmp)
        #expect(entries.count == 5)

        // Lazy invariant: listing must NOT create .koma/
        #expect(!FileManager.default.fileExists(atPath: store.sidecarDir(for: tmp).path))

        let byName = Dictionary(uniqueKeysWithValues: entries.map { ($0.filename, $0) })
        #expect(byName["DSCF0475.raf"]?.pairedCompanion == "DSCF0475.JPG")
        #expect(byName["DSCF0475.JPG"]?.pairedCompanion == "DSCF0475.raf")
        #expect(byName["IMG_0071.RAF"]?.pairedCompanion == "IMG_0071.jpeg")
        #expect(byName["IMG_0071.jpeg"]?.pairedCompanion == "IMG_0071.RAF")
        #expect(byName["DSCF0859.JPG"]?.pairedCompanion == nil)

        // Loading missing sidecar returns neutral default without creating .koma/
        let sc = try store.loadSidecar(for: tmp.appendingPathComponent("DSCF0475.raf"))
        #expect(sc.sourceFile == "DSCF0475.raf")
        #expect(sc.activeRecipe.isNeutral)
        #expect(!FileManager.default.fileExists(atPath: store.sidecarDir(for: tmp).path))
    }

    @Test("Atomic sidecar save, proposals accept/dismiss/clear, snapshots, and UndoStack")
    func sidecarProposalsSnapshotsAndUndo() throws {
        let tmp = try Self.makeTempDir()
        defer { try? FileManager.default.removeItem(at: tmp) }

        let photo = tmp.appendingPathComponent("DSCF0475.raf")
        try Data("fake-raf".utf8).write(to: photo)

        let store = SidecarStore()
        let undo = UndoStack(maxDepth: 100)

        let base = EditRecipe()
        var proposed = EditRecipe()
        proposed.filmSim = FilmSimSettings(profileId: "classic_chrome", strength: 1.0)
        proposed.light.shadows = 30.0

        let prop1 = EditProposal(
            proposalId: "prop_a1",
            sourceAgent: "antigravity",
            title: "Kyoto Dusk",
            rationale: "Lifts shadows and adds Classic Chrome.",
            baseRecipeHash: base.canonicalHash(),
            proposedRecipe: proposed,
            changedFields: base.diffFields(against: proposed)
        )
        let prop2 = EditProposal(
            proposalId: "prop_a2",
            sourceAgent: "antigravity",
            title: "Warm Sunset",
            rationale: "Warms white balance.",
            baseRecipeHash: base.canonicalHash(),
            proposedRecipe: proposed,
            changedFields: base.diffFields(against: proposed)
        )

        try store.addProposal(prop1, for: photo)
        try store.addProposal(prop2, for: photo)
        #expect(store.hasSidecar(for: photo))
        #expect(store.sidecarURL(for: photo).lastPathComponent == "DSCF0475.raf.json")

        let beforeAccept = try store.loadSidecar(for: photo)
        #expect(beforeAccept.activeRecipe.isNeutral)
        #expect(beforeAccept.pendingProposals.count == 2)

        // Dismiss one proposal
        let afterDismiss = try store.dismissProposal(id: "prop_a2", for: photo)
        #expect(afterDismiss.pendingProposals.count == 1)
        #expect(afterDismiss.pendingProposals.first?.proposalId == "prop_a1")

        // Accept commits as a single labeled undo step
        let afterAccept = try store.acceptProposal(id: "prop_a1", for: photo, undoStack: undo)
        #expect(afterAccept.activeRecipe == proposed)
        #expect(afterAccept.pendingProposals.isEmpty)
        #expect(undo.canUndo)
        #expect(undo.undoLabel == "Accept Proposal: Kyoto Dusk")

        let undone = undo.undo()
        #expect(undone?.before == base)
        #expect(undone?.after == proposed)
        #expect(undo.canRedo)

        let redone = undo.redo()
        #expect(redone?.after == proposed)

        // Clear proposals
        try store.addProposal(prop2, for: photo)
        let afterClear = try store.clearProposals(for: photo)
        #expect(afterClear.pendingProposals.isEmpty)

        // Snapshot persistence
        let snap = try store.createSnapshot(for: photo, name: "Final Look")
        let reloaded = try store.loadSidecar(for: photo)
        #expect(reloaded.snapshots.count == 1)
        #expect(reloaded.snapshots.first?.id == snap.id)

        // FolderState round-trip
        let fstate = FolderState(sortBy: .rating, sortDesc: true, minRating: 3, flagFilter: .pick)
        try store.saveFolderState(fstate, in: tmp)
        #expect(try store.loadFolderState(in: tmp) == fstate)
    }

    @Test("UndoStack depth limit and no-op behavior")
    func undoStackDepthAndNoOp() {
        let stack = UndoStack(maxDepth: 2)
        let base = EditRecipe()

        // No-op when before == after
        stack.push(label: "No-op", before: base, after: base)
        #expect(!stack.canUndo)

        var r1 = base
        r1.light.exposure = 0.5
        var r2 = r1
        r2.light.exposure = 1.0
        var r3 = r2
        r3.light.exposure = 1.5

        stack.push(label: "Step 1", before: base, after: r1)
        stack.push(label: "Step 2", before: r1, after: r2)
        stack.push(label: "Step 3", before: r2, after: r3)

        #expect(stack.undoLabel == "Step 3")
        _ = stack.undo()
        #expect(stack.undoLabel == "Step 2")
        _ = stack.undo()
        #expect(!stack.canUndo) // Step 1 was evicted

        stack.clear()
        #expect(!stack.canUndo)
        #expect(!stack.canRedo)
    }

    @Test("PresetStore save, load, list, delete")
    func presetStoreRoundTrip() throws {
        let tmp = try Self.makeTempDir()
        defer { try? FileManager.default.removeItem(at: tmp) }

        let presets = PresetStore(presetsDirectory: tmp.appendingPathComponent("presets", isDirectory: true))
        var recipe = EditRecipe()
        recipe.filmSim = FilmSimSettings(profileId: "velvia", strength: 0.8)

        let saved = try presets.savePreset(name: "Summer Velvia", recipe: recipe, description: "Punchy greens")
        #expect(saved.presetId == "summer_velvia")
        #expect(presets.listPresets().count == 1)
        #expect(try presets.loadPreset(id: "summer_velvia").recipe == recipe)
        #expect(presets.deletePreset(id: "summer_velvia") == true)
        #expect(presets.deletePreset(id: "summer_velvia") == false)
        #expect(presets.listPresets().isEmpty)
    }

    @Test("LRUCache eviction and recency update")
    func lruCacheEviction() {
        let cache = LRUCache<String, Int>(maxItems: 2)
        #expect(cache.isEmpty)

        cache.put("a", value: 1)
        cache.put("b", value: 2)
        #expect(cache.count == 2)

        // Access "a" so "b" becomes least recently used
        #expect(cache.get("a") == 1)
        cache.put("c", value: 3)

        #expect(cache.count == 2)
        #expect(cache.get("b") == nil)
        #expect(cache.get("a") == 1)
        #expect(cache.get("c") == 3)

        #expect(cache.remove("a") == 1)
        #expect(cache.count == 1)
        cache.clear()
        #expect(cache.isEmpty)
    }

    @Test("ThumbnailCache disk round-trip and RAF fast thumbnail extraction")
    func thumbnailCacheAndRAFPreview() throws {
        let tmp = try Self.makeTempDir()
        defer { try? FileManager.default.removeItem(at: tmp) }

        let samplePhoto = tmp.appendingPathComponent("sample.jpg")
        try Data("sample-bytes".utf8).write(to: samplePhoto)

        let cache = ThumbnailCache(cacheDirectory: tmp.appendingPathComponent("thumbs", isDirectory: true))
        #expect(cache.get(for: samplePhoto, longEdge: 256) == nil)

        let jpegBytes = Data([0xFF, 0xD8, 0xFF, 0xE0, 0x00, 0x10])
        let writtenURL = try cache.put(jpegBytes, for: samplePhoto, longEdge: 256)
        #expect(FileManager.default.fileExists(atPath: writtenURL.path))
        #expect(cache.get(for: samplePhoto, longEdge: 256) == writtenURL)
        #expect(cache.getData(for: samplePhoto, longEdge: 256) == jpegBytes)
        #expect(cache.get(for: samplePhoto, longEdge: 256, recipeHash: "sha256:abc") == nil)

        // Read-only fast thumbnail extraction on real RAF if present
        let realRAF = Self.repoRootURL.appendingPathComponent("raw/DSCF0475.raf")
        if FileManager.default.fileExists(atPath: realRAF.path) {
            let extracted = cache.fastThumbnailData(for: realRAF)
            #expect(extracted != nil)
            if let data = extracted {
                #expect(data.prefix(3) == Data([0xFF, 0xD8, 0xFF]))
            }
        }
    }

    @Test(
        "Read-only scan of raw/ folder and existing sidecars",
        .enabled(if: FileManager.default.fileExists(atPath: Self.repoRootURL.appendingPathComponent("raw/DSCF0475.raf").path))
    )
    func readOnlyScanOfRawFolder() throws {
        let rawDir = Self.repoRootURL.appendingPathComponent("raw", isDirectory: true)
        guard FileManager.default.fileExists(atPath: rawDir.path) else {
            return
        }

        let store = SidecarStore()
        let entries = try store.listFolderPhotos(in: rawDir)
        #expect(entries.count >= 5)
        // Non-image companions like Live Photo .mov files must never appear as photo entries
        #expect(entries.allSatisfy { !$0.filename.lowercased().hasSuffix(".mov") })

        let byName = Dictionary(uniqueKeysWithValues: entries.map { ($0.filename, $0) })
        #expect(byName["DSCF0475.raf"]?.pairedCompanion == "DSCF0475.JPG")
        #expect(byName["DSCF0475.JPG"]?.pairedCompanion == "DSCF0475.raf")
        #expect(byName["IMG_0071.RAF"]?.pairedCompanion == "IMG_0071.jpeg")
        #expect(byName["IMG_0071.jpeg"]?.pairedCompanion == "IMG_0071.RAF")
        #expect(byName["DSCF0859.JPG"]?.pairedCompanion == nil)

        #expect(byName["DSCF0475.JPG"]?.hasSidecar == true)
        #expect(byName["DSCF0859.JPG"]?.hasSidecar == true)
        #expect(byName["IMG_0071.jpeg"]?.hasSidecar == true)
    }

    @Test("SidecarStore and PresetStore tolerate unknown future keys on disk")
    func storageLoadersTolerateUnknownFutureKeys() throws {
        let tmp = try Self.makeTempDir()
        defer { try? FileManager.default.removeItem(at: tmp) }

        let photoURL = tmp.appendingPathComponent("DSCF0100.RAF")
        try Data([0x00, 0x01]).write(to: photoURL)

        let store = SidecarStore()
        let scURL = store.sidecarURL(for: photoURL)
        try FileManager.default.createDirectory(at: scURL.deletingLastPathComponent(), withIntermediateDirectories: true)

        let sidecarJSON = #"""
        {
          "schema_version": "1.0",
          "source_file": "DSCF0100.RAF",
          "future_top_level": 123,
          "active_recipe": {
            "geometry": {
              "crop": [0, 0, 1, 1],
              "straighten_deg": 0,
              "rotate_90": 0,
              "flip_h": false,
              "flip_v": false,
              "perspective_vertical": 12.5,
              "future_lens_warp": 0.42
            }
          }
        }
        """#
        try Data(sidecarJSON.utf8).write(to: scURL)
        let loadedSidecar = try store.loadSidecar(for: photoURL)
        #expect(loadedSidecar.activeRecipe.geometry.perspectiveVertical == 12.5)

        let folderStateURL = store.sidecarDir(for: tmp).appendingPathComponent(SidecarStore.folderStateFileName)
        let folderJSON = #"{"schema_version":"1.0","sort_by":"rating","future_ui_dock":true}"#
        try Data(folderJSON.utf8).write(to: folderStateURL)
        let loadedFolder = try store.loadFolderState(in: tmp)
        #expect(loadedFolder.sortBy == .rating)

        let presetsDir = tmp.appendingPathComponent("presets", isDirectory: true)
        try FileManager.default.createDirectory(at: presetsDir, withIntermediateDirectories: true)
        let presetJSON = #"""
        {
          "schema_version": "1.0",
          "preset_id": "future_film",
          "name": "Future Film",
          "description": "Created by a newer Koma",
          "author": "user",
          "future_category_mask": ["color"],
          "recipe": {
            "color": { "vibrance": 14.0, "future_halation": 0.2 }
          }
        }
        """#
        try Data(presetJSON.utf8).write(to: presetsDir.appendingPathComponent("future_film.json"))
        let presetStore = PresetStore(presetsDirectory: presetsDir)
        let loadedPreset = try presetStore.loadPreset(id: "future_film")
        #expect(loadedPreset.name == "Future Film")
        #expect(loadedPreset.recipe.color.vibrance == 14.0)
        #expect(presetStore.listPresets().count == 1)
    }
}
