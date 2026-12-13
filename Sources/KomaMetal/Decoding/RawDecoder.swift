import CoreImage
import Foundation
import KomaCore
import Metal

/// A decoded image residing in a Metal texture in Extended Linear Display P3 (`rgba16Float`, top-left origin).
public struct DecodedTexture: @unchecked Sendable {
    /// Metal 2D texture in `.rgba16Float` pixel format, Extended Linear Display P3 color space,
    /// with standard Metal top-left `(0, 0)` origin (right-side-up).
    public let texture: MTLTexture
    /// Canonical resolved source image URL.
    public let sourceURL: URL
    /// Actual decoded texture width in pixels.
    public let width: Int
    /// Actual decoded texture height in pixels.
    public let height: Int
    /// Oriented full-resolution width of the source image in pixels.
    public let nativeWidth: Int
    /// Oriented full-resolution height of the source image in pixels.
    public let nativeHeight: Int
    /// `true` when decoded at a reduced proxy resolution rather than full native resolution.
    public let isProxy: Bool
    /// Whether lens correction was applied during RAW decoding.
    public let lensCorrectionApplied: Bool

    public init(
        texture: MTLTexture,
        sourceURL: URL,
        width: Int,
        height: Int,
        nativeWidth: Int,
        nativeHeight: Int,
        isProxy: Bool,
        lensCorrectionApplied: Bool
    ) {
        self.texture = texture
        self.sourceURL = sourceURL
        self.width = width
        self.height = height
        self.nativeWidth = nativeWidth
        self.nativeHeight = nativeHeight
        self.isProxy = isProxy
        self.lensCorrectionApplied = lensCorrectionApplied
    }
}

/// Protocol abstracting RAW and raster image decoding into Extended Linear Display P3 Metal textures.
public protocol RawDecoder: Sendable {
    /// Decode the photo at `url` into an `rgba16Float` Extended Linear Display P3 `MTLTexture`.
    ///
    /// - Parameters:
    ///   - url: Source photo file URL.
    ///   - maxLongEdge: Optional maximum long edge in pixels for fast proxy decoding. `nil` decodes at full resolution.
    ///   - lensCorrection: Whether to apply embedded lens distortion/CA correction profiles when supported (RAW).
    func decode(
        url: URL,
        maxLongEdge: Int?,
        lensCorrection: Bool
    ) throws -> DecodedTexture

    /// Fast extraction of an embedded JPEG preview from a RAW photo (e.g., Fujifilm `.RAF`) without demosaicing.
    func extractEmbeddedPreview(url: URL) -> Data?
}

public extension RawDecoder {
    func decode(
        url: URL,
        maxLongEdge: Int? = nil,
        lensCorrection: Bool = true
    ) throws -> DecodedTexture {
        try decode(url: url, maxLongEdge: maxLongEdge, lensCorrection: lensCorrection)
    }
}

/// Unified image decoder routing RAW files to `CIRAWDecoder` and raster files to `RasterDecoder`,
/// backed by an optional GPU-memory-aware `TextureLRUCache`.
public final class ImageDecoder: RawDecoder, @unchecked Sendable {
    public let device: MTLDevice
    public let commandQueue: MTLCommandQueue
    public let rawDecoder: CIRAWDecoder
    public let rasterDecoder: RasterDecoder
    public let cache: TextureLRUCache?

    /// Shared Core Image context configured for zero-copy Metal rendering in Extended Linear Display P3 (`RGBAh`).
    static func makeSharedCIContext(device: MTLDevice) -> CIContext {
        let linearP3 = CGColorSpace(name: CGColorSpace.extendedLinearDisplayP3)!
        return CIContext(
            mtlDevice: device,
            options: [
                .workingColorSpace: linearP3,
                .workingFormat: CIFormat.RGBAh,
                .cacheIntermediates: false,
            ]
        )
    }

    public init(
        device: MTLDevice,
        commandQueue: MTLCommandQueue? = nil,
        cache: TextureLRUCache? = TextureLRUCache()
    ) {
        let queue = commandQueue ?? device.makeCommandQueue()!
        self.device = device
        self.commandQueue = queue
        let sharedContext = Self.makeSharedCIContext(device: device)
        self.rawDecoder = CIRAWDecoder(
            device: device,
            commandQueue: queue,
            ciContext: sharedContext
        )
        self.rasterDecoder = RasterDecoder(
            device: device,
            commandQueue: queue,
            ciContext: sharedContext
        )
        self.cache = cache
    }

    public convenience init(
        cache: TextureLRUCache? = TextureLRUCache()
    ) throws {
        guard let resolvedDevice = MTLCreateSystemDefaultDevice() else {
            throw KomaMetalError.metalDeviceUnavailable
        }
        guard let queue = resolvedDevice.makeCommandQueue() else {
            throw KomaMetalError.commandQueueUnavailable
        }
        self.init(device: resolvedDevice, commandQueue: queue, cache: cache)
    }

    public func decode(
        url: URL,
        maxLongEdge: Int? = nil,
        lensCorrection: Bool = true
    ) throws -> DecodedTexture {
        let resolvedURL = url.standardizedFileURL.resolvingSymlinksInPath()
        guard FileManager.default.fileExists(atPath: resolvedURL.path) else {
            throw KomaMetalError.decodingFailed("Image file not found: \(resolvedURL.path)")
        }
        guard KomaImageFormat.isSupportedImage(resolvedURL) else {
            throw KomaMetalError.decodingFailed(
                "Unsupported image format '\(resolvedURL.pathExtension)' for \(resolvedURL.lastPathComponent)"
            )
        }

        let isRaw = KomaImageFormat.isRawFile(resolvedURL)
        let effectiveLensCorrection = isRaw ? lensCorrection : false

        let cacheKey: TextureCacheKey?
        if let cache {
            let key = try TextureLRUCache.makeKey(
                url: resolvedURL,
                maxLongEdge: maxLongEdge,
                lensCorrection: effectiveLensCorrection
            )
            if let hit = cache.get(key) {
                return hit
            }
            cacheKey = key
        } else {
            cacheKey = nil
        }

        let decoded: DecodedTexture
        if isRaw {
            decoded = try rawDecoder.decode(
                url: resolvedURL,
                maxLongEdge: maxLongEdge,
                lensCorrection: lensCorrection
            )
        } else {
            decoded = try rasterDecoder.decode(
                url: resolvedURL,
                maxLongEdge: maxLongEdge,
                lensCorrection: false
            )
        }

        if let cache, let cacheKey {
            cache.set(decoded, for: cacheKey)
        }
        return decoded
    }

    public func extractEmbeddedPreview(url: URL) -> Data? {
        let resolvedURL = url.standardizedFileURL.resolvingSymlinksInPath()
        if KomaImageFormat.isRawFile(resolvedURL) {
            return rawDecoder.extractEmbeddedPreview(url: resolvedURL)
        }
        return rasterDecoder.extractEmbeddedPreview(url: resolvedURL)
    }
}
