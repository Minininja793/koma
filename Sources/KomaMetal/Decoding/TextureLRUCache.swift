import Foundation
import Metal

/// Cache key uniquely identifying a decoded GPU texture by canonical file identity,
/// modification time, byte size, requested proxy resolution, and lens correction flag.
public struct TextureCacheKey: Hashable, Sendable {
    public let url: URL
    public let mtime: TimeInterval
    public let fileSize: UInt64
    public let maxLongEdge: Int?
    public let lensCorrection: Bool

    public init(
        url: URL,
        mtime: TimeInterval,
        fileSize: UInt64,
        maxLongEdge: Int?,
        lensCorrection: Bool
    ) {
        self.url = url.standardizedFileURL.resolvingSymlinksInPath()
        self.mtime = mtime
        self.fileSize = fileSize
        self.maxLongEdge = maxLongEdge
        self.lensCorrection = lensCorrection
    }
}

/// Thread-safe, GPU-memory-aware LRU cache for decoded Metal source textures.
public final class TextureLRUCache: @unchecked Sendable {
    public static let defaultMaxEntries: Int = 6
    public static let defaultMaxMemoryBytes: Int = 512 * 1024 * 1024 // 512 MB

    private struct Entry {
        let value: DecodedTexture
        let byteSize: Int
    }

    public let maxEntries: Int
    public let maxMemoryBytes: Int

    private let lock = NSLock()
    private var storage: [TextureCacheKey: Entry] = [:]
    /// Keys ordered from least-recently-used (index 0) to most-recently-used (last index).
    private var lruOrder: [TextureCacheKey] = []
    private var totalBytes: Int = 0

    public init(
        maxEntries: Int = TextureLRUCache.defaultMaxEntries,
        maxMemoryBytes: Int = TextureLRUCache.defaultMaxMemoryBytes
    ) {
        self.maxEntries = max(0, maxEntries)
        self.maxMemoryBytes = max(0, maxMemoryBytes)
    }

    /// Build a `TextureCacheKey` by reading file modification time and size from disk.
    public static func makeKey(
        url: URL,
        maxLongEdge: Int?,
        lensCorrection: Bool
    ) throws -> TextureCacheKey {
        let resolvedURL = url.standardizedFileURL.resolvingSymlinksInPath()
        let attributes: [FileAttributeKey: Any]
        do {
            attributes = try FileManager.default.attributesOfItem(atPath: resolvedURL.path)
        } catch {
            throw KomaMetalError.decodingFailed(
                "Unable to stat image file \(resolvedURL.path): \(error.localizedDescription)"
            )
        }

        let mtime = (attributes[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0.0
        let fileSize = (attributes[.size] as? NSNumber)?.uint64Value ?? 0
        return TextureCacheKey(
            url: resolvedURL,
            mtime: mtime,
            fileSize: fileSize,
            maxLongEdge: maxLongEdge,
            lensCorrection: lensCorrection
        )
    }

    /// Retrieve a cached texture and mark it as most-recently-used.
    public func get(_ key: TextureCacheKey) -> DecodedTexture? {
        lock.lock()
        defer { lock.unlock() }

        guard let entry = storage[key] else {
            return nil
        }
        promoteLocked(key)
        return entry.value
    }

    /// Insert or update a decoded texture, evicting least-recently-used entries if entry count
    /// or GPU memory budget is exceeded.
    public func set(_ value: DecodedTexture, for key: TextureCacheKey) {
        lock.lock()
        defer { lock.unlock() }

        guard maxEntries > 0, maxMemoryBytes > 0 else {
            return
        }

        let estimatedBytes = Self.estimateTextureBytes(value.texture)

        if let existing = storage[key] {
            totalBytes -= existing.byteSize
            storage[key] = Entry(value: value, byteSize: estimatedBytes)
            totalBytes += estimatedBytes
            promoteLocked(key)
        } else {
            storage[key] = Entry(value: value, byteSize: estimatedBytes)
            lruOrder.append(key)
            totalBytes += estimatedBytes
        }

        evictIfNeededLocked()
    }

    /// Remove a specific entry from the cache.
    public func remove(_ key: TextureCacheKey) {
        lock.lock()
        defer { lock.unlock() }

        if let removed = storage.removeValue(forKey: key) {
            totalBytes -= removed.byteSize
            if let idx = lruOrder.firstIndex(of: key) {
                lruOrder.remove(at: idx)
            }
        }
    }

    /// Remove all cached textures and release their GPU memory.
    public func removeAll() {
        lock.lock()
        defer { lock.unlock() }

        storage.removeAll(keepingCapacity: false)
        lruOrder.removeAll(keepingCapacity: false)
        totalBytes = 0
    }

    /// Current number of cached textures.
    public var count: Int {
        lock.lock()
        defer { lock.unlock() }
        return storage.count
    }

    /// Estimated GPU memory currently occupied by cached textures in bytes.
    public var currentMemoryBytes: Int {
        lock.lock()
        defer { lock.unlock() }
        return totalBytes
    }

    // MARK: - Private Helpers

    private func promoteLocked(_ key: TextureCacheKey) {
        if let idx = lruOrder.firstIndex(of: key) {
            if idx != lruOrder.count - 1 {
                lruOrder.remove(at: idx)
                lruOrder.append(key)
            }
        } else {
            lruOrder.append(key)
        }
    }

    private func evictIfNeededLocked() {
        // Keep at least the newly inserted MRU entry so a single large full-res texture can still be cached
        // if it is smaller than or equal to maxMemoryBytes, or evict older entries first.
        while (storage.count > maxEntries || totalBytes > maxMemoryBytes) && lruOrder.count > 1 {
            let oldestKey = lruOrder.removeFirst()
            if let removed = storage.removeValue(forKey: oldestKey) {
                totalBytes -= removed.byteSize
            }
        }
        // If even the single remaining entry exceeds maxMemoryBytes, drop it to strictly respect budget.
        if totalBytes > maxMemoryBytes, let onlyKey = lruOrder.first {
            lruOrder.removeFirst()
            if let removed = storage.removeValue(forKey: onlyKey) {
                totalBytes -= removed.byteSize
            }
        }
    }

    private static func estimateTextureBytes(_ texture: MTLTexture) -> Int {
        let allocated = texture.allocatedSize
        if allocated > 0 {
            return allocated
        }
        let bytesPerPixel: Int
        switch texture.pixelFormat {
        case .rgba32Float:
            bytesPerPixel = 16
        case .rgba16Float, .rgba16Unorm, .rgba16Snorm, .rgba16Uint, .rgba16Sint:
            bytesPerPixel = 8
        case .rgba8Unorm, .rgba8Unorm_srgb, .bgra8Unorm, .bgra8Unorm_srgb, .r32Float:
            bytesPerPixel = 4
        default:
            bytesPerPixel = 8
        }
        return texture.width * texture.height * bytesPerPixel
    }
}
