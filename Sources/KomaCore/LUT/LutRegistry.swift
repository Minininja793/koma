import Foundation

/// Discovery source priority for a `.cube` 3D LUT profile.
public enum LutSource: String, Codable, Hashable, Sendable {
    case builtin
    case workspace
    case user
    case custom
}

/// Lightweight metadata describing a discovered 3D LUT film simulation profile.
public struct LutProfileInfo: Codable, Equatable, Hashable, Sendable {
    public let profileId: String
    public let name: String
    public let url: URL
    public let source: LutSource
    public let size: Int
    public let inputSpace: LutInputSpace

    public init(
        profileId: String,
        name: String,
        url: URL,
        source: LutSource,
        size: Int,
        inputSpace: LutInputSpace = .srgb
    ) {
        self.profileId = profileId
        self.name = name
        self.url = url
        self.source = source
        self.size = size
        self.inputSpace = inputSpace
    }

    private enum CodingKeys: String, CodingKey {
        case profileId = "profile_id"
        case name
        case url
        case source
        case size
        case inputSpace = "input_space"
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.profileId = try container.decode(String.self, forKey: .profileId)
        self.name = try container.decode(String.self, forKey: .name)
        self.url = try container.decode(URL.self, forKey: .url)
        self.source = try container.decode(LutSource.self, forKey: .source)
        self.size = try container.decode(Int.self, forKey: .size)
        self.inputSpace = try container.decodeIfPresent(LutInputSpace.self, forKey: .inputSpace)
            ?? LutInputSpace.detect(filenameOrId: profileId, title: name)
    }
}

/// Canonical Fujifilm Film Simulation naming & alias normalization shared by `LutRegistry` and `LutImporter`.
public enum FujifilmLutNaming {
    /// Ordered longest/most-specific first so compound names match before prefixes.
    private static let canonicalEntries: [(canonicalId: String, displayName: String, tokens: [String])] = [
        ("eterna_bleach_bypass", "Eterna Bleach Bypass", ["eternableachbypass", "bleachbypass", "eternabb"]),
        ("classic_chrome", "Classic Chrome", ["classicchrome"]),
        ("classic_neg", "Classic Neg", ["classicneg", "classicnegative"]),
        ("nostalgic_neg", "Nostalgic Neg", ["nostalgicneg", "nostalgicnegative"]),
        ("reala_ace", "Reala Ace", ["realaace"]),
        ("pro_neg_std", "Pro Neg Std", ["pronegstd", "pronegstandard"]),
        ("pro_neg_hi", "Pro Neg Hi", ["proneghi", "proneghigh"]),
        ("provia", "Provia", ["provia", "standard"]),
        ("velvia", "Velvia", ["velvia", "vivid"]),
        ("astia", "Astia", ["astia", "soft"]),
        ("eterna", "Eterna", ["eterna"]),
        ("acros", "Acros", ["acros"]),
    ]

    /// Extract the canonical Fujifilm Film Simulation key (e.g., `"classic_neg"`) from a filename,
    /// profile ID, or title, or `nil` if it does not match a known Fujifilm simulation.
    public static func canonicalSimKey(for text: String) -> String? {
        let norm = normalizeCompact(text)
        guard !norm.isEmpty else { return nil }
        for entry in canonicalEntries {
            for token in entry.tokens {
                if norm.contains(token) {
                    return entry.canonicalId
                }
            }
        }
        return nil
    }

