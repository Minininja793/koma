import AppKit
import Foundation
import KomaCore
import KomaMetal
import Metal
import Observation

/// Central reactive state & studio controller for KomaApp (`@Observable @MainActor`).
///
/// Owns folder browsing, filtering, active photo decoding/GPU rendering, non-destructive
/// sidecar persistence, per-photo Undo/Redo stacks, presets, snapshots, proposal review,
/// batch proposal drawers, and live IPC callbacks.
@Observable
@MainActor
final class StudioModel {
    // MARK: - Workspace & Library State

    var workspaceMode: WorkspaceMode = .grid
    var currentFolder: URL?
    var recentFolders: [URL] = []
    var entries: [PhotoEntry] = []
    var folderState: FolderState = FolderState()
    var selectedPaths: Set<String> = []
    var activePath: String?

    // Filter & sort bar controls
    var minRatingFilter: Int = 0
    var flagFilter: FlagFilter = .all
    var fileTypeFilter: FileTypeFilter = .all
    var onlyWithProposals: Bool = false
    var stackRawAndJpeg: Bool = false
    var sortBy: FolderSortBy = .name
    var sortDesc: Bool = false
    var searchText: String = ""

    // Metadata / suggestion maps across current folder for badges & batch drawer
    var cullingSuggestions: [String: AgentCullSuggestion] = [:]
    var batchGroups: [BatchProposalGroup] = []
    var presets: [RecipePreset] = []
    var filmProfiles: [LutProfileInfo] = []

    // MARK: - Active Photo Editing State

    var activeSidecar: Sidecar?
    var activeMetadata: PhotoMetadata?
    var activeRecipe: EditRecipe = EditRecipe()
    var lensCorrectionEnabled: Bool = true
    var outputColorSpace: OutputColorSpace = .displayP3
    var edrEnabled: Bool = true

    // MARK: - Canvas & Comparison State

    var zoomMode: CanvasZoomMode = .fit
    var zoomScale: Double = 1.0
    var panOffset: CGSize = .zero
    var beforeAfterMode: BeforeAfterMode = .off
    var beforeSource: BeforeSource = .neutral
    var splitPosition: Double = 0.5
    var showClippingOverlay: Bool = false
    var isCropMode: Bool = false
    var cropAspectPreset: CropAspectPreset = .free

    // Milestone 7: Polar Color Wheel, Canvas Eyedropper & Perspective UI state
    var isColorPickerMode: Bool = false
    var activeHSLChannel: HSLChannel = .saturation
    var selectedHSLBand: HSLBand = .red
    var activeEyedropperWeights: [HSLBand: Double] = [:]
    var isGuidedPerspectiveMode: Bool = false
    var guidedLines: [GuidedLine] = []
    var lastGuidedResidualDeg: Double? = nil
    var isAdjustingPerspective: Bool = false

    // Live GPU textures & telemetry
    var proxyDecoded: DecodedTexture?
    var fullResDecoded: DecodedTexture?
    var soocCompanionTexture: MTLTexture?
    var renderedAfterTexture: MTLTexture?
    var renderedBeforeTexture: MTLTexture?
    var renderedTexturesAreLinear: Bool = false
    var liveHistogram: GPUHistogramResult?
    var lastRenderTimeMs: Double = 0.0
    var isLoadingPhoto: Bool = false
    var isLoadingFullRes: Bool = false
    var renderVersion: UInt64 = 0
    var thumbnailRefreshVersion: UInt64 = 0

    // Live Film Look preview strip thumbnails keyed by profileId ("__none__" for neutral)
    var filmSimPreviews: [String: NSImage] = [:]

    // MARK: - Proposal Review State (Milestone 5)

    /// Currently previewed pending proposal ID (`nil` = viewing user's `activeRecipe` / Original).
    var activeProposalId: String?
    /// Per-proposal live fine-tuning overrides when the user tweaks sliders before accepting.
    var tweakedProposalRecipes: [String: EditRecipe] = [:]
    /// Live IPC server status indicator for UI chrome.
    var ipcServerActive: Bool = false

    // MARK: - Sheets, Drawers & Notifications

    var showExportSheet: Bool = false
    var showCopySyncSheet: Bool = false
    var showSnapshotSheet: Bool = false
    var showSavePresetSheet: Bool = false
    var showBatchReviewDrawer: Bool = false
    var copiedRecipe: EditRecipe?
    var statusToast: String?
    var errorMessage: String?

    // MARK: - Core Services

    let sidecarStore: SidecarStore
    let presetStore: PresetStore
    let lutRegistry: LutRegistry
    let thumbnailCache: ThumbnailCache
    let engine: MetalRenderEngine?
    let decoder: ImageDecoder?
    let exporter: ImageExporter?
    let thumbnailLoader: ThumbnailLoader

    private var undoStacks: [String: UndoStack] = [:]
    private var activeEditSession: (label: String, before: EditRecipe)?
    private var loadPhotoTask: Task<Void, Never>?
    private var fullResTask: Task<Void, Never>?
    private var filmPreviewTask: Task<Void, Never>?
    private var toastTask: Task<Void, Never>?
    private var previousBeforeAfterMode: BeforeAfterMode = .off

    private nonisolated static let recentFoldersDefaultsKey = "com.koma.studio.recentFolders"
    private nonisolated static let proxyLongEdge = 1800

    // MARK: - Init

    init(
        sidecarStore: SidecarStore = SidecarStore(),
        presetStore: PresetStore? = nil,
        lutRegistry: LutRegistry = LutRegistry(),
        thumbnailCache: ThumbnailCache = ThumbnailCache(),
        initializeGPU: Bool = true
    ) {
        self.sidecarStore = sidecarStore
        self.presetStore = presetStore ?? Self.resolveDefaultPresetStore()
        self.lutRegistry = lutRegistry
        self.thumbnailCache = thumbnailCache

        if initializeGPU, let metalEngine = try? MetalRenderEngine(lutRegistry: lutRegistry) {
            let imgDecoder = ImageDecoder(device: metalEngine.device, commandQueue: metalEngine.commandQueue)
            self.engine = metalEngine
            self.decoder = imgDecoder
            self.exporter = ImageExporter(engine: metalEngine, decoder: imgDecoder)
        } else {
            self.engine = nil
            self.decoder = nil
            self.exporter = nil
        }

        self.thumbnailLoader = ThumbnailLoader(
            cache: thumbnailCache,
            sidecarStore: sidecarStore,
            engine: self.engine,
            decoder: self.decoder
        )

        self.filmProfiles = lutRegistry.listProfiles()
        self.presets = self.presetStore.listPresets()
        self.recentFolders = Self.loadRecentFolders()
    }

    private static func resolveDefaultPresetStore() -> PresetStore {
        let defaultStore = PresetStore()
        let workspaceEditsDir = defaultStore.presetsDirectory.deletingLastPathComponent()
        if FileManager.default.fileExists(atPath: workspaceEditsDir.path) {
            return defaultStore
        }
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support", isDirectory: true)
        return PresetStore(
            presetsDirectory: appSupport.appendingPathComponent("Koma/presets", isDirectory: true)
        )
    }

    // MARK: - Computed Properties

    var activeEntry: PhotoEntry? {
        guard let activePath else { return nil }
        return entries.first { $0.path == activePath }
    }

    var activePhotoURL: URL? {
        activePath.map { URL(fileURLWithPath: $0) }
    }

    var activeSourceDecoded: DecodedTexture? {
        fullResDecoded ?? proxyDecoded
    }

    var activeUndoStack: UndoStack? {
        guard let activePath else { return nil }
        if let existing = undoStacks[activePath] {
            return existing
        }
        let stack = UndoStack(maxDepth: 100)
        undoStacks[activePath] = stack
        return stack
    }

    var canUndo: Bool {
        activeUndoStack?.canUndo ?? false
    }

    var canRedo: Bool {
        activeUndoStack?.canRedo ?? false
    }

    var undoLabel: String? {
        activeUndoStack?.undoLabel
    }

    var redoLabel: String? {
        activeUndoStack?.redoLabel
    }

    var pendingProposals: [EditProposal] {
        activeSidecar?.pendingProposals ?? []
    }

    var activeProposal: EditProposal? {
        guard let activeProposalId else { return nil }
        return pendingProposals.first { $0.proposalId == activeProposalId }
    }

    /// The recipe currently displayed on the canvas and reflected in Develop sidebar controls.
    /// When previewing a pending agent proposal, returns the proposal's recipe (plus any live user tweaks).
    var displayedRecipe: EditRecipe {
        if let proposal = activeProposal {
            return tweakedProposalRecipes[proposal.proposalId] ?? proposal.proposedRecipe
        }
        return activeRecipe
    }

