import AppKit
import CoreGraphics
import Foundation
import ImageIO
import KomaCore
import KomaMetal
import UniformTypeIdentifiers

/// Read-only `MTLTexture` carrier for passing immutable decoded textures across Swift 6 actor boundaries.
struct SendableTextureBox: @unchecked Sendable {
    let texture: MTLTexture
}

/// Actor-isolated thumbnail decoder/renderer for smooth virtualized Grid & Filmstrip scrolling.
///
/// Strategy:
/// - Unedited `.RAF` files: instant (~2 ms) embedded JPEG preview via `FujiExifReader.extractRAFEmbeddedJPEG`
///   downsampled by `CGImageSourceCreateThumbnailAtIndex` — zero RAW demosaicing.
/// - Unedited raster files (JPEG/PNG/TIFF/HEIC): fast `ImageIO` thumbnail generation.
/// - Edited files (non-neutral `EditRecipe`): checks disk `ThumbnailCache` keyed by `(path, mtime, size, longEdge, recipeHash)`;
///   on miss, renders via `MetalRenderEngine` and caches the Display P3 JPEG to `~/Library/Caches/koma/thumbnails/`.
actor ThumbnailLoader {
    private let cache: ThumbnailCache
    private let sidecarStore: SidecarStore
    private let engine: MetalRenderEngine?
    private let decoder: ImageDecoder?

    private var memoryCache: [String: NSImage] = [:]
    private var lruKeys: [String] = []
    private let maxMemoryEntries = 240
    private var inFlight: [String: Task<NSImage?, Never>] = [:]

    init(
        cache: ThumbnailCache = ThumbnailCache(),
        sidecarStore: SidecarStore = SidecarStore(),
        engine: MetalRenderEngine?,
        decoder: ImageDecoder?
    ) {
        self.cache = cache
        self.sidecarStore = sidecarStore
        self.engine = engine
        self.decoder = decoder
    }

    /// Invalidate cached memory thumbnails for a given photo path (e.g., after an edit commits).
    func invalidate(photoPath: String) {
        let prefix = "\(photoPath)|"
        let keysToRemove = memoryCache.keys.filter { $0.hasPrefix(prefix) }
        for k in keysToRemove {
            memoryCache.removeValue(forKey: k)
            lruKeys.removeAll { $0 == k }
        }
    }

    func clearMemoryCache() {
        memoryCache.removeAll()
        lruKeys.removeAll()
    }

    /// Load or generate a thumbnail `NSImage` for `entry`.
    func thumbnail(for entry: PhotoEntry, longEdge: Int = 420) async -> NSImage? {
        let photoURL = URL(fileURLWithPath: entry.path)
        let recipe: EditRecipe?
        let recipeHash: String
        if entry.isEdited, let sc = try? sidecarStore.loadSidecar(for: photoURL), !sc.activeRecipe.isNeutral {
            recipe = sc.activeRecipe
            recipeHash = sc.activeRecipe.canonicalHash()
        } else {
            recipe = nil
            recipeHash = "neutral"
        }

        let memKey = "\(entry.path)|\(longEdge)|\(recipeHash)"
        if let hit = memoryCache[memKey] {
            promote(memKey)
            return hit
        }

        if let existingTask = inFlight[memKey] {
            return await existingTask.value
        }

        let capturedCache = cache
        let capturedEngine = engine
        let capturedDecoder = decoder

        let task = Task.detached(priority: .utility) { () -> NSImage? in
            if let recipe {
                // Check disk cache first for edited photos
                if let cachedData = capturedCache.getData(
                    for: photoURL,
                    longEdge: longEdge,
                    recipeHash: recipeHash
                ),
                   let img = Self.nsImage(fromEncodedData: cachedData, maxPixelSize: longEdge)
                {
                    return img
                }

                // Render edited thumbnail on Metal GPU
                if let engine = capturedEngine, let decoder = capturedDecoder {
                    if let decoded = try? decoder.decode(url: photoURL, maxLongEdge: longEdge, lensCorrection: true),
                       let rendered = try? engine.render(
                           sourceTexture: decoded.texture,
                           recipe: recipe,
                           options: RenderOptions(
                               outputColorSpace: .displayP3,
                               pixelFormat: .rgba8Unorm,
                               applyHighlightRolloff: true,
                               computeHistogram: false,
                               maxLongEdge: longEdge
                           )
                       ),
                       let cgImage = try? rendered.makeCGImage()
                    {
                        if let jpegData = Self.encodeJPEG(cgImage: cgImage, quality: 0.85) {
                            _ = try? capturedCache.put(
                                jpegData,
                                for: photoURL,
                                longEdge: longEdge,
                                recipeHash: recipeHash
                            )
                        }
                        return NSImage(cgImage: cgImage, size: NSSize(width: cgImage.width, height: cgImage.height))
                    }
                }
            }

            // Fast path for unedited photos: check embedded RAF preview first
            if let rafData = capturedCache.fastThumbnailData(for: photoURL),
               let img = Self.nsImage(fromEncodedData: rafData, maxPixelSize: longEdge)
            {
                return img
            }

            // Standard ImageIO thumbnail for rasters and non-RAF RAWs
            if let img = Self.nsImage(fromFileURL: photoURL, maxPixelSize: longEdge) {
                return img
            }

            return nil
        }

        inFlight[memKey] = task
        let result = await task.value
        inFlight.removeValue(forKey: memKey)

        if let result {
            store(result, for: memKey)
        }
        return result
    }

    /// Generate small live film-simulation preview thumbnails for the active photo's Film Look strip.
    /// Runs on `ThumbnailLoader`'s background actor executor (off `@MainActor`).
    func generateFilmSimPreviews(
        sourceTextureBox: SendableTextureBox,
        profiles: [LutProfileInfo],
        maxLongEdge: Int = 144
    ) -> [String: NSImage] {
        guard let engine else { return [:] }
        let sourceTexture = sourceTextureBox.texture
        var results: [String: NSImage] = [:]
        let options = RenderOptions(
            outputColorSpace: .displayP3,
            pixelFormat: .rgba8Unorm,
            applyHighlightRolloff: true,
            computeHistogram: false,
            maxLongEdge: maxLongEdge
        )

        // Neutral preview
        if let rendered = try? engine.render(sourceTexture: sourceTexture, recipe: EditRecipe(), options: options),
           let cgImage = try? rendered.makeCGImage()
        {
            results["__none__"] = NSImage(
                cgImage: cgImage,
                size: NSSize(width: cgImage.width, height: cgImage.height)
            )
        }

        for profile in profiles {
            var recipe = EditRecipe()
            recipe.filmSim.profileId = profile.profileId
            recipe.filmSim.strength = 1.0
            if let rendered = try? engine.render(sourceTexture: sourceTexture, recipe: recipe, options: options),
               let cgImage = try? rendered.makeCGImage()
            {
                results[profile.profileId] = NSImage(
                    cgImage: cgImage,
                    size: NSSize(width: cgImage.width, height: cgImage.height)
                )
            }
        }
        return results
    }

    // MARK: - Private Cache Helpers

    private func promote(_ key: String) {
        if let idx = lruKeys.firstIndex(of: key) {
            lruKeys.remove(at: idx)
        }
        lruKeys.append(key)
    }

    private func store(_ image: NSImage, for key: String) {
        memoryCache[key] = image
        promote(key)
        while lruKeys.count > maxMemoryEntries {
            let oldest = lruKeys.removeFirst()
            memoryCache.removeValue(forKey: oldest)
        }
    }

    // MARK: - ImageIO Helpers

    private static func nsImage(fromEncodedData data: Data, maxPixelSize: Int) -> NSImage? {
        guard let src = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
        return thumbnailImage(from: src, maxPixelSize: maxPixelSize)
    }

    private static func nsImage(fromFileURL url: URL, maxPixelSize: Int) -> NSImage? {
        guard let src = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
        return thumbnailImage(from: src, maxPixelSize: maxPixelSize)
    }

    private static func thumbnailImage(from source: CGImageSource, maxPixelSize: Int) -> NSImage? {
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixelSize,
            kCGImageSourceShouldCacheImmediately: true,
        ]
        guard let cgImage = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else {
            return nil
        }
        return NSImage(cgImage: cgImage, size: NSSize(width: cgImage.width, height: cgImage.height))
    }

    private static func encodeJPEG(cgImage: CGImage, quality: Double) -> Data? {
        let data = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(
            data,
            UTType.jpeg.identifier as CFString,
            1,
            nil
        ) else {
            return nil
        }
        let props: [CFString: Any] = [
            kCGImageDestinationLossyCompressionQuality: quality,
        ]
        CGImageDestinationAddImage(dest, cgImage, props as CFDictionary)
        guard CGImageDestinationFinalize(dest) else { return nil }
        return data as Data
    }
}
