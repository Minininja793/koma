import CryptoKit
import Darwin
import Foundation

public final class LRUCache<Key: Hashable & Sendable, Value: Sendable>: @unchecked Sendable {
    public let maxItems: Int

    private let lock = NSLock()
    private var storage: [Key: Value] = [:]
    private var order: [Key] = []

    public init(maxItems: Int = 5) {
        self.maxItems = max(1, maxItems)
    }

    public var count: Int {
        lock.withLock { storage.count }
    }

    public var isEmpty: Bool {
        lock.withLock { storage.isEmpty }
    }

    public func get(_ key: Key) -> Value? {
        lock.withLock {
            guard let value = storage[key] else {
                return nil
            }
            touchLocked(key)
            return value
        }
    }

    public func put(_ key: Key, value: Value) {
        lock.withLock {
            storage[key] = value
            touchLocked(key)
            while order.count > maxItems {
                let oldest = order.removeFirst()
                storage.removeValue(forKey: oldest)
            }
        }
    }

    @discardableResult
    public func remove(_ key: Key) -> Value? {
        lock.withLock {
            guard let removed = storage.removeValue(forKey: key) else {
                return nil
            }
            order.removeAll { $0 == key }
            return removed
        }
    }

    public func clear() {
        lock.withLock {
            storage.removeAll()
            order.removeAll()
        }
    }

    private func touchLocked(_ key: Key) {
        if let existingIndex = order.firstIndex(of: key) {
            order.remove(at: existingIndex)
        }
        order.append(key)
    }
}

public enum ThumbnailCacheError: Error, LocalizedError, Sendable {
    case statFailed(path: String, errno: Int32)

    public var errorDescription: String? {
        switch self {
        case let .statFailed(path, code):
            let message = String(cString: strerror(code))
            return "stat failed for \(path): \(message) (errno \(code))"
        }
    }
}

public struct ThumbnailCache: Sendable {
    public let cacheDirectory: URL

    public init(cacheDirectory: URL? = nil) {
        if let cacheDirectory {
            self.cacheDirectory = cacheDirectory.standardizedFileURL
        } else {
            self.cacheDirectory = FileManager.default.homeDirectoryForCurrentUser
                .appendingPathComponent("Library/Caches/koma/thumbnails", isDirectory: true)
                .standardizedFileURL
        }
    }

    public func thumbnailURL(
        for photoURL: URL,
        longEdge: Int = 512,
        recipeHash: String? = nil
    ) throws -> URL {
        let resolved = photoURL.standardizedFileURL.resolvingSymlinksInPath()
        var st = Darwin.stat()
        if Darwin.lstat(resolved.path, &st) != 0 {
            throw ThumbnailCacheError.statFailed(path: resolved.path, errno: Darwin.errno)
        }

        let mtimeNs = Int64(st.st_mtimespec.tv_sec) &* 1_000_000_000 &+ Int64(st.st_mtimespec.tv_nsec)
        let fileSize = Int64(st.st_size)
        let hashComponent = (recipeHash?.isEmpty == false) ? recipeHash! : "neutral"
        let key = "\(resolved.path)|\(mtimeNs)|\(fileSize)|\(longEdge)|\(hashComponent)"
        let digest = SHA256.hash(data: Data(key.utf8))
            .map { String(format: "%02x", $0) }
            .joined()
        return cacheDirectory.appendingPathComponent("\(digest).jpg", isDirectory: false)
    }

    public func get(
        for photoURL: URL,
        longEdge: Int = 512,
        recipeHash: String? = nil
    ) -> URL? {
        guard let url = try? thumbnailURL(for: photoURL, longEdge: longEdge, recipeHash: recipeHash) else {
            return nil
        }
        return FileManager.default.fileExists(atPath: url.path) ? url : nil
    }

    public func getData(
        for photoURL: URL,
        longEdge: Int = 512,
        recipeHash: String? = nil
    ) -> Data? {
        guard let url = get(for: photoURL, longEdge: longEdge, recipeHash: recipeHash) else {
            return nil
        }
        return try? Data(contentsOf: url)
    }

    @discardableResult
    public func put(
        _ jpegData: Data,
        for photoURL: URL,
        longEdge: Int = 512,
        recipeHash: String? = nil
    ) throws -> URL {
        let url = try thumbnailURL(for: photoURL, longEdge: longEdge, recipeHash: recipeHash)
        try AtomicIO.writeData(jpegData, to: url)
        return url
    }

    public func fastThumbnailData(for photoURL: URL) -> Data? {
        guard photoURL.pathExtension.lowercased() == "raf" else {
            return nil
        }
        return FujiExifReader.extractRAFEmbeddedJPEG(from: photoURL)
    }
}
