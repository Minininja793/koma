import CoreGraphics
import Darwin
import Foundation
import ImageIO
import KomaCore
import Metal
import MetalPerformanceShaders
import UniformTypeIdentifiers

/// Full-resolution and smart-oversampled non-destructive photo exporter backed by `MetalRenderEngine`
/// and macOS `ImageIO` (`CGImageDestination`) with ColorSync ICC profile embedding, sanitized EXIF
/// preservation, strict non-destructive guards, and atomic file replacement.
public final class ImageExporter: @unchecked Sendable {
    public let engine: MetalRenderEngine
    public let decoder: any RawDecoder

    public init(
        engine: MetalRenderEngine,
        decoder: (any RawDecoder)? = nil
    ) {
        self.engine = engine
        self.decoder = decoder ?? ImageDecoder(
            device: engine.device,
            commandQueue: engine.commandQueue,
            cache: nil
        )
    }

    /// Decode, grade, optionally resize, and atomically export a photo without ever mutating `sourceURL`.
    public func export(
        sourceURL: URL,
        outputURL: URL,
        recipe: EditRecipe,
        options: ExportOptions = ExportOptions()
    ) throws -> ExportResult {
        try validateOptions(options)

        let resolvedSource = Self.canonicalExistingURL(sourceURL)
        guard FileManager.default.fileExists(atPath: resolvedSource.path) else {
            throw KomaMetalError.exportFailed("Source image file not found: \(resolvedSource.path)")
        }

        let resolvedOutput = try validateDestination(
            resolvedSource: resolvedSource,
            outputURL: outputURL,
            overwrite: options.overwrite
        )

        // Smart oversampling when exporting a resized image: decode enough resolution to preserve
        // detail after crop + Lanczos downscale without unnecessarily demosaicing full 40MP for small web exports.
        let decodeMaxLongEdge: Int?
        if let maxEdge = options.maxLongEdge {
            let cropFactor = max(min(recipe.geometry.crop.width, recipe.geometry.crop.height), 0.1)
            decodeMaxLongEdge = Int((Double(maxEdge) * 1.5 / cropFactor).rounded())
        } else {
            decodeMaxLongEdge = nil
        }

        let decoded = try decoder.decode(
            url: resolvedSource,
            maxLongEdge: decodeMaxLongEdge,
            lensCorrection: options.lensCorrection
        )

        let pixelFormat: OutputPixelFormat = (options.format == .tiff16) ? .rgba16Unorm : .rgba8Unorm
        let renderOptions = RenderOptions(
            outputColorSpace: options.colorSpace,
            pixelFormat: pixelFormat,
            applyHighlightRolloff: true,
            computeHistogram: false
        )
        let rendered = try engine.render(
            sourceTexture: decoded.texture,
            recipe: recipe,
            options: renderOptions
        )

        return try writeTexture(
            rendered.texture,
            resolvedSource: resolvedSource,
            resolvedOutput: resolvedOutput,
            rawOutputURL: outputURL,
            options: options
        )
    }

    /// Write an already-rendered display-encoded `MTLTexture` (`.rgba8Unorm`, `.rgba16Unorm`, or `.rgba16Float`)
    /// to disk using `ImageIO` with embedded ColorSync ICC profile, optional sanitized EXIF from `sourceURL`,
    /// non-destructive guards, and atomic file replacement.
    public func writeRenderedTexture(
        _ texture: MTLTexture,
        sourceURL: URL?,
        outputURL: URL,
        options: ExportOptions = ExportOptions()
    ) throws -> ExportResult {
        try validateOptions(options)
        let resolvedSource = sourceURL.map { Self.canonicalExistingURL($0) }
        let resolvedOutput = try validateDestination(
            resolvedSource: resolvedSource,
            outputURL: outputURL,
            overwrite: options.overwrite
        )
        return try writeTexture(
            texture,
            resolvedSource: resolvedSource,
            resolvedOutput: resolvedOutput,
            rawOutputURL: outputURL,
            options: options
        )
    }

    // MARK: - Core Write Path