    var isProposalTweaked: Bool {
        guard let proposal = activeProposal,
              let tweaked = tweakedProposalRecipes[proposal.proposalId]
        else { return false }
        return tweaked != proposal.proposedRecipe
    }

    /// Dotted field keys modified by the currently previewed proposal (relative to `activeRecipe`).
    var activeChangedFields: Set<String> {
        guard let proposal = activeProposal else { return [] }
        let liveRecipe = tweakedProposalRecipes[proposal.proposalId] ?? proposal.proposedRecipe
        let computed = Set(activeRecipe.diffFields(against: liveRecipe))
        return computed.union(proposal.changedFields)
    }

    var activeCullSuggestion: AgentCullSuggestion? {
        activeSidecar?.culling.agentCullSuggestion
    }

    var hasCompanionJPEG: Bool {
        guard let entry = activeEntry,
              entry.fileType == .raw,
              entry.pairedCompanion != nil
        else { return false }
        return true
    }

    var totalPendingProposalsInFolder: Int {
        entries.reduce(0) { $0 + $1.pendingProposalCount }
    }

    /// Filtered & sorted folder entries for Grid View and Filmstrip.
    var filteredEntries: [PhotoEntry] {
        // Precompute set of RAW stems if stacking RAW+JPEG
        var stackedRawStems: Set<String> = []
        if stackRawAndJpeg {
            for entry in entries where entry.fileType == .raw && entry.pairedCompanion != nil {
                stackedRawStems.insert(KomaImageFormat.photoStemKey(URL(fileURLWithPath: entry.path)))
            }
        }

        let needle = searchText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()

        let filtered = entries.filter { entry in
            if stackRawAndJpeg && entry.fileType == .raster && entry.pairedCompanion != nil {
                let stem = KomaImageFormat.photoStemKey(URL(fileURLWithPath: entry.path))
                if stackedRawStems.contains(stem) {
                    return false
                }
            }
            if entry.rating < minRatingFilter {
                return false
            }
            switch flagFilter {
            case .all: break
            case .pick: if entry.flag != .pick { return false }
            case .reject: if entry.flag != .reject { return false }
            case .unflagged: if entry.flag != .unflagged { return false }
            }
            switch fileTypeFilter {
            case .all: break
            case .raw: if entry.fileType != .raw { return false }
            case .raster: if entry.fileType != .raster { return false }
            }
            if onlyWithProposals && entry.pendingProposalCount == 0 && cullingSuggestions[entry.path] == nil {
                return false
            }
            if !needle.isEmpty && !entry.filename.lowercased().contains(needle) {
                return false
            }
            return true
        }

        return filtered.sorted { lhs, rhs in
            let ascending: Bool
            switch sortBy {
            case .name:
                ascending = lhs.filename.localizedCaseInsensitiveCompare(rhs.filename) == .orderedAscending
            case .mtime:
                if lhs.mtime != rhs.mtime {
                    ascending = lhs.mtime < rhs.mtime
                } else {
                    ascending = lhs.filename.localizedCaseInsensitiveCompare(rhs.filename) == .orderedAscending
                }
            case .rating:
                if lhs.rating != rhs.rating {
                    ascending = lhs.rating < rhs.rating
                } else {
                    ascending = lhs.filename.localizedCaseInsensitiveCompare(rhs.filename) == .orderedAscending
                }
            }
            return sortDesc ? !ascending : ascending
        }
    }

    // MARK: - Folder Opening & Refreshing

