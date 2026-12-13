import CoreImage
import Foundation
import ImageIO
import KomaCore
import Metal
import UniformTypeIdentifiers

/// Native Apple Silicon RAW decoder powered by `CIRAWFilter`, rendering directly into an
/// `rgba16Float` Extended Linear Display P3 `MTLTexture` with zero CPU pixel copy.
public final class CIRAWDecoder: RawDecoder, @unchecked Sendable {
    public let device: MTLDevice
    public let commandQueue: MTLCommandQueue
    private let ciContext: CIContext
    private let linearP3ColorSpace: CGColorSpace

    public init(
        device: MTLDevice,
        commandQueue: MTLCommandQueue? = nil,
        ciContext: CIContext? = nil
    ) {
        let queue = commandQueue ?? device.makeCommandQueue()!
        self.device = device
        self.commandQueue = queue
        self.linearP3ColorSpace = CGColorSpace(name: CGColorSpace.extendedLinearDisplayP3)!
        self.ciContext = ciContext ?? ImageDecoder.makeSharedCIContext(device: device)
    }

    public convenience init() throws {
        guard let resolvedDevice = MTLCreateSystemDefaultDevice() else {
            throw KomaMetalError.metalDeviceUnavailable
        }
        guard let queue = resolvedDevice.makeCommandQueue() else {
            throw KomaMetalError.commandQueueUnavailable
        }
        self.init(device: resolvedDevice, commandQueue: queue, ciContext: nil)
    }

    public func decode(
        url: URL,
        maxLongEdge: Int? = nil,
        lensCorrection: Bool = true
    ) throws -> DecodedTexture {
        let resolvedURL = url.standardizedFileURL.resolvingSymlinksInPath()
        guard FileManager.default.fileExists(atPath: resolvedURL.path) else {
            throw KomaMetalError.decodingFailed("RAW file not found: \(resolvedURL.path)")
        }
        if let maxEdge = maxLongEdge, maxEdge <= 0 {
            throw KomaMetalError.decodingFailed("maxLongEdge must be positive, got \(maxEdge)")
        }

        guard let rawFilter = CIRAWFilter(imageURL: resolvedURL) else {
            throw KomaMetalError.decodingFailed(
                "CIRAWFilter could not open RAW file: \(resolvedURL.lastPathComponent)"
            )
        }

        // Neutral linear RAW development: disable Apple's automatic tone boost, contrast,
        // sharpening, and gamut clipping so Koma's deterministic Metal pipeline controls all grading.
        rawFilter.boostAmount = 0.0
        rawFilter.boostShadowAmount = 0.0
        rawFilter.contrastAmount = 0.0
        rawFilter.sharpnessAmount = 0.0
        rawFilter.isGamutMappingEnabled = false

        let lensApplied: Bool
        if rawFilter.isLensCorrectionSupported {
            rawFilter.isLensCorrectionEnabled = lensCorrection
            lensApplied = lensCorrection
        } else {
            lensApplied = false
        }

        // CIRAWFilter.nativeSize reports raw sensor dimensions prior to EXIF rotation,
        // whereas CIRAWFilter.outputImage already applies orientation.
        let sensorWidth = max(1, Int(rawFilter.nativeSize.width.rounded()))
        let sensorHeight = max(1, Int(rawFilter.nativeSize.height.rounded()))
        let swapsAxes = Self.orientationSwapsAxes(rawFilter.orientation)
        let nativeWidth = swapsAxes ? sensorHeight : sensorWidth
        let nativeHeight = swapsAxes ? sensorWidth : sensorHeight
        let nativeLongEdge = max(nativeWidth, nativeHeight)

        let isProxy: Bool
        if let maxEdge = maxLongEdge, nativeLongEdge > maxEdge {
            let requestedScale = Float(maxEdge) / Float(nativeLongEdge)
            // CIRAWFilter.scaleFactor accepts values in [0.05, 1.0].
            let clampedScale = max(0.05, min(1.0, requestedScale))
            rawFilter.scaleFactor = clampedScale
            rawFilter.isDraftModeEnabled = (clampedScale <= 0.5)
            isProxy = true
        } else {
            rawFilter.scaleFactor = 1.0
            rawFilter.isDraftModeEnabled = false
            isProxy = false
        }

        guard var outputImage = rawFilter.outputImage else {
            throw KomaMetalError.decodingFailed(
                "CIRAWFilter produced nil outputImage for \(resolvedURL.lastPathComponent)"
            )
        }

        // If requested maxLongEdge was smaller than CIRAWFilter's minimum scaleFactor (5%),
        // finish downscaling cleanly with Lanczos.
        if let maxEdge = maxLongEdge {
            let currentExtent = outputImage.extent.integral
            let currentLong = max(currentExtent.width, currentExtent.height)
            if currentLong > CGFloat(maxEdge) + 1.0 {
                let extraScale = Double(maxEdge) / Double(currentLong)
                outputImage = Self.scaleCIImage(outputImage, scale: extraScale)
            }
        }

        let extent = outputImage.extent.integral
        let width = Int(extent.width)
        let height = Int(extent.height)
        guard width > 0, height > 0 else {
            throw KomaMetalError.decodingFailed(
                "CIRAWFilter produced invalid output dimensions \(width)x\(height) for \(resolvedURL.lastPathComponent)"
            )
        }

        if extent.origin.x != 0 || extent.origin.y != 0 {
            outputImage = outputImage.transformed(
                by: CGAffineTransform(translationX: -extent.origin.x, y: -extent.origin.y)
            )
        }

        let texture = try renderToLinearP3Texture(image: outputImage, width: width, height: height)

        return DecodedTexture(
            texture: texture,
            sourceURL: resolvedURL,
            width: width,
            height: height,
            nativeWidth: nativeWidth,
            nativeHeight: nativeHeight,
            isProxy: isProxy,
            lensCorrectionApplied: lensApplied
        )
    }

