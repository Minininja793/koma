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

    public init(
        profileId: String,
        name: String,
        url: URL,
        source: LutSource,
        size: Int
    ) {
        self.profileId = profileId
        self.name = name
        self.url = url
        self.source = source
        self.size = size
    }

    private enum CodingKeys: String, CodingKey {
        case profileId = "profile_id"
        case name
        case url
        case source
        case size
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
        // 1. Check packaged `.app` bundle resources (`Contents/Resources/luts/`)
        if let bundleCandidate = Bundle.main.resourceURL?.appendingPathComponent("luts", isDirectory: true),
           isDirectory(bundleCandidate)
        {
            return bundleCandidate.standardizedFileURL
        }

        // 2. Check sibling `../Resources/luts` relative to executable (for `Contents/Helpers/koma-mcp` & `koma-cli`)
        if let execURL = Bundle.main.executableURL?.standardizedFileURL.resolvingSymlinksInPath() {
            let contentsDir = execURL.deletingLastPathComponent().deletingLastPathComponent()
            let helperSibling = contentsDir.appendingPathComponent("Resources/luts", isDirectory: true)
            if isDirectory(helperSibling) {
                return helperSibling.standardizedFileURL
            }
        }

        // 3. Walk up from Sources/KomaCore/LUT/LutRegistry.swift -> project root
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

        // 4. Check current working directory
        let cwdCandidate = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
            .appendingPathComponent("assets/luts", isDirectory: true)
        if isDirectory(cwdCandidate) {
            return cwdCandidate.standardizedFileURL
        }

        return nil
    }

    /// Return all discovered LUT profiles sorted by `profileId`.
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

    /// Load and cache a `.cube` LUT by `profileId` (case-insensitive) or direct `.cube` file path.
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

        let profiles = listProfiles()
        if let match = profiles.first(where: { $0.profileId == key }) {
            let parsed = try CubeLUT.parse(contentsOf: match.url, id: match.profileId)
            lock.lock()
            cache[key] = parsed
            lock.unlock()
            return parsed
        }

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

            let userLuts = FileManager.default.homeDirectoryForCurrentUser
                .appendingPathComponent(".config/koma/luts", isDirectory: true)
            appendIfUnique(.user, userLuts)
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
                .filter { $0.pathExtension.lowercased() == "cube" }
                .sorted { $0.lastPathComponent.localizedCaseInsensitiveCompare($1.lastPathComponent) == .orderedAscending }

            for cubeURL in cubeFiles {
                let stem = cubeURL.deletingPathExtension().lastPathComponent
                let profileId = stem.lowercased()
                let (title, size) = Self.peekCubeHeader(at: cubeURL, fallbackStem: stem)
                found[profileId] = LutProfileInfo(
                    profileId: profileId,
                    name: title,
                    url: cubeURL.standardizedFileURL,
                    source: source,
                    size: size
                )
            }
        }

        return found.values.sorted { $0.profileId < $1.profileId }
    }

    private static func isDirectory(_ url: URL) -> Bool {
        var isDir: ObjCBool = false
        return FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir) && isDir.boolValue
    }

    /// Read only the header bytes of a `.cube` file to extract `TITLE` and `LUT_3D_SIZE` quickly.
    private static func peekCubeHeader(at url: URL, fallbackStem: String) -> (title: String, size: Int) {
        var title = fallbackStem
            .replacingOccurrences(of: "_", with: " ")
            .capitalized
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