    func presentOpenFolderPanel() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = true
        panel.allowsMultipleSelection = false
        panel.prompt = "Open in Koma"
        panel.message = "Choose a photo folder or image file to browse non-destructively."
        if let currentFolder {
            panel.directoryURL = currentFolder
        }
        if panel.runModal() == .OK, let url = panel.url {
            openURL(url)
        }
    }

    /// Open either a folder or a specific image file (used by Open panel, Finder Open With, Drag & Drop, CLI args).
    func openURL(_ url: URL) {
        let resolved = url.standardizedFileURL.resolvingSymlinksInPath()
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: resolved.path, isDirectory: &isDir) else {
            errorMessage = "Path does not exist: \(resolved.path)"
            return
        }
        if isDir.boolValue {
            openFolder(resolved)
        } else if KomaImageFormat.isSupportedImage(resolved) {
            let folder = resolved.deletingLastPathComponent()
            openFolder(folder, selectPhotoPath: resolved.path, enterDevelop: true)
        } else {
            errorMessage = "Unsupported file type: \(resolved.lastPathComponent)"
        }
    }

    private static func canonicalPath(_ rawPath: String) -> String {
        URL(fileURLWithPath: rawPath).standardizedFileURL.resolvingSymlinksInPath().path
    }

    private static func normalizeEntries(_ raw: [PhotoEntry]) -> [PhotoEntry] {
        raw.map { entry in
            var copy = entry
            copy.path = canonicalPath(entry.path)
            return copy
        }
    }

    func openFolder(_ folderURL: URL, selectPhotoPath: String? = nil, enterDevelop: Bool = false) {
        let resolved = folderURL.standardizedFileURL.resolvingSymlinksInPath()
        do {
            let loadedEntries = Self.normalizeEntries(try sidecarStore.listFolderPhotos(in: resolved))
            let state = (try? sidecarStore.loadFolderState(in: resolved)) ?? FolderState()

            currentFolder = resolved
            entries = loadedEntries
            folderState = state
            sortBy = state.sortBy
            sortDesc = state.sortDesc
            minRatingFilter = state.minRating
            flagFilter = state.flagFilter
            fileTypeFilter = state.fileTypeFilter

            recordRecentFolder(resolved)
            refreshFolderSidecarIndexes()

            if let selectPhotoPath {
                let canonicalSelect = URL(fileURLWithPath: selectPhotoPath)
                    .standardizedFileURL.resolvingSymlinksInPath().path
                if let match = loadedEntries.first(where: { $0.path == canonicalSelect }) {
                    selectedPaths = [match.path]
                    selectActivePhoto(path: match.path, openDevelop: enterDevelop)
                } else if let first = filteredEntries.first {
                    selectedPaths = [first.path]
                    selectActivePhoto(path: first.path, openDevelop: enterDevelop)
                }
            } else if let first = filteredEntries.first {
                selectedPaths = [first.path]
                selectActivePhoto(path: first.path, openDevelop: enterDevelop)
            } else {
                selectedPaths = []
                activePath = nil
                clearActivePhotoState()
            }

            showToast("Opened \(resolved.lastPathComponent) (\(loadedEntries.count) photos)")
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    func refreshCurrentFolder() {
        guard let currentFolder else { return }
        do {
            entries = Self.normalizeEntries(try sidecarStore.listFolderPhotos(in: currentFolder))
            refreshFolderSidecarIndexes()
            if let activePath,
               let activeURL = activePhotoURL,
               entries.contains(where: { $0.path == activePath })
            {
                let sc = try sidecarStore.loadSidecar(for: activeURL)
                activeSidecar = sc
                activeRecipe = sc.activeRecipe
                if let pid = activeProposalId,
                   !sc.pendingProposals.contains(where: { $0.proposalId == pid })
                {
                    activeProposalId = nil
                }
                rerenderActivePhoto()
            }
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    func persistFolderState() {
        guard let currentFolder else { return }
        var state = folderState
        state.sortBy = sortBy
        state.sortDesc = sortDesc
        state.minRating = minRatingFilter
        state.flagFilter = flagFilter
        state.fileTypeFilter = fileTypeFilter
        folderState = state
        // Only save folder.json if `.koma/` already exists so opening a folder read-only never dirties it!
        let komaDir = sidecarStore.sidecarDir(for: currentFolder)
        if FileManager.default.fileExists(atPath: komaDir.path) {
            _ = try? sidecarStore.saveFolderState(state, in: currentFolder)
        }
    }

    private func refreshFolderSidecarIndexes() {
        var newCulls: [String: AgentCullSuggestion] = [:]
        var batchBuckets: [String: [BatchProposalItem]] = [:]

        for entry in entries where entry.hasSidecar {
            let url = URL(fileURLWithPath: entry.path)
            guard let sc = try? sidecarStore.loadSidecar(for: url) else { continue }
            if let cull = sc.culling.agentCullSuggestion {
                newCulls[entry.path] = cull
            }
            for prop in sc.pendingProposals {
                if let bid = prop.batchId, !bid.isEmpty {
                    batchBuckets[bid, default: []].append(
                        BatchProposalItem(photoPath: entry.path, filename: entry.filename, proposal: prop)
                    )
                }
            }
        }

        cullingSuggestions = newCulls
        batchGroups = batchBuckets.keys.sorted().compactMap { bid in
            guard let items = batchBuckets[bid], !items.isEmpty else { return nil }
            let first = items[0].proposal
            return BatchProposalGroup(
                batchId: bid,
                title: first.title,
                sourceAgent: first.sourceAgent,
                items: items
            )
        }
    }

    private func updateEntrySummary(for photoURL: URL, sidecar: Sidecar) {
        let path = photoURL.standardizedFileURL.resolvingSymlinksInPath().path
        if let idx = entries.firstIndex(where: { $0.path == path }) {
            var updated = entries[idx]
            updated.hasSidecar = true
            updated.rating = sidecar.culling.rating
            updated.flag = sidecar.culling.flag
            updated.isEdited = !sidecar.activeRecipe.isNeutral
            updated.pendingProposalCount = sidecar.pendingProposals.count
            entries[idx] = updated
        }
        if let cull = sidecar.culling.agentCullSuggestion {
            cullingSuggestions[path] = cull
        } else {
            cullingSuggestions.removeValue(forKey: path)
        }
        refreshFolderSidecarIndexes()
    }

    // MARK: - Selection & Photo Loading

    func selectPhoto(_ entry: PhotoEntry, extendingSelection: Bool = false, toggleSelection: Bool = false) {
        if toggleSelection {
            if selectedPaths.contains(entry.path) {
                selectedPaths.remove(entry.path)
            } else {
                selectedPaths.insert(entry.path)
            }
        } else if extendingSelection, let activePath {
            let list = filteredEntries
            if let aIdx = list.firstIndex(where: { $0.path == activePath }),
               let bIdx = list.firstIndex(where: { $0.path == entry.path })
            {
                let range = min(aIdx, bIdx)...max(aIdx, bIdx)
                for idx in range {
                    selectedPaths.insert(list[idx].path)
                }
            } else {
                selectedPaths.insert(entry.path)
            }
        } else {
            selectedPaths = [entry.path]
        }
        selectActivePhoto(path: entry.path, openDevelop: false)
    }

    func openInDevelop(_ entry: PhotoEntry) {
        if !selectedPaths.contains(entry.path) {
            selectedPaths = [entry.path]
        }
        selectActivePhoto(path: entry.path, openDevelop: true)
    }

    func selectAdjacentPhoto(delta: Int) {
        let list = filteredEntries
        guard !list.isEmpty else { return }
        let currentIdx = activePath.flatMap { path in list.firstIndex(where: { $0.path == path }) } ?? 0
        let nextIdx = max(0, min(list.count - 1, currentIdx + delta))
        let target = list[nextIdx]
        selectedPaths = [target.path]
        selectActivePhoto(path: target.path, openDevelop: false)
    }

    func selectActivePhoto(path rawPath: String, openDevelop: Bool) {
        let path = URL(fileURLWithPath: rawPath).standardizedFileURL.resolvingSymlinksInPath().path
        if openDevelop {
            workspaceMode = .develop
        }

        let isSamePhoto = (activePath == path)
        activePath = path
        if isSamePhoto && proxyDecoded != nil {
            return
        }

        loadPhotoTask?.cancel()
        fullResTask?.cancel()
        filmPreviewTask?.cancel()

        let photoURL = URL(fileURLWithPath: path)
        let loadedSidecar = (try? sidecarStore.loadSidecar(for: photoURL)) ?? Sidecar(sourceFile: photoURL.lastPathComponent)
        activeSidecar = loadedSidecar
        activeRecipe = loadedSidecar.activeRecipe
        activeProposalId = nil
        tweakedProposalRecipes = [:]
        activeEditSession = nil
        isCropMode = false
        isColorPickerMode = false
        activeEyedropperWeights = [:]
        isGuidedPerspectiveMode = false
        guidedLines = []
        lastGuidedResidualDeg = nil
        isAdjustingPerspective = false
        zoomMode = .fit
        panOffset = .zero
        proxyDecoded = nil
        fullResDecoded = nil
        soocCompanionTexture = nil
        renderedAfterTexture = nil
        renderedBeforeTexture = nil
        liveHistogram = nil
        filmSimPreviews = [:]
        isLoadingPhoto = true
        isLoadingFullRes = false

        // Auto-select first pending proposal if present for immediate discoverability
        if let firstProposal = loadedSidecar.pendingProposals.first {
            activeProposalId = firstProposal.proposalId
            beforeSource = .activeBeforeProposal
            beforeAfterMode = .split
        } else {
            if beforeSource == .activeBeforeProposal {
                beforeSource = .neutral
            }
            if beforeAfterMode == .split {
                beforeAfterMode = .off
            }
        }

        let capturedLensCorrection = lensCorrectionEnabled
        let capturedDecoder = decoder
        let capturedCompanionName = activeEntry?.pairedCompanion
        let companionURL = capturedCompanionName.map {
            photoURL.deletingLastPathComponent().appendingPathComponent($0)
        }

        loadPhotoTask = Task { [weak self] in
            // 1. Read EXIF + Fujifilm MakerNotes off main thread
            let metadata = await Task.detached(priority: .userInitiated) {
                try? FujiExifReader.readPhotoMetadata(at: photoURL)
            }.value

            guard !Task.isCancelled, let self, self.activePath == path else { return }
            self.activeMetadata = metadata

            // 2. Decode fast working proxy on GPU
            guard let decoder = capturedDecoder else {
                self.isLoadingPhoto = false
                return
            }

            let proxyResult: Result<DecodedTexture, Error> = await Task.detached(priority: .userInitiated) {
                Result {
                    try decoder.decode(
                        url: photoURL,
                        maxLongEdge: Self.proxyLongEdge,
                        lensCorrection: capturedLensCorrection
                    )
                }
            }.value

            guard !Task.isCancelled, self.activePath == path else { return }
            self.isLoadingPhoto = false

            switch proxyResult {
            case .success(let decoded):
                self.proxyDecoded = decoded
                self.rerenderActivePhoto()
                self.scheduleFilmSimPreviewGeneration(for: decoded.texture, path: path)

                // If image is already at native resolution (e.g., <= 1800px), treat proxy as full-res
                if !decoded.isProxy {
                    self.fullResDecoded = decoded
                }

                // Optional SOOC companion JPEG decode for Before/After comparison
                if let companionURL,
                   FileManager.default.fileExists(atPath: companionURL.path)
                {
                    let companionDecoded = await Task.detached(priority: .utility) {
                        try? decoder.decode(
                            url: companionURL,
                            maxLongEdge: Self.proxyLongEdge,
                            lensCorrection: false
                        )
                    }.value
                    if !Task.isCancelled, self.activePath == path, let companionDecoded {
                        self.soocCompanionTexture = companionDecoded.texture
                        if self.beforeSource == .soocCompanion {
                            self.rerenderActivePhoto()
                        }
                    }
                }

            case .failure(let error):
                self.errorMessage = "Failed to decode \(photoURL.lastPathComponent): \(error.localizedDescription)"
            }
        }
    }

    private func clearActivePhotoState() {
        loadPhotoTask?.cancel()
        fullResTask?.cancel()
        filmPreviewTask?.cancel()
        activeSidecar = nil
        activeMetadata = nil
        activeRecipe = EditRecipe()
        activeProposalId = nil
        tweakedProposalRecipes = [:]
        proxyDecoded = nil
        fullResDecoded = nil
        soocCompanionTexture = nil
        renderedAfterTexture = nil
        renderedBeforeTexture = nil
        liveHistogram = nil
        filmSimPreviews = [:]
        renderVersion &+= 1
    }

    /// Triggers an asynchronous 40MP full-resolution decode when the user zooms past proxy scale.
    func requestFullResolutionIfNeeded() {
        guard fullResDecoded == nil,
              !isLoadingFullRes,
              let path = activePath,
              let photoURL = activePhotoURL,
              let proxy = proxyDecoded,
              proxy.isProxy,
              let decoder
        else { return }

        isLoadingFullRes = true
        let capturedLens = lensCorrectionEnabled

        fullResTask?.cancel()
        fullResTask = Task { [weak self] in
            let decoded = await Task.detached(priority: .userInitiated) {
                try? decoder.decode(url: photoURL, maxLongEdge: nil, lensCorrection: capturedLens)
            }.value
            guard !Task.isCancelled, let self, self.activePath == path else { return }
            self.isLoadingFullRes = false
            if let decoded {
                self.fullResDecoded = decoded
                self.rerenderActivePhoto()
            }
        }
    }

    /// Toggle CIRAWFilter embedded lens distortion/CA correction and re-decode the active RAW photo.
    func setLensCorrection(_ enabled: Bool) {
        guard lensCorrectionEnabled != enabled else { return }
        lensCorrectionEnabled = enabled
        guard let path = activePath else { return }
        // Force re-decode preserving current recipe & zoom state
        let savedZoom = zoomMode
        let savedScale = zoomScale
        let savedPan = panOffset
        let savedProposal = activeProposalId
        proxyDecoded = nil
        fullResDecoded = nil
        selectActivePhoto(path: path, openDevelop: false)
        zoomMode = savedZoom
        zoomScale = savedScale
        panOffset = savedPan
        activeProposalId = savedProposal
    }

    private func scheduleFilmSimPreviewGeneration(for texture: MTLTexture, path: String) {
        let profiles = filmProfiles
        let textureBox = SendableTextureBox(texture: texture)
        filmPreviewTask?.cancel()
        filmPreviewTask = Task { [weak self] in
            guard let self else { return }
            let previews = await self.thumbnailLoader.generateFilmSimPreviews(
                sourceTextureBox: textureBox,
                profiles: profiles,
                maxLongEdge: 144
            )
            guard !Task.isCancelled, self.activePath == path else { return }
            self.filmSimPreviews = previews
        }
    }

    // MARK: - GPU Rendering

    /// Re-render the active photo (and Before reference if comparison mode is active) on Metal GPU.
    func rerenderActivePhoto() {
        guard let engine, let source = activeSourceDecoded else { return }

        let start = CFAbsoluteTimeGetCurrent()
        let recipe = displayedRecipe

        // In Crop mode, display the full uncropped/unstraightened image (with rotation/flip)
        // so the interactive crop overlay lets the user adjust the crop box freely.
        var renderRecipe = recipe
        if isCropMode {
            renderRecipe.geometry.crop = .full
        }

        let useEDRLinear = edrEnabled && outputColorSpace == .displayP3
        let afterOptions: RenderOptions
        if useEDRLinear {
            afterOptions = RenderOptions(
                outputColorSpace: .edr,
                pixelFormat: .rgba16Float,
                applyHighlightRolloff: false,
                computeHistogram: false
            )
        } else {
            afterOptions = RenderOptions(
                outputColorSpace: outputColorSpace,
                pixelFormat: .rgba16Float,
                applyHighlightRolloff: true,
                computeHistogram: true
            )
        }

        do {
            let renderedAfter = try engine.render(
                sourceTexture: source.texture,
                recipe: renderRecipe,
                options: afterOptions
            )
            renderedAfterTexture = renderedAfter.texture
            renderedTexturesAreLinear = useEDRLinear

            if let hist = renderedAfter.histogram {
                liveHistogram = hist
            } else {
                // EDR mode: compute exact perceptual 256-bin RGB histogram on fast 512px SDR render (< 0.4ms)
                let histRender = try engine.render(
                    sourceTexture: (proxyDecoded ?? source).texture,
                    recipe: renderRecipe,
                    options: RenderOptions(
                        outputColorSpace: .displayP3,
                        pixelFormat: .rgba8Unorm,
                        applyHighlightRolloff: true,
                        computeHistogram: true,
                        maxLongEdge: 512
                    )
                )
                liveHistogram = histRender.histogram
            }

            // Render Before texture only when needed (Before/After toggle or Split view)
            if beforeAfterMode != .off {
                renderedBeforeTexture = try renderBeforeTexture(
                    engine: engine,
                    source: source,
                    useEDRLinear: useEDRLinear
                )
            } else {
                renderedBeforeTexture = nil
            }

            lastRenderTimeMs = (CFAbsoluteTimeGetCurrent() - start) * 1000.0
            renderVersion &+= 1
        } catch {
            errorMessage = "GPU render failed: \(error.localizedDescription)"
        }
    }

    private func renderBeforeTexture(
        engine: MetalRenderEngine,
        source: DecodedTexture,
        useEDRLinear: Bool
    ) throws -> MTLTexture? {
        let beforeOptions = RenderOptions(
            outputColorSpace: useEDRLinear ? .edr : outputColorSpace,
            pixelFormat: .rgba16Float,
            applyHighlightRolloff: !useEDRLinear,
            computeHistogram: false
        )

        switch beforeSource {
        case .neutral:
            var neutral = EditRecipe()
            // Match geometry so split-screen pixels align 1:1
            if !isCropMode {
                neutral.geometry = displayedRecipe.geometry
            } else {
                neutral.geometry = GeometrySettings(
                    crop: .full,
                    straightenDeg: displayedRecipe.geometry.straightenDeg,
                    rotate90: displayedRecipe.geometry.rotate90,
                    flipH: displayedRecipe.geometry.flipH,
                    flipV: displayedRecipe.geometry.flipV
                )
            }
            return try engine.render(
                sourceTexture: source.texture,
                recipe: neutral,
                options: beforeOptions
            ).texture

        case .soocCompanion:
            let companionSrc = soocCompanionTexture ?? source.texture
            var neutral = EditRecipe()
            if !isCropMode {
                neutral.geometry = displayedRecipe.geometry
            }
            return try engine.render(
                sourceTexture: companionSrc,
                recipe: neutral,
                options: beforeOptions
            ).texture

        case .activeBeforeProposal:
            var base = activeRecipe
            if isCropMode {
                base.geometry.crop = .full
            }
            return try engine.render(
                sourceTexture: source.texture,
                recipe: base,
                options: beforeOptions
            ).texture
        }
    }

    // MARK: - Live Recipe Editing & Undo Coalescing

    /// Start a continuous edit session (e.g., slider drag start) so all intermediate updates coalesce into one Undo step.
    func beginEditSession(label: String) {
        if activeEditSession == nil {
            activeEditSession = (label: label, before: displayedRecipe)
        }
    }

    /// Update the active recipe (or live-tweaked proposal recipe) and immediately re-render on GPU.
    func updateDisplayedRecipe(_ mutate: (inout EditRecipe) -> Void) {
        if let proposal = activeProposal {
            var working = tweakedProposalRecipes[proposal.proposalId] ?? proposal.proposedRecipe
            mutate(&working)
            tweakedProposalRecipes[proposal.proposalId] = working
            rerenderActivePhoto()
            return
        }

        var working = activeRecipe
        mutate(&working)
        guard working != activeRecipe else { return }
        activeRecipe = working
        rerenderActivePhoto()
    }

    /// Commit an ongoing slider drag session: pushes a single Undo entry and saves the sidecar atomically.
    func commitEditSession() {
        guard let session = activeEditSession else { return }
        activeEditSession = nil

        // Tweaking a pending proposal stays non-committed until the user clicks Accept.
        if activeProposal != nil {
            return
        }

        guard session.before != activeRecipe else { return }
        activeUndoStack?.push(label: session.label, before: session.before, after: activeRecipe)
        persistActiveRecipe()
    }

    /// Perform an atomic one-shot edit (e.g., clicking a Film Simulation, Rotate 90°, Reset, Apply Baseline).
    func performAtomicEdit(label: String, _ mutate: (inout EditRecipe) -> Void) {
        let before = displayedRecipe
        var after = before
        mutate(&after)
        guard after != before else { return }

        if let proposal = activeProposal {
            tweakedProposalRecipes[proposal.proposalId] = after
            rerenderActivePhoto()
            return
        }

        activeRecipe = after
        activeUndoStack?.push(label: label, before: before, after: after)
        persistActiveRecipe()
        rerenderActivePhoto()
    }

    func undo() {
        guard activeProposal == nil else {
            showToast("Accept or dismiss the active proposal before undoing.")
            return
        }
        guard let entry = activeUndoStack?.undo() else { return }
        activeRecipe = entry.before
        persistActiveRecipe()
        rerenderActivePhoto()
        showToast("Undo: \(entry.label)")
    }

    func redo() {
        guard activeProposal == nil else { return }
        guard let entry = activeUndoStack?.redo() else { return }
        activeRecipe = entry.after
        persistActiveRecipe()
        rerenderActivePhoto()
        showToast("Redo: \(entry.label)")
    }

    func resetActiveRecipe() {
        performAtomicEdit(label: "Reset Recipe") { recipe in
            recipe = EditRecipe()
        }
        showToast("Reset to neutral recipe")
    }

    func applyCameraBaseline() {
        guard let metadata = activeMetadata else {
            showToast("No Fujifilm camera metadata available")
            return
        }
        let baseline = recipeFromCameraMetadata(metadata)
        performAtomicEdit(label: "Apply Camera Baseline") { recipe in
            recipe.filmSim = baseline.filmSim
            recipe.color.colorChrome = baseline.color.colorChrome
            recipe.detail.grainStrength = baseline.detail.grainStrength
            recipe.detail.grainSize = baseline.detail.grainSize
        }
        let simName = metadata.fuji?.filmMode ?? "Camera Baseline"
        showToast("Applied \(simName)")
    }

    private func persistActiveRecipe() {
        guard let photoURL = activePhotoURL else { return }
        var sc = activeSidecar ?? Sidecar(sourceFile: photoURL.lastPathComponent)
        sc.activeRecipe = activeRecipe
        activeSidecar = sc
        do {
            _ = try sidecarStore.saveSidecar(sc, for: photoURL)
            updateEntrySummary(for: photoURL, sidecar: sc)
            let path = photoURL.path
            Task {
                await thumbnailLoader.invalidate(photoPath: path)
                thumbnailRefreshVersion &+= 1
            }
        } catch {
            errorMessage = "Failed to save sidecar: \(error.localizedDescription)"
        }
    }

    // MARK: - Culling (Ratings & Pick/Reject Flags)

    func setRating(_ rating: Int, for targetPaths: Set<String>? = nil) {
        let clamped = max(0, min(5, rating))
        let paths = resolveTargetPaths(targetPaths)
        guard !paths.isEmpty else { return }

        for path in paths {
            let url = URL(fileURLWithPath: path)
            var sc = (try? sidecarStore.loadSidecar(for: url)) ?? Sidecar(sourceFile: url.lastPathComponent)
            sc.culling.rating = clamped
            if (try? sidecarStore.saveSidecar(sc, for: url)) != nil {
                if path == activePath {
                    activeSidecar = sc
                }
                updateEntrySummary(for: url, sidecar: sc)
            }
        }
        showToast(clamped == 0 ? "Cleared rating" : "Rated \(clamped)★")
    }

    func setFlag(_ flag: CullingFlag, for targetPaths: Set<String>? = nil) {
        let paths = resolveTargetPaths(targetPaths)
        guard !paths.isEmpty else { return }

        for path in paths {
            let url = URL(fileURLWithPath: path)
            var sc = (try? sidecarStore.loadSidecar(for: url)) ?? Sidecar(sourceFile: url.lastPathComponent)
            sc.culling.flag = flag
            if (try? sidecarStore.saveSidecar(sc, for: url)) != nil {
                if path == activePath {
                    activeSidecar = sc
                }
                updateEntrySummary(for: url, sidecar: sc)
            }
        }
        let label: String
        switch flag {
        case .pick: label = "Flagged Pick"
        case .reject: label = "Flagged Reject"
        case .unflagged: label = "Unflagged"
        }
        showToast(label)
    }

    func applyCullSuggestion(for path: String) {
        let url = URL(fileURLWithPath: path)
        guard var sc = try? sidecarStore.loadSidecar(for: url),
              let suggestion = sc.culling.agentCullSuggestion
        else { return }
        if let flag = suggestion.suggestedFlag {
            sc.culling.flag = flag
        }
        if let rating = suggestion.suggestedRating {
            sc.culling.rating = rating
        }
        sc.culling.agentCullSuggestion = nil
        if (try? sidecarStore.saveSidecar(sc, for: url)) != nil {
            if path == activePath {
                activeSidecar = sc
            }
            updateEntrySummary(for: url, sidecar: sc)
            showToast("Applied agent culling suggestion")
        }
    }

    func dismissCullSuggestion(for path: String) {
        let url = URL(fileURLWithPath: path)
        guard var sc = try? sidecarStore.loadSidecar(for: url) else { return }
        sc.culling.agentCullSuggestion = nil
        if (try? sidecarStore.saveSidecar(sc, for: url)) != nil {
            if path == activePath {
                activeSidecar = sc
            }
            updateEntrySummary(for: url, sidecar: sc)
            showToast("Dismissed culling suggestion")
        }
    }

    private func resolveTargetPaths(_ explicit: Set<String>?) -> Set<String> {
        if let explicit, !explicit.isEmpty {
            return Set(explicit.map { URL(fileURLWithPath: $0).standardizedFileURL.resolvingSymlinksInPath().path })
        }
        if !selectedPaths.isEmpty { return selectedPaths }
        if let activePath { return [activePath] }
        return []
    }

    // MARK: - Copy / Paste / Batch Sync / Presets / Snapshots

    func copyActiveRecipe() {
        copiedRecipe = displayedRecipe
        showToast("Copied edit recipe")
    }

    func pasteCopiedRecipe(categories: Set<RecipeCategory> = RecipeCategory.defaultSyncSelection) {
        guard let copied = copiedRecipe else {
            showToast("No copied recipe in clipboard")
            return
        }
        let targets = resolveTargetPaths(nil)
        syncRecipe(copied, categories: categories, to: targets)
    }

    func syncRecipe(_ sourceRecipe: EditRecipe, categories: Set<RecipeCategory>, to targetPaths: Set<String>) {
        guard !targetPaths.isEmpty, !categories.isEmpty else { return }
        var count = 0
        for path in targetPaths {
            let url = URL(fileURLWithPath: path)
            var sc = (try? sidecarStore.loadSidecar(for: url)) ?? Sidecar(sourceFile: url.lastPathComponent)
            let before = sc.activeRecipe
            let after = before.applyingCategories(categories, from: sourceRecipe)
            if after != before {
                sc.activeRecipe = after
                if (try? sidecarStore.saveSidecar(sc, for: url)) != nil {
                    let stack = undoStacks[path] ?? {
                        let s = UndoStack(maxDepth: 100)
                        undoStacks[path] = s
                        return s
                    }()
                    stack.push(label: "Sync Edit Settings", before: before, after: after)
                    if path == activePath {
                        activeSidecar = sc
                        activeRecipe = after
                    }
                    updateEntrySummary(for: url, sidecar: sc)
                    Task {
                        await thumbnailLoader.invalidate(photoPath: path)
                    }
                    count += 1
                }
            }
        }
        if count > 0 {
            thumbnailRefreshVersion &+= 1
            rerenderActivePhoto()
        }
        showToast("Synced edits to \(count) photo\(count == 1 ? "" : "s")")
    }

    func reloadPresets() {
        presets = presetStore.listPresets()
    }

    func reloadFilmProfiles() {
        lutRegistry.reload()
        engine?.clearLUTCache()
        filmProfiles = lutRegistry.listProfiles()
        if let path = activePath, let proxy = proxyDecoded {
            scheduleFilmSimPreviewGeneration(for: proxy.texture, path: path)
        }
        rerenderActivePhoto()
    }

    /// Present a native macOS Open Panel to import official Fujifilm `.zip` LUT packs, folders, or `.cube` files.
    func presentImportLUTsPanel() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = true
        panel.allowsMultipleSelection = true
        panel.prompt = "Import LUTs"
        panel.message = "Select Fujifilm's official F-Log / F-Log2 / F-Log2C .zip pack, an extracted folder, or .cube files."
        if panel.runModal() == .OK, !panel.urls.isEmpty {
            importLUTs(from: panel.urls)
        }
    }

    /// Import official Fujifilm `.zip` / folder / `.cube` LUTs into `~/.config/koma/luts/` and refresh previews live.
    func importLUTs(from urls: [URL], into destination: URL = LutImporter.defaultUserLutsDirectory) {
        do {
            let result = try LutImporter.importLUTs(
                from: urls,
                into: destination,
                registry: lutRegistry
            )
            reloadFilmProfiles()
            let count = result.imported.count
            if count > 0 {
                let dedupSuffix = result.skippedDuplicates > 0 ? " (\(result.skippedDuplicates) duplicate grid skipped)" : ""
                showToast("Imported \(count) official LUT\(count == 1 ? "" : "s")\(dedupSuffix)")
            } else if !result.failed.isEmpty {
                errorMessage = "Could not import LUTs: \(result.failed.first?.reason ?? "invalid .cube format")"
            } else {
                showToast("No new .cube LUT files found")
            }
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    func savePreset(
        name: String,
        description: String,
        categories: Set<RecipeCategory> = RecipeCategory.defaultSyncSelection
    ) {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        let filteredRecipe = EditRecipe().applyingCategories(categories, from: displayedRecipe)
        let slug = PresetStore.slugify(trimmed)
        let isUpdate = presets.contains { $0.presetId == slug }
        do {
            _ = try presetStore.savePreset(
                name: trimmed,
                recipe: filteredRecipe,
                description: description,
                author: "user"
            )
            reloadPresets()
            showToast(isUpdate ? "Updated preset “\(trimmed)”" : "Saved preset “\(trimmed)”")
        } catch {
            errorMessage = "Failed to save preset: \(error.localizedDescription)"
        }
    }

    func updatePreset(
        _ preset: RecipePreset,
        categories: Set<RecipeCategory> = RecipeCategory.defaultSyncSelection
    ) {
        let filteredRecipe = EditRecipe().applyingCategories(categories, from: displayedRecipe)
        do {
            _ = try presetStore.savePreset(
                name: preset.name,
                recipe: filteredRecipe,
                description: preset.description,
                author: preset.author,
                presetId: preset.presetId
            )
            reloadPresets()
            showToast("Updated preset “\(preset.name)”")
        } catch {
            errorMessage = "Failed to update preset: \(error.localizedDescription)"
        }
    }

    func applyPreset(_ preset: RecipePreset) {
        let targets = resolveTargetPaths(nil)
        if targets.count > 1 && workspaceMode == .grid {
            syncRecipe(preset.recipe, categories: RecipeCategory.defaultSyncSelection, to: targets)
            showToast("Applied “\(preset.name)” to \(targets.count) photos")
            return
        }
        performAtomicEdit(label: "Apply Preset: \(preset.name)") { recipe in
            recipe = recipe.applyingCategories(RecipeCategory.defaultSyncSelection, from: preset.recipe)
        }
        showToast("Applied preset “\(preset.name)”")
    }

    func deletePreset(_ preset: RecipePreset) {
        if presetStore.deletePreset(id: preset.presetId) {
            reloadPresets()
            showToast("Deleted preset “\(preset.name)”")
        }
    }

    func createSnapshot(name: String, recipe: EditRecipe? = nil) {
        guard let photoURL = activePhotoURL else { return }
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        do {
            _ = try sidecarStore.createSnapshot(for: photoURL, name: trimmed, recipe: recipe ?? displayedRecipe)
            let updated = try sidecarStore.loadSidecar(for: photoURL)
            activeSidecar = updated
            updateEntrySummary(for: photoURL, sidecar: updated)
            showToast("Saved snapshot “\(trimmed)”")
        } catch {
            errorMessage = "Failed to save snapshot: \(error.localizedDescription)"
        }
    }

    func restoreSnapshot(_ snapshot: Snapshot) {
        activeProposalId = nil
        performAtomicEdit(label: "Restore Snapshot: \(snapshot.name)") { recipe in
            recipe = snapshot.recipe
        }
        showToast("Restored snapshot “\(snapshot.name)”")
    }

    func deleteSnapshot(_ snapshot: Snapshot) {
        guard let photoURL = activePhotoURL, var sc = activeSidecar else { return }
        sc.snapshots.removeAll { $0.id == snapshot.id }
        if (try? sidecarStore.saveSidecar(sc, for: photoURL)) != nil {
            activeSidecar = sc
            showToast("Deleted snapshot “\(snapshot.name)”")
        }
    }

    // MARK: - Proposal Review UX (Milestone 5)

    func selectProposal(_ proposalId: String?) {
        activeProposalId = proposalId
        if proposalId != nil {
            beforeSource = .activeBeforeProposal
            if beforeAfterMode == .off {
                beforeAfterMode = .split
            }
        } else {
            if beforeSource == .activeBeforeProposal {
                beforeSource = .neutral
            }
            if beforeAfterMode == .split {
                beforeAfterMode = .off
            }
        }
        rerenderActivePhoto()
    }

    func acceptActiveProposal() {
        guard let proposal = activeProposal, let photoURL = activePhotoURL else { return }
        let finalRecipe = tweakedProposalRecipes[proposal.proposalId] ?? proposal.proposedRecipe

        do {
            var sc = try sidecarStore.loadSidecar(for: photoURL)
            let before = sc.activeRecipe
            sc.activeRecipe = finalRecipe
            sc.pendingProposals.removeAll { $0.proposalId == proposal.proposalId }
            _ = try sidecarStore.saveSidecar(sc, for: photoURL)

            activeUndoStack?.push(
                label: "Accept Proposal: \(proposal.title)",
                before: before,
                after: finalRecipe
            )

            tweakedProposalRecipes.removeValue(forKey: proposal.proposalId)
            activeSidecar = sc
            activeRecipe = finalRecipe
            activeProposalId = sc.pendingProposals.first?.proposalId
            if activeProposalId == nil {
                beforeSource = .neutral
                beforeAfterMode = .off
            }

            updateEntrySummary(for: photoURL, sidecar: sc)
            let path = photoURL.path
            Task {
                await thumbnailLoader.invalidate(photoPath: path)
                thumbnailRefreshVersion &+= 1
            }
            rerenderActivePhoto()
            showToast("Accepted “\(proposal.title)”")
        } catch {
            errorMessage = "Failed to accept proposal: \(error.localizedDescription)"
        }
    }

    func saveActiveProposalAsSnapshot() {
        guard let proposal = activeProposal else { return }
        let finalRecipe = tweakedProposalRecipes[proposal.proposalId] ?? proposal.proposedRecipe
        createSnapshot(name: "Proposal: \(proposal.title)", recipe: finalRecipe)
    }

    func dismissActiveProposal() {
        guard let proposal = activeProposal, let photoURL = activePhotoURL else { return }
        do {
            let sc = try sidecarStore.dismissProposal(id: proposal.proposalId, for: photoURL)
            tweakedProposalRecipes.removeValue(forKey: proposal.proposalId)
            activeSidecar = sc
            activeProposalId = sc.pendingProposals.first?.proposalId
            if activeProposalId == nil {
                beforeSource = .neutral
                beforeAfterMode = .off
            }
            updateEntrySummary(for: photoURL, sidecar: sc)
            rerenderActivePhoto()
            showToast("Dismissed “\(proposal.title)”")
        } catch {
            errorMessage = "Failed to dismiss proposal: \(error.localizedDescription)"
        }
    }

    func acceptBatchProposals(batchId: String, selectedItemIds: Set<String>) {
        guard let group = batchGroups.first(where: { $0.batchId == batchId }) else { return }
        var acceptedCount = 0

        for item in group.items where selectedItemIds.contains(item.id) {
            let photoURL = URL(fileURLWithPath: item.photoPath)
            let stack = undoStacks[item.photoPath] ?? {
                let s = UndoStack(maxDepth: 100)
                undoStacks[item.photoPath] = s
                return s
            }()
            if let updated = try? sidecarStore.acceptProposal(
                id: item.proposal.proposalId,
                for: photoURL,
                undoStack: stack
            ) {
                if item.photoPath == activePath {
                    activeSidecar = updated
                    activeRecipe = updated.activeRecipe
                    if activeProposalId == item.proposal.proposalId {
                        activeProposalId = updated.pendingProposals.first?.proposalId
                    }
                }
                updateEntrySummary(for: photoURL, sidecar: updated)
                Task { await thumbnailLoader.invalidate(photoPath: item.photoPath) }
                acceptedCount += 1
            }
        }

        if acceptedCount > 0 {
            thumbnailRefreshVersion &+= 1
            rerenderActivePhoto()
        }
        showToast("Accepted \(acceptedCount) batch proposal\(acceptedCount == 1 ? "" : "s")")
    }

    func dismissBatchProposals(batchId: String) {
        guard let group = batchGroups.first(where: { $0.batchId == batchId }) else { return }
        for item in group.items {
            let photoURL = URL(fileURLWithPath: item.photoPath)
            if let updated = try? sidecarStore.dismissProposal(id: item.proposal.proposalId, for: photoURL) {
                if item.photoPath == activePath {
                    activeSidecar = updated
                    if activeProposalId == item.proposal.proposalId {
                        activeProposalId = updated.pendingProposals.first?.proposalId
                    }
                }
                updateEntrySummary(for: photoURL, sidecar: updated)
            }
        }
        rerenderActivePhoto()
        showToast("Dismissed batch “\(group.title)”")
    }

    /// Format a delta badge for a specific dotted field key (e.g. `"light.shadows"`) when previewing a proposal.
    func deltaBadge(for fieldKey: String, formattedDelta: (EditRecipe, EditRecipe) -> String?) -> ControlDeltaBadge? {
        guard activeProposal != nil else { return nil }
        let base = activeRecipe
        let proposed = displayedRecipe
        guard activeChangedFields.contains(fieldKey) else { return nil }
        guard let deltaText = formattedDelta(base, proposed) else { return nil }
        return ControlDeltaBadge(fieldKey: fieldKey, text: deltaText, isModified: true)
    }

    // MARK: - View Controls & Shortcuts

    func toggleBeforeAfterHold(active: Bool) {
        if active {
            if beforeAfterMode != .toggleHold {
                previousBeforeAfterMode = beforeAfterMode
                beforeAfterMode = .toggleHold
                rerenderActivePhoto()
            }
        } else if beforeAfterMode == .toggleHold {
            beforeAfterMode = previousBeforeAfterMode
            rerenderActivePhoto()
        }
    }

    func toggleBeforeAfterSplit() {
        beforeAfterMode = (beforeAfterMode == .split) ? .off : .split
        rerenderActivePhoto()
    }

    func toggleClippingOverlay() {
        showClippingOverlay.toggle()
        renderVersion &+= 1
    }

    func toggleCropMode() {
        let next = !isCropMode
        isCropMode = next
        if next {
            isColorPickerMode = false
            activeEyedropperWeights = [:]
            isGuidedPerspectiveMode = false
        }
        rerenderActivePhoto()
    }

    func toggleColorPickerMode() {
        let next = !isColorPickerMode
        isColorPickerMode = next
        if next {
            let wasCrop = isCropMode
            isCropMode = false
            isGuidedPerspectiveMode = false
            if wasCrop {
                rerenderActivePhoto()
            }
        } else {
            activeEyedropperWeights = [:]
        }
    }

    func toggleGuidedPerspectiveMode() {
        let next = !isGuidedPerspectiveMode
        isGuidedPerspectiveMode = next
        if next {
            let wasCrop = isCropMode
            isCropMode = false
            isColorPickerMode = false
            activeEyedropperWeights = [:]
            if wasCrop {
                rerenderActivePhoto()
            }
        }
    }

    func exitActiveCanvasModes() -> Bool {
        if isCropMode {
            toggleCropMode()
            return true
        }
        if isGuidedPerspectiveMode {
            toggleGuidedPerspectiveMode()
            return true
        }
        if isColorPickerMode {
            toggleColorPickerMode()
            return true
        }
        return false
    }

    /// Active rotated frame dimensions `(rotWidth, rotHeight)` for perspective transforms & Guided Lines.
    func activeRotatedDimensions() -> (width: Int, height: Int) {
        let srcW = activeSourceDecoded?.nativeWidth ?? renderedAfterTexture?.width ?? 1800
        let srcH = activeSourceDecoded?.nativeHeight ?? renderedAfterTexture?.height ?? 1200
        let rot90 = displayedRecipe.geometry.rotate90
        if rot90 == 90 || rot90 == 270 {
            return (max(1, srcH), max(1, srcW))
        }
        return (max(1, srcW), max(1, srcH))
    }

    /// Solve optimal Straighten + Vertical/Horizontal Keystone from `guidedLines` and apply as one Undo step.
    func applyGuidedPerspectiveSolve() {
        guard !guidedLines.isEmpty else { return }
        let dims = activeRotatedDimensions()
        let result = GuidedPerspectiveSolver.solve(
            lines: guidedLines,
            imageWidth: dims.width,
            imageHeight: dims.height,
            initial: displayedRecipe.geometry
        )
        guard result.didSolve else { return }
        lastGuidedResidualDeg = result.residualErrorDeg

        performAtomicEdit(label: "Guided Upright") { recipe in
            recipe.geometry.straightenDeg = result.straightenDeg
            recipe.geometry.perspectiveVertical = result.perspectiveVertical
            recipe.geometry.perspectiveHorizontal = result.perspectiveHorizontal
        }
        showToast(String(format: "Applied Guided Upright (%.1f° residual)", result.residualErrorDeg))
    }

    func setZoomFit() {
        zoomMode = .fit
        panOffset = .zero
        renderVersion &+= 1
    }

    func setZoom100() {
        zoomMode = .actualPixels
        zoomScale = 1.0
        panOffset = .zero
        requestFullResolutionIfNeeded()
        renderVersion &+= 1
    }

    func toggleZoomFit100() {
        if zoomMode == .actualPixels {
            setZoomFit()
        } else {
            setZoom100()
        }
    }

    func shareActivePhoto(from view: NSView) {
        guard let photoURL = activePhotoURL, let exporter else {
            showToast("No active photo to share")
            return
        }
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("koma-share", isDirectory: true)
        let stem = photoURL.deletingPathExtension().lastPathComponent
        let shareURL = tempDir.appendingPathComponent("\(stem)_koma.jpg")
        let recipe = displayedRecipe
        let lens = lensCorrectionEnabled

        Task {
            let result = await Task.detached(priority: .userInitiated) {
                try? exporter.export(
                    sourceURL: photoURL,
                    outputURL: shareURL,
                    recipe: recipe,
                    options: ExportOptions(
                        format: .jpeg,
                        quality: 92,
                        colorSpace: .displayP3,
                        maxLongEdge: 2048,
                        preserveExif: true,
                        overwrite: true,
                        lensCorrection: lens
                    )
                )
            }.value

            if let result {
                let fileURL = URL(fileURLWithPath: result.outputPath)
                let picker = NSSharingServicePicker(items: [fileURL])
                picker.show(relativeTo: view.bounds, of: view, preferredEdge: .minY)
            } else {
                self.showToast("Failed to prepare photo for Share Sheet")
            }
        }
    }

    // MARK: - Live IPC Handlers (Dispatched onto @MainActor from StudioIPCBridge)

    func handleIPCGetStudioState() -> JSONValue {
        let appVersion = (Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String)
            ?? KomaCoreVersion.current
        return .object([
            "mode": .string("live"),
            "open_folder": currentFolder.map { .string($0.path) } ?? .null,
            "active_photo": activePath.map { .string($0) } ?? .null,
            "selected_photos": .array(selectedPaths.sorted().map { .string($0) }),
            "koma_app_version": .string(appVersion),
            "app_recipe_schema_revision": .int(KomaCoreVersion.recipeSchemaRevision),
        ])
    }

    func handleIPCListPhotos(params: [String: JSONValue]?) throws -> JSONValue {
        let explicitFolderPath = params?["folder_path"]?.stringValue
        let fileTypeFilterParam = params?["file_type"]?.stringValue?.lowercased()
        let minRatingParam = params?["min_rating"]?.intValue
        let flagFilterParam = params?["flag"]?.stringValue?.lowercased()
        let hasProposalsParam = params?["has_proposals"]?.boolValue

        let targetFolder: URL
        let photoEntries: [PhotoEntry]
        if let explicitFolderPath, !explicitFolderPath.isEmpty {
            let resolved = URL(fileURLWithPath: (explicitFolderPath as NSString).expandingTildeInPath)
                .standardizedFileURL.resolvingSymlinksInPath()
            targetFolder = resolved
            if currentFolder?.path == resolved.path {
                photoEntries = entries
            } else {
                photoEntries = Self.normalizeEntries(try sidecarStore.listFolderPhotos(in: resolved))
            }
        } else if let currentFolder {
            targetFolder = currentFolder
            photoEntries = entries
        } else {
            return .object([
                "mode": .string("live"),
                "folder_path": .null,
                "total_count": .int(0),
                "filtered_count": .int(0),
                "photos": .array([]),
            ])
        }

        var photosJSON: [JSONValue] = []
        for entry in photoEntries {
            if let fileTypeFilterParam, fileTypeFilterParam != "all", entry.fileType.rawValue != fileTypeFilterParam {
                continue
            }
            if let minRatingParam, entry.rating < minRatingParam {
                continue
            }
            if let flagFilterParam, flagFilterParam != "all", entry.flag.rawValue != flagFilterParam {
                continue
            }
            if let hasProposalsParam {
                if (entry.pendingProposalCount > 0) != hasProposalsParam {
                    continue
                }
            }

            var itemObj: [String: JSONValue]
            if case .object(let encoded) = try JSONValue.fromEncodable(entry) {
                itemObj = encoded
            } else {
                itemObj = [:]
            }
            if let cull = cullingSuggestions[entry.path] {
                itemObj["agent_cull_suggestion"] = try JSONValue.fromEncodable(cull)
            } else if entry.hasSidecar,
                      let sc = try? sidecarStore.loadSidecar(for: URL(fileURLWithPath: entry.path)),
                      let cull = sc.culling.agentCullSuggestion
            {
                itemObj["agent_cull_suggestion"] = try JSONValue.fromEncodable(cull)
            } else {
                itemObj["agent_cull_suggestion"] = .null
            }
            photosJSON.append(.object(itemObj))
        }

        return .object([
            "mode": .string("live"),
            "folder_path": .string(targetFolder.path),
            "total_count": .int(photoEntries.count),
            "filtered_count": .int(photosJSON.count),
            "photos": .array(photosJSON),
        ])
    }

    func handleIPCProposeEdit(params: [String: JSONValue]?) throws -> JSONValue {
        guard let photoPath = params?["photo_path"]?.stringValue, !photoPath.isEmpty else {
            throw IPCErrorObject(code: IPCErrorObject.invalidParamsCode, message: "Missing 'photo_path'.")
        }
        let photoURL = URL(fileURLWithPath: photoPath).standardizedFileURL.resolvingSymlinksInPath()

        var incoming: [EditProposal] = []
        if let arr = params?["proposals"]?.arrayValue {
            for val in arr {
                incoming.append(try val.decode(EditProposal.self))
            }
        } else if let single = params?["proposal"] {
            incoming.append(try single.decode(EditProposal.self))
        }
        guard !incoming.isEmpty else {
            throw IPCErrorObject(code: IPCErrorObject.invalidParamsCode, message: "Missing 'proposals' or 'proposal'.")
        }

        var updatedSidecar = try sidecarStore.loadSidecar(for: photoURL)
        for proposal in incoming {
            updatedSidecar = try sidecarStore.addProposal(proposal, for: photoURL)
        }

        // Live UI update without polling!
        if activePath == photoURL.path {
            activeSidecar = updatedSidecar
            activeProposalId = incoming[0].proposalId
            beforeSource = .activeBeforeProposal
            beforeAfterMode = .split
            rerenderActivePhoto()
        }
        updateEntrySummary(for: photoURL, sidecar: updatedSidecar)
        showToast("Agent proposed \(incoming.count) look\(incoming.count == 1 ? "" : "s") for \(photoURL.lastPathComponent)")

        let encodedProposals = try incoming.map { try JSONValue.fromEncodable($0) }
        return .object([
            "mode": .string("live"),
            "accepted_by_gui": .bool(true),
            "photo_path": .string(photoURL.path),
            "base_recipe_hash": .string(updatedSidecar.activeRecipe.canonicalHash()),
            "proposals": .array(encodedProposals),
            "pending_proposal_count": .int(updatedSidecar.pendingProposals.count),
        ])
    }

    func handleIPCClearProposals(params: [String: JSONValue]?) throws -> JSONValue {
        guard let photoPath = params?["photo_path"]?.stringValue, !photoPath.isEmpty else {
            throw IPCErrorObject(code: IPCErrorObject.invalidParamsCode, message: "Missing 'photo_path'.")
        }
        let photoURL = URL(fileURLWithPath: photoPath).standardizedFileURL.resolvingSymlinksInPath()
        let proposalId = params?["proposal_id"]?.stringValue

        let before = try sidecarStore.loadSidecar(for: photoURL)
        let after: Sidecar
        if let proposalId, !proposalId.isEmpty {
            after = try sidecarStore.dismissProposal(id: proposalId, for: photoURL)
        } else {
            after = try sidecarStore.clearProposals(for: photoURL)
        }
        let removedCount = max(0, before.pendingProposals.count - after.pendingProposals.count)

        if activePath == photoURL.path {
            activeSidecar = after
            if let pid = activeProposalId,
               !after.pendingProposals.contains(where: { $0.proposalId == pid })
            {
                activeProposalId = after.pendingProposals.first?.proposalId
                if activeProposalId == nil {
                    beforeSource = .neutral
                    beforeAfterMode = .off
                }
            }
            rerenderActivePhoto()
        }
        updateEntrySummary(for: photoURL, sidecar: after)

        return .object([
            "mode": .string("live"),
            "cleared": .bool(true),
            "photo_path": .string(photoURL.path),
            "cleared_proposal_id": proposalId.map { .string($0) } ?? .null,
            "removed_count": .int(removedCount),
            "remaining_proposal_count": .int(after.pendingProposals.count),
        ])
    }

    func handleIPCProposeBatchEdits(params: [String: JSONValue]?) throws -> JSONValue {
        guard let batchId = params?["batch_id"]?.stringValue, !batchId.isEmpty,
              let items = params?["items"]?.arrayValue, !items.isEmpty
        else {
            throw IPCErrorObject(code: IPCErrorObject.invalidParamsCode, message: "Missing 'batch_id' or 'items'.")
        }

        var persistedItems: [JSONValue] = []
        for item in items {
            guard case .object(let obj) = item,
                  let photoPath = obj["photo_path"]?.stringValue,
                  let proposalVal = obj["proposal"]
            else {
                throw IPCErrorObject(code: IPCErrorObject.invalidParamsCode, message: "Malformed batch item.")
            }
            let photoURL = URL(fileURLWithPath: photoPath).standardizedFileURL.resolvingSymlinksInPath()
            let proposal = try proposalVal.decode(EditProposal.self)
            let updated = try sidecarStore.addProposal(proposal, for: photoURL)
            if activePath == photoURL.path {
                activeSidecar = updated
            }
            updateEntrySummary(for: photoURL, sidecar: updated)
            persistedItems.append(.object([
                "photo_path": .string(photoURL.path),
                "proposal": try JSONValue.fromEncodable(proposal),
            ]))
        }

        refreshFolderSidecarIndexes()
        showToast("Agent submitted batch proposal (\(persistedItems.count) photos)")

        return .object([
            "mode": .string("live"),
            "queued_in_gui": .bool(true),
            "batch_id": .string(batchId),
            "count": .int(persistedItems.count),
            "items": .array(persistedItems),
        ])
    }

    func handleIPCProposeCullingFlags(params: [String: JSONValue]?) throws -> JSONValue {
        guard let items = params?["suggestions"]?.arrayValue, !items.isEmpty else {
            throw IPCErrorObject(code: IPCErrorObject.invalidParamsCode, message: "Missing 'suggestions'.")
        }

        var resultsJSON: [JSONValue] = []
        for item in items {
            guard case .object(let obj) = item,
                  let photoPath = obj["photo_path"]?.stringValue,
                  let suggestionVal = obj["agent_cull_suggestion"]
            else {
                throw IPCErrorObject(code: IPCErrorObject.invalidParamsCode, message: "Malformed culling suggestion item.")
            }
            let photoURL = URL(fileURLWithPath: photoPath).standardizedFileURL.resolvingSymlinksInPath()
            let suggestion = try suggestionVal.decode(AgentCullSuggestion.self)
            var sc = try sidecarStore.loadSidecar(for: photoURL)
            let existingFlag = sc.culling.flag
            let existingRating = sc.culling.rating
            // STRICT GUARD: never overwrite user's rating/flag; only populate agent_cull_suggestion.
            sc.culling.agentCullSuggestion = suggestion
            _ = try sidecarStore.saveSidecar(sc, for: photoURL)

            if activePath == photoURL.path {
                activeSidecar = sc
            }
            updateEntrySummary(for: photoURL, sidecar: sc)

            resultsJSON.append(.object([
                "photo_path": .string(photoURL.path),
                "existing_flag": .string(existingFlag.rawValue),
                "existing_rating": .int(existingRating),
                "agent_cull_suggestion": try JSONValue.fromEncodable(suggestion),
                "confidence": obj["confidence"] ?? .null,
            ]))
        }

        showToast("Agent suggested culling flags for \(resultsJSON.count) photo\(resultsJSON.count == 1 ? "" : "s")")

        return .object([
            "mode": .string("live"),
            "cull_suggestions_queued": .bool(true),
            "count": .int(resultsJSON.count),
            "suggestions": .array(resultsJSON),
        ])
    }

    func handleIPCNotifyPresetsChanged() -> JSONValue {
        reloadPresets()
        showToast("Preset library updated by agent")
        return .object([
            "mode": .string("live"),
            "refreshed": .bool(true),
            "preset_count": .int(presets.count),
        ])
    }

    /// Detects a nearby `raw/` photo folder for one-click Quick-Open on the empty Welcome screen
    /// without hardcoding user-specific paths (checks CWD, app-bundle parent workspace, and first recent folder's sibling).
    func suggestedRawFolderURL() -> URL? {
        var candidates: [URL] = []
        let cwd = URL(fileURLWithPath: FileManager.default.currentDirectoryPath, isDirectory: true)
        candidates.append(cwd.appendingPathComponent("raw", isDirectory: true))

        // When launched from `<workspace>/build/Koma.app`, check `<workspace>/raw`
        let bundleParent = Bundle.main.bundleURL.deletingLastPathComponent().deletingLastPathComponent()
        candidates.append(bundleParent.appendingPathComponent("raw", isDirectory: true))

        // If a recent folder sits inside a workspace (e.g. `.../exports`), check sibling `raw/`
        if let firstRecent = recentFolders.first {
            candidates.append(firstRecent.deletingLastPathComponent().appendingPathComponent("raw", isDirectory: true))
        }

        for candidate in candidates {
            let resolved = candidate.standardizedFileURL.resolvingSymlinksInPath()
            var isDir: ObjCBool = false
            if FileManager.default.fileExists(atPath: resolved.path, isDirectory: &isDir), isDir.boolValue {
                return resolved
            }
        }
        return nil
    }

    // MARK: - Recent Folders & Toasts

    private static func loadRecentFolders() -> [URL] {
        let paths = UserDefaults.standard.stringArray(forKey: recentFoldersDefaultsKey) ?? []
        return paths.compactMap { path in
            var isDir: ObjCBool = false
            guard FileManager.default.fileExists(atPath: path, isDirectory: &isDir), isDir.boolValue else {
                return nil
            }
            return URL(fileURLWithPath: path, isDirectory: true)
        }
    }

    private func recordRecentFolder(_ url: URL) {
        var list = recentFolders.filter { $0.path != url.path }
        list.insert(url, at: 0)
        if list.count > 8 {
            list = Array(list.prefix(8))
        }
        recentFolders = list
        UserDefaults.standard.set(list.map(\.path), forKey: Self.recentFoldersDefaultsKey)
    }

    func showToast(_ message: String) {
        statusToast = message
        toastTask?.cancel()
        toastTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(2.4))
            guard !Task.isCancelled else { return }
            self?.statusToast = nil
        }
    }
}