    /// Format a clean display name for a `.cube` LUT (e.g., `Classic Neg (F-Log2)` for official
    /// Fujifilm files, or the `.cube` header title for custom creative LUTs).
    public static func displayName(
        stem: String,
        headerTitle: String?,
        inputSpace: LutInputSpace
    ) -> String {
        if inputSpace != .srgb, let key = canonicalSimKey(for: "\(stem) \(headerTitle ?? "")"),
           let entry = canonicalEntries.first(where: { $0.canonicalId == key })
        {
            return "\(entry.displayName) (\(inputSpace.badgeLabel))"
        }
        if let title = headerTitle?.trimmingCharacters(in: .whitespacesAndNewlines),
           !title.isEmpty,
           !title.lowercased().contains("33grid"),
           !title.lowercased().contains("65grid"),
           !title.lowercased().contains("_bt.709")
        {
            return title
        }
        if let key = canonicalSimKey(for: stem),
           let entry = canonicalEntries.first(where: { $0.canonicalId == key })
        {
            return inputSpace == .srgb ? entry.displayName : "\(entry.displayName) (\(inputSpace.badgeLabel))"
        }
        return stem
            .replacingOccurrences(of: "_", with: " ")
            .replacingOccurrences(of: "-", with: " ")
            .capitalized
    }

    private static func normalizeCompact(_ s: String) -> String {
        var out = ""
        out.reserveCapacity(s.count)
        for ch in s.lowercased() where ch.isLetter || ch.isNumber {
            out.append(ch)
        }
        return out
    }
}

/// Thread-safe discovery and caching registry for built-in, workspace, user, and custom `.cube` 3D LUTs.
public final class LutRegistry: @unchecked Sendable {
    private let lock = NSLock()
    private let extraDirs: [URL]
    private let includeDefaultSearchPaths: Bool
    private var cache: [String: CubeLUT] = [:]
    private var profilesCache: [LutProfileInfo]?

    public init(
        extraDirs: [URL] = [],
        includeDefaultSearchPaths: Bool = true
    ) {
        self.extraDirs = extraDirs
        self.includeDefaultSearchPaths = includeDefaultSearchPaths
    }

    /// Locate the built-in `luts/` directory from a packaged `.app` bundle (`Contents/Resources/luts/`,
    /// including when invoked from `Contents/Helpers/koma-mcp` or `koma-cli`), source checkout, or CWD.
    public static func defaultBuiltinLutsDirectory() -> URL? {
        if let bundleCandidate = Bundle.main.resourceURL?.appendingPathComponent("luts", isDirectory: true),
           isDirectory(bundleCandidate)
        {
            return bundleCandidate.standardizedFileURL
        }

        if let execURL = Bundle.main.executableURL?.standardizedFileURL.resolvingSymlinksInPath() {
            let contentsDir = execURL.deletingLastPathComponent().deletingLastPathComponent()
            let helperSibling = contentsDir.appendingPathComponent("Resources/luts", isDirectory: true)
            if isDirectory(helperSibling) {
                return helperSibling.standardizedFileURL
            }
        }

        var dir = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
        for _ in 0..<6 {
            let candidate = dir.appendingPathComponent("assets/luts", isDirectory: true)
            if isDirectory(candidate) {
                return candidate.standardizedFileURL
            }
            let parent = dir.deletingLastPathComponent()
            if parent.path == dir.path { break }
            dir = parent
        }

        let cwdCandidate = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
            .appendingPathComponent("assets/luts", isDirectory: true)
        if isDirectory(cwdCandidate) {
            return cwdCandidate.standardizedFileURL
        }

        return nil
    }

    /// Return all discovered LUT profiles sorted cleanly by display name / profileId.
    /// Later roots override earlier roots on matching `profileId` (`builtin` < `workspace` < `user` < `custom`).
    public func listProfiles() -> [LutProfileInfo] {
        lock.lock()
        if let cached = profilesCache {
            lock.unlock()
            return cached
        }
        lock.unlock()

        let discovered = scanProfiles()

        lock.lock()
        profilesCache = discovered
        lock.unlock()
        return discovered
    }