    private func writeTexture(
        _ sourceTexture: MTLTexture,
        resolvedSource: URL?,
        resolvedOutput: URL,
        rawOutputURL: URL,
        options: ExportOptions
    ) throws -> ExportResult {
        let finalTexture: MTLTexture
        if let maxEdge = options.maxLongEdge, max(sourceTexture.width, sourceTexture.height) > maxEdge {
            finalTexture = try downscaleTexture(sourceTexture, maxLongEdge: maxEdge)
        } else {
            finalTexture = sourceTexture
        }

        let width = finalTexture.width
        let height = finalTexture.height
        let cgColorSpace = try Self.makeCGColorSpace(for: options.colorSpace)
        let cgImage = try Self.makeCGImage(
            from: finalTexture,
            bitDepth: options.format.bitDepth,
            colorSpace: cgColorSpace
        )

        let (destinationProperties, exifPreserved) = Self.buildDestinationProperties(
            sourceURL: resolvedSource,
            width: width,
            height: height,
            options: options
        )

        let parentDir = resolvedOutput.deletingLastPathComponent()
        do {
            try FileManager.default.createDirectory(at: parentDir, withIntermediateDirectories: true)
        } catch {
            throw KomaMetalError.exportFailed(
                "Unable to create output directory \(parentDir.path): \(error.localizedDescription)"
            )
        }

        guard FileManager.default.isWritableFile(atPath: parentDir.path) else {
            throw KomaMetalError.overwriteRefused(
                rawOutputURL,
                reason: "Destination directory is not writable: \(parentDir.path)"
            )
        }

        let tempFilename = ".\(resolvedOutput.lastPathComponent).\(UUID().uuidString).tmp"
        let tempURL = parentDir.appendingPathComponent(tempFilename, isDirectory: false)
        var movedToFinal = false
        defer {
            if !movedToFinal {
                try? FileManager.default.removeItem(at: tempURL)
            }
        }

        guard let destination = CGImageDestinationCreateWithURL(
            tempURL as CFURL,
            options.format.utType.identifier as CFString,
            1,
            nil
        ) else {
            throw KomaMetalError.exportFailed(
                "Unable to create CGImageDestination for format \(options.format.rawValue) at \(resolvedOutput.path)"
            )
        }

        CGImageDestinationAddImage(destination, cgImage, destinationProperties as CFDictionary)
        guard CGImageDestinationFinalize(destination) else {
            throw KomaMetalError.exportFailed(
                "CGImageDestinationFinalize failed while writing \(options.format.rawValue) to \(resolvedOutput.path)"
            )
        }

        // Flush temporary file to disk before atomic rename so partial files can never be observed.
        let fd = Darwin.open(tempURL.path, O_RDONLY)
        if fd >= 0 {
            _ = Darwin.fsync(fd)
            _ = Darwin.close(fd)
        }

        // Re-check source protection right before rename to close any symlink race window.
        if let resolvedSource, Self.refersToSameFile(resolvedSource, resolvedOutput) {
            throw KomaMetalError.overwriteRefused(
                rawOutputURL,
                reason: "Refusing to overwrite original source image file."
            )
        }

        if options.overwrite {
            if Darwin.rename(tempURL.path, resolvedOutput.path) != 0 {
                let err = String(cString: strerror(Darwin.errno))
                throw KomaMetalError.exportFailed(
                    "Atomic rename failed for \(resolvedOutput.path): \(err)"
                )
            }
        } else {
            if Darwin.renamex_np(tempURL.path, resolvedOutput.path, UInt32(RENAME_EXCL)) != 0 {
                let code = Darwin.errno
                if code == EEXIST {
                    throw KomaMetalError.overwriteRefused(
                        rawOutputURL,
                        reason: "Destination file already exists and overwrite is false."
                    )
                }
                let err = String(cString: strerror(code))
                throw KomaMetalError.exportFailed(
                    "Atomic exclusive rename failed for \(resolvedOutput.path): \(err)"
                )
            }
        }
        movedToFinal = true

        let fileSizeBytes: Int
        do {
            let attrs = try FileManager.default.attributesOfItem(atPath: resolvedOutput.path)
            fileSizeBytes = (attrs[.size] as? NSNumber)?.intValue ?? 0
        } catch {
            fileSizeBytes = 0
        }

        return ExportResult(
            sourcePath: resolvedSource?.path ?? "",
            outputPath: resolvedOutput.path,
            width: width,
            height: height,
            format: options.format,
            colorSpace: options.colorSpace,
            bitDepth: options.format.bitDepth,
            fileSizeBytes: fileSizeBytes,
            exifPreserved: exifPreserved,
            iccEmbedded: true
        )
    }

