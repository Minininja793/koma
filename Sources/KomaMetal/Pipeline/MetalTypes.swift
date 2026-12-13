import Accelerate
import CoreGraphics
import Foundation
import KomaCore
import Metal

// MARK: - Output Color Space & Pixel Format

/// Target output color space for Stage 8 display transform.
public enum OutputColorSpace: String, CaseIterable, Codable, Hashable, Sendable {
    case displayP3 = "display_p3"
    case sRGB = "srgb"
    case edr = "edr"

    /// CoreGraphics color space matching this output space.
    public var cgColorSpace: CGColorSpace {
        switch self {
        case .displayP3:
            return CGColorSpace(name: CGColorSpace.displayP3) ?? CGColorSpaceCreateDeviceRGB()
        case .sRGB:
            return CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        case .edr:
            return CGColorSpace(name: CGColorSpace.extendedLinearDisplayP3) ?? CGColorSpaceCreateDeviceRGB()
        }
    }
}

/// Output pixel format for rendered Metal textures.
public enum OutputPixelFormat: String, CaseIterable, Codable, Hashable, Sendable {
    case rgba8Unorm
    case rgba16Unorm
    case rgba16Float

    public var metalPixelFormat: MTLPixelFormat {
        switch self {
        case .rgba8Unorm: return .rgba8Unorm
        case .rgba16Unorm: return .rgba16Unorm
        case .rgba16Float: return .rgba16Float
        }
    }

    public var bitsPerComponent: Int {
        switch self {
        case .rgba8Unorm: return 8
        case .rgba16Unorm, .rgba16Float: return 16
        }
    }

    public var bytesPerPixel: Int {
        switch self {
        case .rgba8Unorm: return 4
        case .rgba16Unorm, .rgba16Float: return 8
        }
    }
}

// MARK: - Render Options

/// Configuration for `MetalRenderEngine.render(sourceTexture:recipe:options:)`.
public struct RenderOptions: Equatable, Hashable, Sendable {
    public var outputColorSpace: OutputColorSpace
    public var pixelFormat: OutputPixelFormat
    public var applyHighlightRolloff: Bool
    public var computeHistogram: Bool
    public var maxLongEdge: Int?

    public init(
        outputColorSpace: OutputColorSpace = .displayP3,
        pixelFormat: OutputPixelFormat = .rgba8Unorm,
        applyHighlightRolloff: Bool = true,
        computeHistogram: Bool = false,
        maxLongEdge: Int? = nil
    ) {
        self.outputColorSpace = outputColorSpace
        self.pixelFormat = pixelFormat
        self.applyHighlightRolloff = applyHighlightRolloff
        self.computeHistogram = computeHistogram
        self.maxLongEdge = maxLongEdge
    }
}

// MARK: - GPU Histogram Result

/// Raw 256-bin histogram and clipping counters computed on the GPU in Pass 4.
public struct GPUHistogramResult: Equatable, Hashable, Sendable {
    public let width: Int
    public let height: Int
    public let histogramR: [Int]
    public let histogramG: [Int]
    public let histogramB: [Int]
    public let histogramLuma: [Int]
    public let shadowClipCount: Int
    public let highlightClipCount: Int
    public let meanSaturation: Double

    public init(
        width: Int,
        height: Int,
        histogramR: [Int],
        histogramG: [Int],
        histogramB: [Int],
        histogramLuma: [Int],
        shadowClipCount: Int,
        highlightClipCount: Int,
        meanSaturation: Double
    ) {
        self.width = width
        self.height = height
        self.histogramR = histogramR
        self.histogramG = histogramG
        self.histogramB = histogramB
        self.histogramLuma = histogramLuma
        self.shadowClipCount = shadowClipCount
        self.highlightClipCount = highlightClipCount
        self.meanSaturation = meanSaturation
    }
}

// MARK: - Errors

public enum KomaMetalError: Error, LocalizedError, Sendable {
    case metalDeviceUnavailable
    case commandQueueUnavailable
    case shaderResourceNotFound(String)
    case shaderCompilationFailed(String)
    case pipelineCreationFailed(String)
    case commandBufferFailed(String)
    case textureCreationFailed(width: Int, height: Int, format: String)
    case invalidInputTexture(String)
    case lutLoadFailed(String)
    case unsupportedPixelFormat(String)
    case decodingFailed(String)
    case exportFailed(String)
    case overwriteRefused(URL, reason: String)

    public var errorDescription: String? {
        switch self {
        case .metalDeviceUnavailable:
            return "No Metal GPU device is available on this system."
        case .commandQueueUnavailable:
            return "Failed to create Metal command queue."
        case .shaderResourceNotFound(let name):
            return "Bundled Metal shader resource not found: \(name)"
        case .shaderCompilationFailed(let message):
            return "Metal shader compilation failed: \(message)"
        case .pipelineCreationFailed(let message):
            return "Metal compute pipeline creation failed: \(message)"
        case .commandBufferFailed(let message):
            return "Metal command buffer execution failed: \(message)"
        case .textureCreationFailed(let width, let height, let format):
            return "Failed to allocate Metal texture (\(width)x\(height), \(format))."
        case .invalidInputTexture(let message):
            return "Invalid input Metal texture: \(message)"
        case .lutLoadFailed(let message):
            return "Failed to load 3D LUT for GPU upload: \(message)"
        case .unsupportedPixelFormat(let format):
            return "Unsupported pixel format: \(format)"
        case .decodingFailed(let message):
            return "Image decoding failed: \(message)"
        case .exportFailed(let message):
            return "Image export failed: \(message)"
        case .overwriteRefused(let url, let reason):
            return "Refused to overwrite \(url.path): \(reason)"
        }
    }
}