    /// Resolve a `LutProfileInfo` by exact `profileId` (case-insensitive) or canonical Fujifilm alias
    /// (e.g., `"classic_neg"` → `"flog2_fgamut_to_classicneg_bt.709_33grid_v.1.00"`).
    public func resolveProfile(for profileId: String) -> LutProfileInfo? {
        let trimmed = profileId.trimmingCharacters(in: .whitespacesAndNewlines)
        let key = trimmed.lowercased()
        guard !key.isEmpty else { return nil }

        let profiles = listProfiles()

        // 1. Exact profileId match
        if let exact = profiles.first(where: { $0.profileId == key }) {
            return exact
        }

        // 2. Canonical Fujifilm alias lookup
        guard let targetCanonical = FujifilmLutNaming.canonicalSimKey(for: key) else {
            return nil
        }

        let candidates = profiles.filter { info in
            FujifilmLutNaming.canonicalSimKey(for: "\(info.profileId) \(info.name)") == targetCanonical
        }
        guard !candidates.isEmpty else { return nil }

        // Prefer F-Log2 > F-Log2C > F-Log > sRGB, BT.709 over WDR, and 33-grid for fast tetrahedral accuracy
        return candidates.sorted { lhs, rhs in
            let lScore = Self.aliasPriorityScore(lhs)
            let rScore = Self.aliasPriorityScore(rhs)
            if lScore != rScore { return lScore > rScore }
            return lhs.profileId < rhs.profileId
        }.first
    }

    /// Load and cache a `.cube` LUT by `profileId` (exact or canonical Fujifilm alias) or direct `.cube` file path.
    public func lut(for profileId: String) throws -> CubeLUT {
        let trimmed = profileId.trimmingCharacters(in: .whitespacesAndNewlines)
        let key = trimmed.lowercased()

        lock.lock()
        if let cached = cache[key] {
            lock.unlock()
            return cached
        }
        lock.unlock()

        // Direct file path support
        let directURL = URL(fileURLWithPath: trimmed)
        if directURL.pathExtension.lowercased() == "cube",
           FileManager.default.fileExists(atPath: directURL.path)
        {
            let parsed = try CubeLUT.parse(contentsOf: directURL)
            lock.lock()
            cache[key] = parsed
            lock.unlock()
            return parsed
        }

        if let match = resolveProfile(for: trimmed) {
            let parsed = try CubeLUT.parse(contentsOf: match.url, id: match.profileId)
            lock.lock()
            cache[key] = parsed
            cache[match.profileId] = parsed
            lock.unlock()
            return parsed
        }

        let profiles = listProfiles()
        throw CubeLUTError.profileNotFound(trimmed, available: profiles.map(\.profileId))
    }

    /// Clear all cached profiles and parsed LUTs so subsequent queries re-scan disk.
    public func reload() {
        lock.lock()
        cache.removeAll()
        profilesCache = nil
        lock.unlock()
    }

    // MARK: - Discovery Internals

    private static func aliasPriorityScore(_ info: LutProfileInfo) -> Int {
        var score = 0
        switch info.inputSpace {
        case .fLog2: score += 400
        case .fLog2C: score += 350
        case .fLog: score += 300
        case .srgb: score += 200
        }
        let lower = info.profileId.lowercased()
        if lower.contains("709") { score += 40 }
        if lower.contains("wdr") { score -= 50 }
        if info.size == 33 { score += 15 }
        return score
    }

    private func searchRoots() -> [(LutSource, URL)] {
        var roots: [(LutSource, URL)] = []
        var seenPaths: Set<String> = []

        func appendIfUnique(_ source: LutSource, _ url: URL) {
            let std = url.standardizedFileURL
            if seenPaths.insert(std.path).inserted {
                roots.append((source, std))
            }
        }

        if includeDefaultSearchPaths {
            if let builtin = Self.defaultBuiltinLutsDirectory() {
                appendIfUnique(.builtin, builtin)
                let projectRoot = builtin
                    .deletingLastPathComponent() // assets/
                    .deletingLastPathComponent() // project root
                appendIfUnique(.workspace, projectRoot.appendingPathComponent("luts", isDirectory: true))
            }

            let cwd = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
            appendIfUnique(.builtin, cwd.appendingPathComponent("assets/luts", isDirectory: true))
            appendIfUnique(.workspace, cwd.appendingPathComponent("luts", isDirectory: true))

            appendIfUnique(.user, LutImporter.defaultUserLutsDirectory)
        }

        for dir in extraDirs {
            appendIfUnique(.custom, dir)
        }

        return roots
    }