    // MARK: - Validation & Non-Destructive Guards

    private func validateOptions(_ options: ExportOptions) throws {
        guard (1...100).contains(options.quality) else {
            throw KomaMetalError.exportFailed(
                "Export quality must be in 1...100, got \(options.quality)."
            )
        }
        if let maxEdge = options.maxLongEdge, maxEdge <= 0 {
            throw KomaMetalError.exportFailed(
                "Export maxLongEdge must be positive, got \(maxEdge)."
            )
        }
        if options.colorSpace == .edr {
            throw KomaMetalError.exportFailed(
                "EDR linear color space is not supported for SDR export; choose display_p3 or srgb."
            )
        }
    }

    private func validateDestination(
        resolvedSource: URL?,
        outputURL: URL,
        overwrite: Bool
    ) throws -> URL {
        let resolvedOutput = Self.canonicalDestinationURL(outputURL)

        var isDir: ObjCBool = false
        let exists = FileManager.default.fileExists(atPath: resolvedOutput.path, isDirectory: &isDir)

        if exists && isDir.boolValue {
            throw KomaMetalError.overwriteRefused(
                outputURL,
                reason: "Destination path is an existing directory: \(resolvedOutput.path)"
            )
        }

        if let resolvedSource, Self.refersToSameFile(resolvedSource, resolvedOutput) {
            throw KomaMetalError.overwriteRefused(
                outputURL,
                reason: "Refusing to overwrite original source image file."
            )
        }

        if exists && !overwrite {
            throw KomaMetalError.overwriteRefused(
                outputURL,
                reason: "Output file already exists (set overwrite=true to replace): \(resolvedOutput.path)"
            )
        }

        // Verify existing parent directory (or closest existing ancestor) is writable before doing GPU work.
        var ancestor = resolvedOutput.deletingLastPathComponent()
        while !FileManager.default.fileExists(atPath: ancestor.path) {
            let parent = ancestor.deletingLastPathComponent()
            if parent.path == ancestor.path {
                break
            }
            ancestor = parent
        }
        if FileManager.default.fileExists(atPath: ancestor.path),
           !FileManager.default.isWritableFile(atPath: ancestor.path)
        {
            throw KomaMetalError.overwriteRefused(
                outputURL,
                reason: "Destination directory is read-only: \(ancestor.path)"
            )
        }

        return resolvedOutput
    }

    private static func canonicalExistingURL(_ url: URL) -> URL {
        url.standardizedFileURL.resolvingSymlinksInPath()
    }

    /// Resolve symlinks on the destination itself if it exists, or on its deepest existing ancestor directory
    /// so symlinks like `/var` -> `/private/var` match canonical source paths reliably.
    private static func canonicalDestinationURL(_ url: URL) -> URL {
        let standardized = url.standardizedFileURL
        if FileManager.default.fileExists(atPath: standardized.path) {
            return standardized.resolvingSymlinksInPath()
        }

        var trailingComponents: [String] = []
        var current = standardized
        while !FileManager.default.fileExists(atPath: current.path) {
            let parent = current.deletingLastPathComponent()
            if parent.path == current.path {
                break
            }
            trailingComponents.append(current.lastPathComponent)
            current = parent
        }

        var resolved = current.resolvingSymlinksInPath()
        for component in trailingComponents.reversed() {
            resolved.appendPathComponent(component, isDirectory: false)
        }
        return resolved.standardizedFileURL
    }