// MARK: - Rendered Image

/// Result of a GPU render pass containing the output `MTLTexture` and optional GPU histogram.
public struct RenderedImage: @unchecked Sendable {
    public let texture: any MTLTexture
    public let width: Int
    public let height: Int
    public let colorSpace: OutputColorSpace
    public let pixelFormat: OutputPixelFormat
    public let histogram: GPUHistogramResult?

    public init(
        texture: any MTLTexture,
        colorSpace: OutputColorSpace,
        pixelFormat: OutputPixelFormat,
        histogram: GPUHistogramResult? = nil
    ) {
        self.texture = texture
        self.width = texture.width
        self.height = texture.height
        self.colorSpace = colorSpace
        self.pixelFormat = pixelFormat
        self.histogram = histogram
    }

    /// Read back tightly packed RGBA8 bytes (`width * height * 4`).
    public func readRGBA8Bytes() throws -> [UInt8] {
        guard texture.pixelFormat == .rgba8Unorm else {
            throw KomaMetalError.unsupportedPixelFormat(
                "Expected rgba8Unorm texture for readRGBA8Bytes, got \(texture.pixelFormat.rawValue)."
            )
        }
        let bytesPerRow = width * 4
        var bytes = [UInt8](repeating: 0, count: bytesPerRow * height)
        let region = MTLRegionMake2D(0, 0, width, height)
        bytes.withUnsafeMutableBytes { ptr in
            if let base = ptr.baseAddress {
                texture.getBytes(base, bytesPerRow: bytesPerRow, from: region, mipmapLevel: 0)
            }
        }
        return bytes
    }

    /// Read back tightly packed RGBA16 unsigned normalized values (`width * height * 4`).
    public func readRGBA16Bytes() throws -> [UInt16] {
        guard texture.pixelFormat == .rgba16Unorm else {
            throw KomaMetalError.unsupportedPixelFormat(
                "Expected rgba16Unorm texture for readRGBA16Bytes, got \(texture.pixelFormat.rawValue)."
            )
        }
        let bytesPerRow = width * 8
        var values = [UInt16](repeating: 0, count: width * height * 4)
        let region = MTLRegionMake2D(0, 0, width, height)
        values.withUnsafeMutableBytes { ptr in
            if let base = ptr.baseAddress {
                texture.getBytes(base, bytesPerRow: bytesPerRow, from: region, mipmapLevel: 0)
            }
        }
        return values
    }

    /// Read back RGBA32Float values (`width * height * 4`) from any supported output pixel format.
    public func readRGBAFloat32() throws -> [Float] {
        let count = width * height * 4
        let region = MTLRegionMake2D(0, 0, width, height)

        switch texture.pixelFormat {
        case .rgba16Float:
            var halfBits = [UInt16](repeating: 0, count: count)
            halfBits.withUnsafeMutableBytes { ptr in
                if let base = ptr.baseAddress {
                    texture.getBytes(base, bytesPerRow: width * 8, from: region, mipmapLevel: 0)
                }
            }
            return Self.convertFloat16BitsToFloat32(halfBits)

        case .rgba32Float:
            var floats = [Float](repeating: 0, count: count)
            floats.withUnsafeMutableBytes { ptr in
                if let base = ptr.baseAddress {
                    texture.getBytes(base, bytesPerRow: width * 16, from: region, mipmapLevel: 0)
                }
            }
            return floats

        case .rgba8Unorm:
            let bytes = try readRGBA8Bytes()
            var floats = [Float](repeating: 0, count: count)
            let inv: Float = 1.0 / 255.0
            for i in 0..<count {
                floats[i] = Float(bytes[i]) * inv
            }
            return floats

        case .rgba16Unorm:
            let words = try readRGBA16Bytes()
            var floats = [Float](repeating: 0, count: count)
            let inv: Float = 1.0 / 65535.0
            for i in 0..<count {
                floats[i] = Float(words[i]) * inv
            }
            return floats

        default:
            throw KomaMetalError.unsupportedPixelFormat(
                "Unsupported texture pixelFormat \(texture.pixelFormat.rawValue) for readRGBAFloat32."
            )
        }
    }