    private func scanProfiles() -> [LutProfileInfo] {
        var found: [String: LutProfileInfo] = [:]
        let fm = FileManager.default

        for (source, directory) in searchRoots() {
            guard Self.isDirectory(directory) else { continue }
            guard let items = try? fm.contentsOfDirectory(
                at: directory,
                includingPropertiesForKeys: [.isRegularFileKey],
                options: [.skipsHiddenFiles]
            ) else {
                continue
            }

            let cubeFiles = items
                .filter { $0.pathExtension.lowercased() == "cube" && !$0.lastPathComponent.hasPrefix("._") }
                .sorted { $0.lastPathComponent.localizedCaseInsensitiveCompare($1.lastPathComponent) == .orderedAscending }

            for cubeURL in cubeFiles {
                let stem = cubeURL.deletingPathExtension().lastPathComponent
                let profileId = stem.lowercased()
                let (headerTitle, size) = Self.peekCubeHeader(at: cubeURL)
                let inputSpace = LutInputSpace.detect(filenameOrId: stem, title: headerTitle ?? "")
                let displayName = FujifilmLutNaming.displayName(
                    stem: stem,
                    headerTitle: headerTitle,
                    inputSpace: inputSpace
                )
                found[profileId] = LutProfileInfo(
                    profileId: profileId,
                    name: displayName,
                    url: cubeURL.standardizedFileURL,
                    source: source,
                    size: size,
                    inputSpace: inputSpace
                )
            }
        }

        return found.values.sorted {
            let cmp = $0.name.localizedCaseInsensitiveCompare($1.name)
            if cmp != .orderedSame { return cmp == .orderedAscending }
            return $0.profileId < $1.profileId
        }
    }

    private static func isDirectory(_ url: URL) -> Bool {
        var isDir: ObjCBool = false
        return FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir) && isDir.boolValue
    }

    /// Read only the header bytes of a `.cube` file to extract `TITLE` and `LUT_3D_SIZE` quickly.
    internal static func peekCubeHeader(at url: URL) -> (title: String?, size: Int) {
        var title: String?
        var size = 0

        guard let handle = try? FileHandle(forReadingFrom: url) else {
            return (title, size)
        }
        defer { try? handle.close() }

        guard let headerData = try? handle.read(upToCount: 4096) else {
            return (title, size)
        }
        let text = String(decoding: headerData, as: UTF8.self)

        var linesRead = 0
        for rawLine in text.split(omittingEmptySubsequences: false, whereSeparator: { $0 == "\n" || $0 == "\r" }) {
            linesRead += 1
            if linesRead > 32 { break }
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            if line.isEmpty || line.hasPrefix("#") { continue }

            let upper = line.uppercased()
            if upper.hasPrefix("TITLE") {
                let rest = line.dropFirst(5).trimmingCharacters(in: .whitespaces)
                if !rest.isEmpty {
                    title = rest.trimmingCharacters(in: CharacterSet(charactersIn: "\"'"))
                }
            } else if upper.hasPrefix("LUT_3D_SIZE") {
                let parts = line.split(whereSeparator: { $0 == " " || $0 == "\t" })
                if parts.count >= 2, let parsed = Int(parts[1]) {
                    size = parsed
                    break
                }
            }
        }

        return (title, size)
    }
}

// MARK: - Official Fujifilm LUT Importer (.zip / folder / .cube)

public struct LutImportFailure: Equatable, Sendable {
    public let filename: String
    public let reason: String

