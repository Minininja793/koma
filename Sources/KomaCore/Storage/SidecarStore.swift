import Darwin
import Foundation

public enum SidecarStoreError: Error, LocalizedError, Sendable {
    case folderNotFound(URL)
    case proposalNotFound(id: String, filename: String)

    public var errorDescription: String? {
        switch self {
        case let .folderNotFound(url):
            return "Photo folder not found: \(url.path)"
        case let .proposalNotFound(id, filename):
            return "Proposal '\(id)' not found for \(filename)."
        }
    }
}

public struct SidecarStore: Sendable {
    public static let sidecarDirName = ".koma"
    public static let folderStateFileName = "folder.json"

    public init() {}

    public func sidecarDir(for folder: URL) -> URL {
        folder.standardizedFileURL.appendingPathComponent(Self.sidecarDirName, isDirectory: true)
    }

    public func sidecarURL(for photoURL: URL) -> URL {
        let standardized = photoURL.standardizedFileURL
        return sidecarDir(for: standardized.deletingLastPathComponent())
            .appendingPathComponent("\(standardized.lastPathComponent).json", isDirectory: false)
    }

    public func hasSidecar(for photoURL: URL) -> Bool {
        var isDir: ObjCBool = false
        let exists = FileManager.default.fileExists(atPath: sidecarURL(for: photoURL).path, isDirectory: &isDir)
        return exists && !isDir.boolValue
    }

