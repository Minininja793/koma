import CoreImage
import Foundation
import ImageIO
import KomaCore
import Metal
import UniformTypeIdentifiers

/// Decoder for standard raster image formats (JPEG, PNG, 8/16-bit TIFF, HEIC/HEIF)
/// into `rgba16Float` Extended Linear Display P3 Metal textures with top-left orientation.
public final class RasterDecoder: RawDecoder, @unchecked Sendable {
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
        lensCorrection: Bool = false
    ) throws -> DecodedTexture {
        let resolvedURL = url.standardizedFileURL.resolvingSymlinksInPath()
        guard FileManager.default.fileExists(atPath: resolvedURL.path) else {
            throw KomaMetalError.decodingFailed("Raster image file not found: \(resolvedURL.path)")
        }
        if let maxEdge = maxLongEdge, maxEdge <= 0 {
            throw KomaMetalError.decodingFailed("maxLongEdge must be positive, got \(maxEdge)")
        }

        // Load with EXIF orientation automatically applied and embedded ICC color profile respected.
        // Core Image converts from the source profile (sRGB, Display P3, Adobe RGB, etc.) into
        // our CIContext's Extended Linear Display P3 working color space.
        guard var image = CIImage(
            contentsOf: resolvedURL,
            options: [.applyOrientationProperty: true]
        ) else {
            throw KomaMetalError.decodingFailed(
                "Unable to decode raster image: \(resolvedURL.lastPathComponent)"
            )
        }

        let nativeExtent = image.extent.integral
        let nativeWidth = Int(nativeExtent.width)
        let nativeHeight = Int(nativeExtent.height)
        guard nativeWidth > 0, nativeHeight > 0 else {
            throw KomaMetalError.decodingFailed(
                "Invalid raster image dimensions \(nativeWidth)x\(nativeHeight) for \(resolvedURL.lastPathComponent)"
            )
        }

        if nativeExtent.origin.x != 0 || nativeExtent.origin.y != 0 {
            image = image.transformed(
                by: CGAffineTransform(translationX: -nativeExtent.origin.x, y: -nativeExtent.origin.y)
            )
        }

        let nativeLongEdge = max(nativeWidth, nativeHeight)
        let targetWidth: Int
        let targetHeight: Int
        let isProxy: Bool

        if let maxEdge = maxLongEdge, nativeLongEdge > maxEdge {
            let scale = Double(maxEdge) / Double(nativeLongEdge)
            targetWidth = max(1, Int((Double(nativeWidth) * scale).rounded()))
            targetHeight = max(1, Int((Double(nativeHeight) * scale).rounded()))
            isProxy = true

            if let lanczos = CIFilter(name: "CILanczosScaleTransform") {
                lanczos.setValue(image, forKey: kCIInputImageKey)
                lanczos.setValue(scale, forKey: kCIInputScaleKey)
                lanczos.setValue(1.0, forKey: kCIInputAspectRatioKey)
                if let scaled = lanczos.outputImage {
                    image = scaled
                } else {
                    image = image.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
                }
            } else {
                image = image.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
            }

            let scaledExtent = image.extent
            if scaledExtent.origin.x != 0 || scaledExtent.origin.y != 0 {
                image = image.transformed(
                    by: CGAffineTransform(translationX: -scaledExtent.origin.x, y: -scaledExtent.origin.y)
                )
            }
            image = image.cropped(to: CGRect(x: 0, y: 0, width: targetWidth, height: targetHeight))
        } else {
            targetWidth = nativeWidth
            targetHeight = nativeHeight
            isProxy = false
        }

        let texture = try renderToLinearP3Texture(
            image: image,
            width: targetWidth,
            height: targetHeight
        )

        return DecodedTexture(
            texture: texture,
            sourceURL: resolvedURL,
            width: targetWidth,
            height: targetHeight,
            nativeWidth: nativeWidth,
            nativeHeight: nativeHeight,
            isProxy: isProxy,
            lensCorrectionApplied: false
        )
    }

    public func extractEmbeddedPreview(url: URL) -> Data? {
        let resolvedURL = url.standardizedFileURL.resolvingSymlinksInPath()
        guard let source = CGImageSourceCreateWithURL(resolvedURL as CFURL, nil) else {
            return nil
        }

        // Prefer an existing embedded EXIF thumbnail when available.
        let thumbOptions: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageIfAbsent: false,
            kCGImageSourceCreateThumbnailWithTransform: true,
        ]
        if let cgThumb = CGImageSourceCreateThumbnailAtIndex(source, 0, thumbOptions as CFDictionary) {
            let data = NSMutableData()
            if let destination = CGImageDestinationCreateWithData(
                data,
                UTType.jpeg.identifier as CFString,
                1,
                nil
            ) {
                let props: [CFString: Any] = [kCGImageDestinationLossyCompressionQuality: 0.9]
                CGImageDestinationAddImage(destination, cgThumb, props as CFDictionary)
                if CGImageDestinationFinalize(destination) {
                    return data as Data
                }
            }
        }
        return nil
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
            throw KomaMetalError.commandBufferFailed("Failed to create Metal command buffer for RasterDecoder.")
        }

        // Core Image bottom-left -> Metal top-left orientation.
        let destination = CIRenderDestination(mtlTexture: texture, commandBuffer: commandBuffer)
        destination.colorSpace = linearP3ColorSpace
        destination.isFlipped = true
        destination.alphaMode = .unpremultiplied

        do {
            _ = try ciContext.startTask(toRender: image, to: destination)
        } catch {
            throw KomaMetalError.decodingFailed("Core Image raster render failed: \(error.localizedDescription)")
        }

        commandBuffer.commit()
        commandBuffer.waitUntilCompleted()

        if let error = commandBuffer.error {
            throw KomaMetalError.commandBufferFailed("RasterDecoder GPU execution failed: \(error.localizedDescription)")
        }

        return texture
    }
}