    public init(filename: String, reason: String) {
        self.filename = filename
        self.reason = reason
    }
}

public struct LutImportResult: Equatable, Sendable {
    public let imported: [LutProfileInfo]
    public let skippedDuplicates: Int
    public let failed: [LutImportFailure]
    public let destinationDirectory: URL

    public init(
        imported: [LutProfileInfo],
        skippedDuplicates: Int,
        failed: [LutImportFailure],
        destinationDirectory: URL
    ) {
        self.imported = imported
        self.skippedDuplicates = skippedDuplicates
        self.failed = failed
        self.destinationDirectory = destinationDirectory
    }
}

public enum LutImporterError: Error, LocalizedError, Sendable {
    case unzipFailed(String)
    case noCubeFilesFound

    public var errorDescription: String? {
        switch self {
        case .unzipFailed(let detail):
            return "Failed to extract LUT archive: \(detail)"
        case .noCubeFilesFound:
            return "No valid 3D .cube LUT files were found in the selected source."
        }
    }
}

/// Imports official Fujifilm `.zip` LUT packs, directories, or individual `.cube` files
/// into `~/.config/koma/luts/` with validation and smart `33grid` vs `65grid` deduplication.
public enum LutImporter {
    public static var defaultUserLutsDirectory: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".config/koma/luts", isDirectory: true)
    }

    public static func importLUTs(
        from sources: [URL],
        into destinationDirectory: URL = defaultUserLutsDirectory,
        registry: LutRegistry? = nil
    ) throws -> LutImportResult {
        let fm = FileManager.default
        try fm.createDirectory(at: destinationDirectory, withIntermediateDirectories: true)

        var tempDirsToClean: [URL] = []
        defer {
            for dir in tempDirsToClean {
                try? fm.removeItem(at: dir)
            }
        }

        var candidateFiles: [URL] = []

        for rawURL in sources {
            let url = rawURL.standardizedFileURL
            var isDir: ObjCBool = false
            guard fm.fileExists(atPath: url.path, isDirectory: &isDir) else {
                continue
            }

            if isDir.boolValue {
                candidateFiles.append(contentsOf: collectCubeFiles(in: url))
            } else if url.pathExtension.lowercased() == "zip" {
                let tmpDir = fm.temporaryDirectory
                    .appendingPathComponent("koma-lut-unzip-\(UUID().uuidString)", isDirectory: true)
                try fm.createDirectory(at: tmpDir, withIntermediateDirectories: true)
                tempDirsToClean.append(tmpDir)
                try extractZip(url, to: tmpDir)
                candidateFiles.append(contentsOf: collectCubeFiles(in: tmpDir))
            } else if url.pathExtension.lowercased() == "cube" {
                candidateFiles.append(url)
            }
        }

        guard !candidateFiles.isEmpty else {
            throw LutImporterError.noCubeFilesFound
        }

        // Deduplicate duplicate 33grid & 65grid folders shipped together in official Fujifilm packs,
        // preferring 33-grid for fast upload & exact tetrahedral accuracy.
        struct CandidateMeta {
            let url: URL
            let dedupKey: String
            let size: Int
        }

        var grouped: [String: [CandidateMeta]] = [:]
        for fileURL in candidateFiles {
            let stem = fileURL.deletingPathExtension().lastPathComponent
            let (_, size) = LutRegistry.peekCubeHeader(at: fileURL)
            let key = deduplicationKey(forStem: stem)
            grouped[key, default: []].append(CandidateMeta(url: fileURL, dedupKey: key, size: size))
        }

        var selected: [URL] = []
        var skippedDuplicates = 0

        for key in grouped.keys.sorted() {
            guard let group = grouped[key], !group.isEmpty else { continue }
            let sorted = group.sorted { lhs, rhs in
                let lPref = (lhs.size == 33) ? 2 : (lhs.size > 0 ? 1 : 0)
                let rPref = (rhs.size == 33) ? 2 : (rhs.size > 0 ? 1 : 0)
                if lPref != rPref { return lPref > rPref }
                if lhs.size != rhs.size { return lhs.size < rhs.size }
                return lhs.url.lastPathComponent < rhs.url.lastPathComponent
            }
            selected.append(sorted[0].url)
            skippedDuplicates += max(0, sorted.count - 1)
        }

        var imported: [LutProfileInfo] = []
        var failed: [LutImportFailure] = []

        for srcURL in selected {
            do {
                let parsed = try CubeLUT.parse(contentsOf: srcURL)
                let destURL = destinationDirectory
                    .appendingPathComponent(srcURL.lastPathComponent)
                    .standardizedFileURL
                if fm.fileExists(atPath: destURL.path) {
                    try fm.removeItem(at: destURL)
                }
                try fm.copyItem(at: srcURL, to: destURL)

                let stem = destURL.deletingPathExtension().lastPathComponent
                let displayName = FujifilmLutNaming.displayName(
                    stem: stem,
                    headerTitle: parsed.title,
                    inputSpace: parsed.inputSpace
                )
                imported.append(
                    LutProfileInfo(
                        profileId: stem.lowercased(),
                        name: displayName,
                        url: destURL,
                        source: .user,
                        size: parsed.size,
                        inputSpace: parsed.inputSpace
                    )
                )
            } catch {
                failed.append(LutImportFailure(filename: srcURL.lastPathComponent, reason: error.localizedDescription))
            }
        }

        registry?.reload()

        return LutImportResult(
            imported: imported.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending },
            skippedDuplicates: skippedDuplicates,
            failed: failed,
            destinationDirectory: destinationDirectory
        )
    }

    private static func collectCubeFiles(in directory: URL) -> [URL] {
        let fm = FileManager.default
        guard let enumerator = fm.enumerator(
            at: directory,
            includingPropertiesForKeys: [.isRegularFileKey],
            options: [.skipsHiddenFiles]
        ) else {
            return []
        }

        var found: [URL] = []
        for case let fileURL as URL in enumerator {
            let pathComps = fileURL.pathComponents
            if pathComps.contains("__MACOSX") { continue }
            let name = fileURL.lastPathComponent
            if name.hasPrefix("._") { continue }
            if fileURL.pathExtension.lowercased() == "cube" {
                found.append(fileURL.standardizedFileURL)
            }
        }
        return found.sorted { $0.path < $1.path }
    }

    private static func extractZip(_ zipURL: URL, to destination: URL) throws {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/unzip")
        proc.arguments = ["-q", "-o", zipURL.path, "-d", destination.path]
        let stderrPipe = Pipe()
        proc.standardError = stderrPipe
        proc.standardOutput = Pipe()
        try proc.run()
        proc.waitUntilExit()
        guard proc.terminationStatus == 0 else {
            let errData = stderrPipe.fileHandleForReading.readDataToEndOfFile()
            let errText = String(decoding: errData, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
            throw LutImporterError.unzipFailed(errText.isEmpty ? "unzip exited with status \(proc.terminationStatus)" : errText)
        }
    }

    /// Strips grid-size tokens (`33grid`, `65grid`, `17grid`, `33x33x33`, etc.) so duplicate
    /// 33-grid and 65-grid files for the exact same look share one deduplication key.
    internal static func deduplicationKey(forStem stem: String) -> String {
        var s = stem.lowercased()
        let gridPatterns = [
            "_33grid", "-33grid", "33grid",
            "_65grid", "-65grid", "65grid",
            "_17grid", "-17grid", "17grid",
            "_33x33x33", "_65x65x65", "_17x17x17",
            "_33", "_65",
        ]
        for pat in gridPatterns {
            s = s.replacingOccurrences(of: pat, with: "")
        }
        return s.trimmingCharacters(in: CharacterSet(charactersIn: "_- "))
    }
}