    public func loadSidecar(for photoURL: URL) throws -> Sidecar {
        let scURL = sidecarURL(for: photoURL)
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: scURL.path, isDirectory: &isDir), !isDir.boolValue else {
            return Sidecar(sourceFile: photoURL.lastPathComponent)
        }
        let data = try Data(contentsOf: scURL)
        return try JSONDecoder.komaTolerant().decode(Sidecar.self, from: data)
    }

    @discardableResult
    public func saveSidecar(_ sidecar: Sidecar, for photoURL: URL) throws -> URL {
        var normalized = sidecar
        normalized.sourceFile = photoURL.lastPathComponent
        let scURL = sidecarURL(for: photoURL)
        let data = try Self.encodePrettyJSON(normalized)
        try AtomicIO.writeData(data, to: scURL)
        return scURL
    }

    public func loadFolderState(in folder: URL) throws -> FolderState {
        let stateURL = sidecarDir(for: folder).appendingPathComponent(Self.folderStateFileName, isDirectory: false)
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: stateURL.path, isDirectory: &isDir), !isDir.boolValue else {
            return FolderState()
        }
        let data = try Data(contentsOf: stateURL)
        return try JSONDecoder.komaTolerant().decode(FolderState.self, from: data)
    }

    @discardableResult
    public func saveFolderState(_ state: FolderState, in folder: URL) throws -> URL {
        let stateURL = sidecarDir(for: folder).appendingPathComponent(Self.folderStateFileName, isDirectory: false)
        let data = try Self.encodePrettyJSON(state)
        try AtomicIO.writeData(data, to: stateURL)
        return stateURL
    }

    public func listFolderPhotos(in folder: URL) throws -> [PhotoEntry] {
        let root = folder.standardizedFileURL
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: root.path, isDirectory: &isDir), isDir.boolValue else {
            throw SidecarStoreError.folderNotFound(root)
        }

        let contents = try FileManager.default.contentsOfDirectory(
            at: root,
            includingPropertiesForKeys: [.isRegularFileKey, .fileSizeKey, .contentModificationDateKey],
            options: [.skipsHiddenFiles]
        )

        let imageURLs = contents
            .filter { url in
                let name = url.lastPathComponent
                guard !name.hasPrefix(".") else { return false }
                let values = try? url.resourceValues(forKeys: [.isRegularFileKey])
                guard values?.isRegularFile == true else { return false }
                return KomaImageFormat.isSupportedImage(url)
            }
            .sorted {
                $0.lastPathComponent.localizedCaseInsensitiveCompare($1.lastPathComponent) == .orderedAscending
            }

        var byStem: [String: [URL]] = [:]
        for url in imageURLs {
            let stem = KomaImageFormat.photoStemKey(url)
            byStem[stem, default: []].append(url)
        }

        var companionMap: [String: String] = [:]
        for group in byStem.values where group.count >= 2 {
            let raws = group.filter { KomaImageFormat.isRawFile($0) }
            let rasters = group.filter { !KomaImageFormat.isRawFile($0) }
            if let primaryRaw = raws.first, let primaryRaster = rasters.first {
                companionMap[primaryRaw.lastPathComponent] = primaryRaster.lastPathComponent
                companionMap[primaryRaster.lastPathComponent] = primaryRaw.lastPathComponent
            }
        }

        var entries: [PhotoEntry] = []
        entries.reserveCapacity(imageURLs.count)

        for url in imageURLs {
            var st = Darwin.stat()
            let statOK = Darwin.lstat(url.path, &st) == 0
            let fileSize = statOK ? Int(st.st_size) : 0
            let mtime = statOK
                ? Double(st.st_mtimespec.tv_sec) + Double(st.st_mtimespec.tv_nsec) / 1_000_000_000.0
                : 0.0

            let hasSc = hasSidecar(for: url)
            var rating = 0
            var flag: CullingFlag = .unflagged
            var isEdited = false
            var pendingCount = 0

            if hasSc, let sc = try? loadSidecar(for: url) {
                rating = sc.culling.rating
                flag = sc.culling.flag
                isEdited = !sc.activeRecipe.isNeutral
                pendingCount = sc.pendingProposals.count
            }

            let ext = url.pathExtension.isEmpty ? "" : ".\(url.pathExtension.lowercased())"
            let fileType: PhotoFileType = KomaImageFormat.isRawFile(url) ? .raw : .raster

            entries.append(
                PhotoEntry(
                    filename: url.lastPathComponent,
                    path: url.path,
                    fileType: fileType,
                    fileExtension: ext,
                    fileSizeBytes: fileSize,
                    mtime: mtime,
                    pairedCompanion: companionMap[url.lastPathComponent],
                    hasSidecar: hasSc,
                    rating: rating,
                    flag: flag,
                    isEdited: isEdited,
                    pendingProposalCount: pendingCount
                )
            )
        }

        return entries
    }

    @discardableResult
    public func createSnapshot(
        for photoURL: URL,
        name: String,
        recipe: EditRecipe? = nil
    ) throws -> Snapshot {
        var sc = try loadSidecar(for: photoURL)
        let shortId = String(UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased().prefix(8))
        let snapshot = Snapshot(
            id: "snap_\(shortId)",
            name: name,
            recipe: recipe ?? sc.activeRecipe
        )
        sc.snapshots.append(snapshot)
        try saveSidecar(sc, for: photoURL)
        return snapshot
    }

    @discardableResult
    public func addProposal(_ proposal: EditProposal, for photoURL: URL) throws -> Sidecar {
        var sc = try loadSidecar(for: photoURL)
        sc.pendingProposals.removeAll { $0.proposalId == proposal.proposalId }
        sc.pendingProposals.append(proposal)
        try saveSidecar(sc, for: photoURL)
        return sc
    }

    @discardableResult
    public func acceptProposal(
        id proposalId: String,
        for photoURL: URL,
        undoStack: UndoStack? = nil
    ) throws -> Sidecar {
        var sc = try loadSidecar(for: photoURL)
        guard let match = sc.pendingProposals.first(where: { $0.proposalId == proposalId }) else {
            throw SidecarStoreError.proposalNotFound(id: proposalId, filename: photoURL.lastPathComponent)
        }

        let before = sc.activeRecipe
        let after = match.proposedRecipe
        sc.activeRecipe = after
        sc.pendingProposals.removeAll { $0.proposalId == proposalId }
        try saveSidecar(sc, for: photoURL)

        undoStack?.push(label: "Accept Proposal: \(match.title)", before: before, after: after)
        return sc
    }

    @discardableResult
    public func dismissProposal(id proposalId: String, for photoURL: URL) throws -> Sidecar {
        var sc = try loadSidecar(for: photoURL)
        sc.pendingProposals.removeAll { $0.proposalId == proposalId }
        try saveSidecar(sc, for: photoURL)
        return sc
    }

    @discardableResult
    public func clearProposals(for photoURL: URL) throws -> Sidecar {
        var sc = try loadSidecar(for: photoURL)
        sc.pendingProposals.removeAll()
        try saveSidecar(sc, for: photoURL)
        return sc
    }

    private static func encodePrettyJSON<T: Encodable>(_ value: T) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        var data = try encoder.encode(value)
        data.append(0x0A)
        return data
    }
}