    private static func refersToSameFile(_ lhs: URL, _ rhs: URL) -> Bool {
        if lhs.path == rhs.path {
            return true
        }
        // Check filesystem device + inode identity when both paths exist (catches hard links,
        // symlinks, and case-insensitive APFS spelling differences).
        if let lhsAttrs = try? FileManager.default.attributesOfItem(atPath: lhs.path),
           let rhsAttrs = try? FileManager.default.attributesOfItem(atPath: rhs.path),
           let lhsDev = lhsAttrs[.systemNumber] as? NSNumber,
           let rhsDev = rhsAttrs[.systemNumber] as? NSNumber,
           let lhsIno = lhsAttrs[.systemFileNumber] as? NSNumber,
           let rhsIno = rhsAttrs[.systemFileNumber] as? NSNumber,
           lhsDev == rhsDev && lhsIno == rhsIno
        {
            return true
        }
        if let lhsID = try? lhs.resourceValues(forKeys: [.fileResourceIdentifierKey]).fileResourceIdentifier,
           let rhsID = try? rhs.resourceValues(forKeys: [.fileResourceIdentifierKey]).fileResourceIdentifier,
           lhsID.isEqual(rhsID)
        {
            return true
        }
        return false
    }

    // MARK: - GPU Lanczos Downscale

    private func downscaleTexture(
        _ sourceTexture: MTLTexture,
        maxLongEdge: Int
    ) throws -> MTLTexture {
        let srcW = sourceTexture.width
        let srcH = sourceTexture.height
        let currentLong = max(srcW, srcH)
        guard currentLong > maxLongEdge else {
            return sourceTexture
        }

        let scale = Double(maxLongEdge) / Double(currentLong)
        let dstW = max(1, Int((Double(srcW) * scale).rounded()))
        let dstH = max(1, Int((Double(srcH) * scale).rounded()))

        let descriptor = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: sourceTexture.pixelFormat,
            width: dstW,
            height: dstH,
            mipmapped: false
        )
        descriptor.usage = [.shaderRead, .shaderWrite]
        descriptor.storageMode = .shared

        guard let dstTexture = engine.device.makeTexture(descriptor: descriptor) else {
            throw KomaMetalError.textureCreationFailed(
                width: dstW,
                height: dstH,
                format: "\(sourceTexture.pixelFormat.rawValue)"
            )
        }

        guard let commandBuffer = engine.commandQueue.makeCommandBuffer() else {
            throw KomaMetalError.commandBufferFailed("Failed to create command buffer for Lanczos downscale.")
        }

        let scaler = MPSImageLanczosScale(device: engine.device)
        var transform = MPSScaleTransform(
            scaleX: Double(dstW) / Double(srcW),
            scaleY: Double(dstH) / Double(srcH),
            translateX: 0.0,
            translateY: 0.0
        )
        withUnsafePointer(to: &transform) { transformPtr in
            scaler.scaleTransform = transformPtr
            scaler.encode(
                commandBuffer: commandBuffer,
                sourceTexture: sourceTexture,
                destinationTexture: dstTexture
            )
        }

        commandBuffer.commit()
        commandBuffer.waitUntilCompleted()