    public func extractEmbeddedPreview(url: URL) -> Data? {
        let resolvedURL = url.standardizedFileURL.resolvingSymlinksInPath()
        let ext = KomaImageFormat.normalizedExtension(of: resolvedURL)

        // Fast zero-demosaic path for Fujifilm .RAF using KomaCore.FujiExifReader.
        if ext == ".raf", let rafJPEG = FujiExifReader.extractRAFEmbeddedJPEG(from: resolvedURL) {
            return rafJPEG
        }

        // Fallback for non-RAF RAW formats (DNG, ARW, CR2, NEF, etc.): extract embedded thumbnail via ImageIO.
        guard let source = CGImageSourceCreateWithURL(resolvedURL as CFURL, nil) else {
            return nil
        }
        let thumbOptions: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageIfAbsent: false,
            kCGImageSourceCreateThumbnailWithTransform: true,
        ]
        guard let cgThumb = CGImageSourceCreateThumbnailAtIndex(source, 0, thumbOptions as CFDictionary) else {
            return nil
        }
        let data = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(
            data,
            UTType.jpeg.identifier as CFString,
            1,
            nil
        ) else {
            return nil
        }
        let props: [CFString: Any] = [kCGImageDestinationLossyCompressionQuality: 0.9]
        CGImageDestinationAddImage(destination, cgThumb, props as CFDictionary)
        guard CGImageDestinationFinalize(destination) else {
            return nil
        }
        return data as Data
    }

    // MARK: - Private Helpers

    private func renderToLinearP3Texture(
        image: CIImage,
        width: Int,
        height: Int
    ) throws -> MTLTexture {
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .rgba16Float,
            width: width,
            height: height,
            mipmapped: false
        )
        descriptor.usage = [.shaderRead, .shaderWrite]
        descriptor.storageMode = .shared

        guard let texture = device.makeTexture(descriptor: descriptor) else {
            throw KomaMetalError.textureCreationFailed(
                width: width,
                height: height,
                format: "rgba16Float"
            )
        }

        guard let commandBuffer = commandQueue.makeCommandBuffer() else {
            throw KomaMetalError.commandBufferFailed("Failed to create Metal command buffer for CIRAWDecoder.")
        }

        // Core Image uses bottom-left origin; Metal textures use top-left origin.
        // Setting `isFlipped = true` tells Core Image the destination texture is top-left oriented,
        // ensuring row 0 in the MTLTexture is the top of the photograph.
        let destination = CIRenderDestination(mtlTexture: texture, commandBuffer: commandBuffer)
        destination.colorSpace = linearP3ColorSpace
        destination.isFlipped = true
        destination.alphaMode = .unpremultiplied

        do {
            _ = try ciContext.startTask(toRender: image, to: destination)
        } catch {
            throw KomaMetalError.decodingFailed("Core Image render failed: \(error.localizedDescription)")
        }

        commandBuffer.commit()
        commandBuffer.waitUntilCompleted()

        if let error = commandBuffer.error {
            throw KomaMetalError.commandBufferFailed("CIRAWDecoder GPU execution failed: \(error.localizedDescription)")
        }

        return texture
    }

    private static func orientationSwapsAxes(_ orientation: CGImagePropertyOrientation) -> Bool {
        switch orientation {
        case .leftMirrored, .right, .rightMirrored, .left:
            return true
        default:
            return false
        }
    }

    private static func scaleCIImage(_ image: CIImage, scale: Double) -> CIImage {
        if let filter = CIFilter(name: "CILanczosScaleTransform") {
            filter.setValue(image, forKey: kCIInputImageKey)
            filter.setValue(scale, forKey: kCIInputScaleKey)
            filter.setValue(1.0, forKey: kCIInputAspectRatioKey)
            if let scaled = filter.outputImage {
                return scaled
            }
        }
        return image.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
    }
}