    /// Create a `CGImage` tagged with the corresponding ColorSync `CGColorSpace`.
    public func makeCGImage() throws -> CGImage {
        let cgSpace = colorSpace.cgColorSpace
        switch pixelFormat {
        case .rgba8Unorm:
            let bytes = try readRGBA8Bytes()
            let data = Data(bytes)
            guard let provider = CGDataProvider(data: data as CFData) else {
                throw KomaMetalError.exportFailed("Failed to create CGDataProvider for 8-bit image.")
            }
            let bitmapInfo = CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue)
            guard let image = CGImage(
                width: width,
                height: height,
                bitsPerComponent: 8,
                bitsPerPixel: 32,
                bytesPerRow: width * 4,
                space: cgSpace,
                bitmapInfo: bitmapInfo,
                provider: provider,
                decode: nil,
                shouldInterpolate: false,
                intent: .defaultIntent
            ) else {
                throw KomaMetalError.exportFailed("Failed to construct 8-bit CGImage.")
            }
            return image

        case .rgba16Unorm:
            let words = try readRGBA16Bytes()
            let data = words.withUnsafeBytes { Data($0) }
            guard let provider = CGDataProvider(data: data as CFData) else {
                throw KomaMetalError.exportFailed("Failed to create CGDataProvider for 16-bit image.")
            }
            let bitmapInfo = CGBitmapInfo(
                rawValue: CGImageAlphaInfo.noneSkipLast.rawValue | CGBitmapInfo.byteOrder16Little.rawValue
            )
            guard let image = CGImage(
                width: width,
                height: height,
                bitsPerComponent: 16,
                bitsPerPixel: 64,
                bytesPerRow: width * 8,
                space: cgSpace,
                bitmapInfo: bitmapInfo,
                provider: provider,
                decode: nil,
                shouldInterpolate: false,
                intent: .defaultIntent
            ) else {
                throw KomaMetalError.exportFailed("Failed to construct 16-bit CGImage.")
            }
            return image

        case .rgba16Float:
            let count = width * height * 4
            var halfBits = [UInt16](repeating: 0, count: count)
            let region = MTLRegionMake2D(0, 0, width, height)
            halfBits.withUnsafeMutableBytes { ptr in
                if let base = ptr.baseAddress {
                    texture.getBytes(base, bytesPerRow: width * 8, from: region, mipmapLevel: 0)
                }
            }
            let data = halfBits.withUnsafeBytes { Data($0) }
            guard let provider = CGDataProvider(data: data as CFData) else {
                throw KomaMetalError.exportFailed("Failed to create CGDataProvider for float16 image.")
            }
            let bitmapInfo = CGBitmapInfo(
                rawValue: CGImageAlphaInfo.noneSkipLast.rawValue
                    | CGBitmapInfo.floatComponents.rawValue
                    | CGBitmapInfo.byteOrder16Little.rawValue
            )
            guard let image = CGImage(
                width: width,
                height: height,
                bitsPerComponent: 16,
                bitsPerPixel: 64,
                bytesPerRow: width * 8,
                space: cgSpace,
                bitmapInfo: bitmapInfo,
                provider: provider,
                decode: nil,
                shouldInterpolate: false,
                intent: .defaultIntent
            ) else {
                throw KomaMetalError.exportFailed("Failed to construct float16 CGImage.")
            }
            return image
        }
    }

    // MARK: - Accelerate Float16 <-> Float32 Conversions

    internal static func convertFloat16BitsToFloat32(_ halfBits: [UInt16]) -> [Float] {
        let count = halfBits.count
        guard count > 0 else { return [] }
        var out = [Float](repeating: 0, count: count)
        halfBits.withUnsafeBufferPointer { srcPtr in
            out.withUnsafeMutableBufferPointer { dstPtr in
                var srcBuf = vImage_Buffer(
                    data: UnsafeMutableRawPointer(mutating: srcPtr.baseAddress!),
                    height: 1,
                    width: vImagePixelCount(count),
                    rowBytes: count * MemoryLayout<UInt16>.stride
                )
                var dstBuf = vImage_Buffer(
                    data: UnsafeMutableRawPointer(dstPtr.baseAddress!),
                    height: 1,
                    width: vImagePixelCount(count),
                    rowBytes: count * MemoryLayout<Float>.stride
                )
                vImageConvert_Planar16FtoPlanarF(&srcBuf, &dstBuf, 0)
            }
        }
        return out
    }

    internal static func convertFloat32ToFloat16Bits(_ floats: [Float]) -> [UInt16] {
        let count = floats.count
        guard count > 0 else { return [] }
        var out = [UInt16](repeating: 0, count: count)
        floats.withUnsafeBufferPointer { srcPtr in
            out.withUnsafeMutableBufferPointer { dstPtr in
                var srcBuf = vImage_Buffer(
                    data: UnsafeMutableRawPointer(mutating: srcPtr.baseAddress!),
                    height: 1,
                    width: vImagePixelCount(count),
                    rowBytes: count * MemoryLayout<Float>.stride
                )
                var dstBuf = vImage_Buffer(
                    data: UnsafeMutableRawPointer(dstPtr.baseAddress!),
                    height: 1,
                    width: vImagePixelCount(count),
                    rowBytes: count * MemoryLayout<UInt16>.stride
                )
                vImageConvert_PlanarFtoPlanar16F(&srcBuf, &dstBuf, 0)
            }
        }
        return out
    }
}