        if let error = commandBuffer.error {
            throw KomaMetalError.commandBufferFailed(
                "MPSImageLanczosScale failed during export resize: \(error.localizedDescription)"
            )
        }
        return dstTexture
    }

    // MARK: - CGImage Construction

    private static func makeCGColorSpace(for colorSpace: OutputColorSpace) throws -> CGColorSpace {
        let name: CFString
        switch colorSpace {
        case .displayP3:
            name = CGColorSpace.displayP3
        case .sRGB:
            name = CGColorSpace.sRGB
        case .edr:
            throw KomaMetalError.exportFailed("EDR is not supported for SDR export.")
        }
        guard let cgCS = CGColorSpace(name: name) else {
            throw KomaMetalError.exportFailed("Failed to create CGColorSpace for \(colorSpace.rawValue).")
        }
        return cgCS
    }

    private static func makeCGImage(
        from texture: MTLTexture,
        bitDepth: Int,
        colorSpace: CGColorSpace
    ) throws -> CGImage {
        let width = texture.width
        let height = texture.height
        let pixelCount = width * height
        guard pixelCount > 0 else {
            throw KomaMetalError.exportFailed("Cannot export empty texture (\(width)x\(height)).")
        }

        if bitDepth == 16 {
            let rgb16: [UInt16]
            switch texture.pixelFormat {
            case .rgba16Unorm:
                var rgba = [UInt16](repeating: 0, count: pixelCount * 4)
                let srcBytesPerRow = width * 4 * MemoryLayout<UInt16>.stride
                rgba.withUnsafeMutableBytes { buf in
                    texture.getBytes(
                        buf.baseAddress!,
                        bytesPerRow: srcBytesPerRow,
                        from: MTLRegionMake2D(0, 0, width, height),
                        mipmapLevel: 0
                    )
                }
                rgb16 = Self.packRGB16(fromRGBA16: rgba, pixelCount: pixelCount)

            case .rgba16Float:
                var halfs = [Float16](repeating: 0, count: pixelCount * 4)
                let srcBytesPerRow = width * 4 * MemoryLayout<Float16>.stride
                halfs.withUnsafeMutableBytes { buf in
                    texture.getBytes(
                        buf.baseAddress!,
                        bytesPerRow: srcBytesPerRow,
                        from: MTLRegionMake2D(0, 0, width, height),
                        mipmapLevel: 0
                    )
                }
                var packed = [UInt16](repeating: 0, count: pixelCount * 3)
                for i in 0..<pixelCount {
                    let s = i * 4
                    let d = i * 3
                    packed[d] = Self.floatToUInt16(Float(halfs[s]))
                    packed[d + 1] = Self.floatToUInt16(Float(halfs[s + 1]))
                    packed[d + 2] = Self.floatToUInt16(Float(halfs[s + 2]))
                }
                rgb16 = packed

            case .rgba8Unorm, .rgba8Unorm_srgb:
                var rgba8 = [UInt8](repeating: 0, count: pixelCount * 4)
                texture.getBytes(
                    &rgba8,
                    bytesPerRow: width * 4,
                    from: MTLRegionMake2D(0, 0, width, height),
                    mipmapLevel: 0
                )
                var packed = [UInt16](repeating: 0, count: pixelCount * 3)
                for i in 0..<pixelCount {
                    let s = i * 4
                    let d = i * 3
                    // Scale 8-bit [0..255] exactly to 16-bit [0..65535] via v * 257.
                    packed[d] = UInt16(rgba8[s]) * 257
                    packed[d + 1] = UInt16(rgba8[s + 1]) * 257
                    packed[d + 2] = UInt16(rgba8[s + 2]) * 257
                }
                rgb16 = packed

            default:
                throw KomaMetalError.unsupportedPixelFormat(
                    "Unsupported texture pixel format \(texture.pixelFormat.rawValue) for 16-bit export."
                )
            }

            let data = rgb16.withUnsafeBytes { Data($0) }
            guard let provider = CGDataProvider(data: data as CFData) else {
                throw KomaMetalError.exportFailed("Failed to allocate CGDataProvider for 16-bit RGB image.")
            }

            #if _endian(little)
            let byteOrder16 = CGBitmapInfo.byteOrder16Little.rawValue
            #else
            let byteOrder16 = CGBitmapInfo.byteOrder16Big.rawValue
            #endif
            let bitmapInfo = CGBitmapInfo(
                rawValue: byteOrder16 | CGImageAlphaInfo.none.rawValue
            )
            guard let cgImage = CGImage(
                width: width,
                height: height,
                bitsPerComponent: 16,
                bitsPerPixel: 48,
                bytesPerRow: width * 3 * MemoryLayout<UInt16>.stride,
                space: colorSpace,
                bitmapInfo: bitmapInfo,
                provider: provider,
                decode: nil,
                shouldInterpolate: true,
                intent: .defaultIntent
            ) else {
                throw KomaMetalError.exportFailed("Failed to construct 16-bit CGImage (\(width)x\(height)).")
            }
            return cgImage
        } else {
            // 8-bit export (JPEG, PNG, HEIC)
            var rgba8 = [UInt8](repeating: 0, count: pixelCount * 4)
            switch texture.pixelFormat {
            case .rgba8Unorm, .rgba8Unorm_srgb:
                texture.getBytes(
                    &rgba8,
                    bytesPerRow: width * 4,
                    from: MTLRegionMake2D(0, 0, width, height),
                    mipmapLevel: 0
                )

            case .rgba16Unorm:
                var rgba16 = [UInt16](repeating: 0, count: pixelCount * 4)
                rgba16.withUnsafeMutableBytes { buf in
                    texture.getBytes(
                        buf.baseAddress!,
                        bytesPerRow: width * 4 * MemoryLayout<UInt16>.stride,
                        from: MTLRegionMake2D(0, 0, width, height),
                        mipmapLevel: 0
                    )
                }
                for i in 0..<(pixelCount * 4) {
                    rgba8[i] = UInt8((UInt32(rgba16[i]) * 255 + 32767) / 65535)
                }

            case .rgba16Float:
                var halfs = [Float16](repeating: 0, count: pixelCount * 4)
                halfs.withUnsafeMutableBytes { buf in
                    texture.getBytes(
                        buf.baseAddress!,
                        bytesPerRow: width * 4 * MemoryLayout<Float16>.stride,
                        from: MTLRegionMake2D(0, 0, width, height),
                        mipmapLevel: 0
                    )
                }
                for i in 0..<(pixelCount * 4) {
                    let clamped = min(max(Float(halfs[i]), 0.0), 1.0)
                    rgba8[i] = UInt8((clamped * 255.0).rounded())
                }

            default:
                throw KomaMetalError.unsupportedPixelFormat(
                    "Unsupported texture pixel format \(texture.pixelFormat.rawValue) for 8-bit export."
                )
            }

            let data = Data(rgba8)
            guard let provider = CGDataProvider(data: data as CFData) else {
                throw KomaMetalError.exportFailed("Failed to allocate CGDataProvider for 8-bit RGB image.")
            }

            let bitmapInfo = CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue)
            guard let cgImage = CGImage(
                width: width,
                height: height,
                bitsPerComponent: 8,
                bitsPerPixel: 32,
                bytesPerRow: width * 4,
                space: colorSpace,
                bitmapInfo: bitmapInfo,
                provider: provider,
                decode: nil,
                shouldInterpolate: true,
                intent: .defaultIntent
            ) else {
                throw KomaMetalError.exportFailed("Failed to construct 8-bit CGImage (\(width)x\(height)).")
            }
            return cgImage
        }
    }

    private static func packRGB16(fromRGBA16 rgba: [UInt16], pixelCount: Int) -> [UInt16] {
        var rgb = [UInt16](repeating: 0, count: pixelCount * 3)
        rgba.withUnsafeBufferPointer { src in
            rgb.withUnsafeMutableBufferPointer { dst in
                guard let s = src.baseAddress, let d = dst.baseAddress else { return }
                var si = 0
                var di = 0
                for _ in 0..<pixelCount {
                    d[di] = s[si]
                    d[di + 1] = s[si + 1]
                    d[di + 2] = s[si + 2]
                    si += 4
                    di += 3
                }
            }
        }
        return rgb
    }

    private static func floatToUInt16(_ value: Float) -> UInt16 {
        let clamped = min(max(value, 0.0), 1.0)
        return UInt16((clamped * 65535.0).rounded())
    }

    // MARK: - Sanitized EXIF & Format Properties

    /// Structural TIFF tags that describe the source file's pixel layout and must NOT be copied
    /// verbatim into a newly encoded image.
    private static let strippedTIFFKeys: Set<String> = [
        "Compression",
        "PhotometricInterpretation",
        "BitsPerSample",
        "SamplesPerPixel",
        "ImageWidth",
        "ImageLength",
        "RowsPerStrip",
        "StripOffsets",
        "StripByteCounts",
        "TileWidth",
        "TileLength",
        "TileOffsets",
        "TileByteCounts",
        "PlanarConfiguration",
        "Predictor",
        "ExtraSamples",
        "PrimaryChromaticities",
        "WhitePoint",
        "TransferFunction",
    ]

    private static func buildDestinationProperties(
        sourceURL: URL?,
        width: Int,
        height: Int,
        options: ExportOptions
    ) -> (properties: [CFString: Any], exifPreserved: Bool) {
        var props: [CFString: Any] = [
            kCGImagePropertyOrientation: 1,
            kCGImagePropertyPixelWidth: width,
            kCGImagePropertyPixelHeight: height,
            kCGImageDestinationEmbedThumbnail: false,
        ]

        // Format-specific encoding parameters
        switch options.format {
        case .jpeg, .heic:
            props[kCGImageDestinationLossyCompressionQuality] = Double(options.quality) / 100.0
        case .png, .tiff16:
            break
        }

        var tiffDict: [CFString: Any] = [:]
        var exifDict: [CFString: Any] = [:]
        var hasSourceMetadata = false

        if options.preserveExif, let sourceURL {
            let sourceProps = readSourceMetadataProperties(from: sourceURL)

            if let srcTIFF = sourceProps[kCGImagePropertyTIFFDictionary] as? [CFString: Any], !srcTIFF.isEmpty {
                hasSourceMetadata = true
                for (k, v) in srcTIFF {
                    if !strippedTIFFKeys.contains(k as String) {
                        tiffDict[k] = v
                    }
                }
            }

            if let srcExif = sourceProps[kCGImagePropertyExifDictionary] as? [CFString: Any], !srcExif.isEmpty {
                hasSourceMetadata = true
                for (k, v) in srcExif {
                    // Strip raw binary MakerNote block whose internal byte offsets become invalid on re-encode.
                    if k == kCGImagePropertyExifMakerNote {
                        continue
                    }
                    exifDict[k] = v
                }
            }

            if let srcGPS = sourceProps[kCGImagePropertyGPSDictionary] as? [CFString: Any], !srcGPS.isEmpty {
                props[kCGImagePropertyGPSDictionary] = srcGPS
                hasSourceMetadata = true
            }

            if let srcIPTC = sourceProps[kCGImagePropertyIPTCDictionary] as? [CFString: Any], !srcIPTC.isEmpty {
                props[kCGImagePropertyIPTCDictionary] = srcIPTC
                hasSourceMetadata = true
            }
        }

        if options.preserveExif {
            tiffDict[kCGImagePropertyTIFFOrientation] = 1
            tiffDict[kCGImagePropertyTIFFSoftware] = "Koma"
            exifDict[kCGImagePropertyExifPixelXDimension] = width
            exifDict[kCGImagePropertyExifPixelYDimension] = height
        }

        if options.format == .tiff16 {
            // TIFF Compression = 5 (LZW) — lossless and universally supported on 16-bit RGB TIFFs.
            tiffDict[kCGImagePropertyTIFFCompression] = 5
        }

        if !tiffDict.isEmpty {
            props[kCGImagePropertyTIFFDictionary] = tiffDict
        }
        if !exifDict.isEmpty {
            props[kCGImagePropertyExifDictionary] = exifDict
        }

        let exifPreserved = options.preserveExif && hasSourceMetadata
        return (props, exifPreserved)
    }

    private static func readSourceMetadataProperties(from url: URL) -> [CFString: Any] {
        var combined: [CFString: Any] = [:]

        if let source = CGImageSourceCreateWithURL(url as CFURL, nil),
           let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any]
        {
            combined = props
        }

        // For Fujifilm .RAF, merge any missing EXIF/TIFF/GPS/IPTC fields from the embedded JPEG preview.
        if KomaImageFormat.normalizedExtension(of: url) == ".raf",
           let embeddedJPEG = FujiExifReader.extractRAFEmbeddedJPEG(from: url),
           let embeddedSource = CGImageSourceCreateWithData(embeddedJPEG as CFData, nil),
           let embeddedProps = CGImageSourceCopyPropertiesAtIndex(embeddedSource, 0, nil) as? [CFString: Any]
        {
            let subdictKeys: [CFString] = [
                kCGImagePropertyTIFFDictionary,
                kCGImagePropertyExifDictionary,
                kCGImagePropertyGPSDictionary,
                kCGImagePropertyIPTCDictionary,
            ]
            for key in subdictKeys {
                if let embeddedSub = embeddedProps[key] as? [CFString: Any] {
                    var existing = combined[key] as? [CFString: Any] ?? [:]
                    for (subKey, subVal) in embeddedSub where existing[subKey] == nil {
                        existing[subKey] = subVal
                    }
                    combined[key] = existing
                }
            }
        }

        return combined
    }
}
