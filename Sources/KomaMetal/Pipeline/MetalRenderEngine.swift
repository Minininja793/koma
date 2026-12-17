import Foundation
import KomaCore
import Metal

// MARK: - Scratch Texture Pool (Thread-Safe GPU Memory Reuse)

private struct ScratchTextureKey: Hashable {
    let width: Int
    let height: Int
    let pixelFormat: MTLPixelFormat
    let storageMode: MTLStorageMode
    let usageRaw: UInt
}

private final class ScratchTexturePool: @unchecked Sendable {
    private let lock = NSLock()
    private let device: any MTLDevice
    private var available: [ScratchTextureKey: [any MTLTexture]] = [:]
    private let maxPerKey = 4

    init(device: any MTLDevice) {
        self.device = device
    }

    func borrow(
        width: Int,
        height: Int,
        pixelFormat: MTLPixelFormat,
        storageMode: MTLStorageMode = .private,
        usage: MTLTextureUsage = [.shaderRead, .shaderWrite]
    ) throws -> any MTLTexture {
        let key = ScratchTextureKey(
            width: width,
            height: height,
            pixelFormat: pixelFormat,
            storageMode: storageMode,
            usageRaw: usage.rawValue
        )
        lock.lock()
        if var bucket = available[key], let tex = bucket.popLast() {
            available[key] = bucket
            lock.unlock()
            return tex
        }
        lock.unlock()

        let desc = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: pixelFormat,
            width: width,
            height: height,
            mipmapped: false
        )
        desc.storageMode = storageMode
        desc.usage = usage
        guard let tex = device.makeTexture(descriptor: desc) else {
            throw KomaMetalError.textureCreationFailed(
                width: width,
                height: height,
                format: "\(pixelFormat.rawValue)"
            )
        }
        return tex
    }

    func recycle(_ texture: any MTLTexture) {
        let key = ScratchTextureKey(
            width: texture.width,
            height: texture.height,
            pixelFormat: texture.pixelFormat,
            storageMode: texture.storageMode,
            usageRaw: texture.usage.rawValue
        )
        lock.lock()
        var bucket = available[key] ?? []
        if bucket.count < maxPerKey {
            bucket.append(texture)
            available[key] = bucket
        }
        lock.unlock()
    }
}

// MARK: - Metal Render Engine

/// GPU-accelerated Metal compute rendering engine implementing Koma's Section 4.3 pipeline.
///
/// Compiles bundled `.metal` shader sources at runtime via `MTLDevice.makeLibrary(source:options:)`
/// so full Xcode / `xcrun metal` is not required.
public final class MetalRenderEngine: @unchecked Sendable {
    public let device: any MTLDevice
    public let commandQueue: any MTLCommandQueue
    public let lutRegistry: LutRegistry

    // Compute pipeline states
    private let gradePSO: any MTLComputePipelineState
    private let detailDownsamplePSO: any MTLComputePipelineState
    private let detailBilateralPSO: any MTLComputePipelineState
    private let detailClarityOnlyPSO: any MTLComputePipelineState
    private let detailExtractLumaPSO: any MTLComputePipelineState
    private let detailGaussHPSO: any MTLComputePipelineState
    private let detailSharpenCombinePSO: any MTLComputePipelineState
    private let finishPSO: any MTLComputePipelineState
    private let histogramPSO: any MTLComputePipelineState
    private let downsampleRGBPSO: any MTLComputePipelineState

    // Dummy fallback textures for optional stages
    private let dummyLUTTexture: any MTLTexture
    private let dummyCurveTexture: any MTLTexture

    // Thread-safe caches & scratch pool
    private let cacheLock = NSLock()
    private var lutTextureCache: [String: (lut: CubeLUT, texture: any MTLTexture)] = [:]
    private var curveTextureCache: (settings: ToneCurveSettings, texture: any MTLTexture)?
    private let scratchPool: ScratchTexturePool

    public init(
        device: (any MTLDevice)? = nil,
        lutRegistry: LutRegistry = LutRegistry()
    ) throws {
        guard let resolvedDevice = device ?? MTLCreateSystemDefaultDevice() else {
            throw KomaMetalError.metalDeviceUnavailable
        }
        guard let queue = resolvedDevice.makeCommandQueue() else {
            throw KomaMetalError.commandQueueUnavailable
        }
        self.device = resolvedDevice
        self.commandQueue = queue
        self.lutRegistry = lutRegistry
        self.scratchPool = ScratchTexturePool(device: resolvedDevice)

        // Load and compile bundled .metal sources into a single MTLLibrary
        let combinedSource = try Self.loadCombinedShaderSource()
        let compileOptions = MTLCompileOptions()
        if #available(macOS 15.0, *) {
            compileOptions.mathMode = .safe
        }
        let library: any MTLLibrary
        do {
            library = try resolvedDevice.makeLibrary(source: combinedSource, options: compileOptions)
        } catch {
            throw KomaMetalError.shaderCompilationFailed("\(error)")
        }

        func makePSO(_ name: String) throws -> any MTLComputePipelineState {
            guard let fn = library.makeFunction(name: name) else {
                throw KomaMetalError.pipelineCreationFailed("Missing MSL kernel function '\(name)'.")
            }
            do {
                return try resolvedDevice.makeComputePipelineState(function: fn)
            } catch {
                throw KomaMetalError.pipelineCreationFailed("Failed to build pipeline '\(name)': \(error)")
            }
        }

        self.gradePSO = try makePSO("koma_grade_kernel")
        self.detailDownsamplePSO = try makePSO("koma_detail_downsample_luma")
        self.detailBilateralPSO = try makePSO("koma_detail_bilateral")
        self.detailClarityOnlyPSO = try makePSO("koma_detail_apply_clarity_only")
        self.detailExtractLumaPSO = try makePSO("koma_detail_extract_luma")
        self.detailGaussHPSO = try makePSO("koma_detail_gauss_h")
        self.detailSharpenCombinePSO = try makePSO("koma_detail_sharpen_combine")
        self.finishPSO = try makePSO("koma_finish_kernel")
        self.histogramPSO = try makePSO("koma_histogram_kernel")
        self.downsampleRGBPSO = try makePSO("koma_downsample_rgb_kernel")

        // Pre-allocate tiny fallback textures so Metal shader bindings are always valid
        let identityLUT = try CubeLUT.identity(size: 2)
        self.dummyLUTTexture = try Self.uploadLUTTexture(lut: identityLUT, device: resolvedDevice)
        let identityCurve = SplineLUT.buildToneCurveTable(curve: ToneCurveSettings(), size: 16)
        self.dummyCurveTexture = try Self.uploadCurveTexture(table: identityCurve, width: 16, device: resolvedDevice)
    }

    // MARK: - Public Rendering API

    /// Compute exact output dimensions after Stage 7 Geometry (rotate90, straighten inscribed rect, crop).
    public static func outputDimensions(
        sourceWidth: Int,
        sourceHeight: Int,
        geometry: GeometrySettings,
        maxLongEdge: Int? = nil
    ) -> (width: Int, height: Int) {
        let layout = GeometryLayout.compute(
            sourceWidth: sourceWidth,
            sourceHeight: sourceHeight,
            geometry: geometry,
            maxLongEdge: maxLongEdge
        )
        return (layout.outWidth, layout.outHeight)
    }

    /// Execute the full deterministic GPU pipeline (Passes 1–4) on an `rgba16Float` Extended Linear Display P3 texture.
    public func render(
        sourceTexture: any MTLTexture,
        recipe: EditRecipe,
        options: RenderOptions = RenderOptions()
    ) throws -> RenderedImage {
        guard sourceTexture.width > 0 && sourceTexture.height > 0 else {
            throw KomaMetalError.invalidInputTexture("Source texture has zero dimensions.")
        }

        let srcW = sourceTexture.width
        let srcH = sourceTexture.height

        // Resolve optional 3D LUT texture (gracefully renders neutral if profile has not been imported yet)
        let lutEntry: (lut: CubeLUT, texture: any MTLTexture)?
        if let profileId = recipe.filmSim.profileId,
           !profileId.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
           recipe.filmSim.strength > 1e-6
        {
            lutEntry = try cachedLUTTextureIfAvailable(for: profileId)
        } else {
            lutEntry = nil
        }

        // Resolve optional tone curve 1024x4 texture
        let curveTexture: any MTLTexture
        if !recipe.toneCurve.isIdentity {
            curveTexture = try cachedCurveTexture(for: recipe.toneCurve)
        } else {
            curveTexture = dummyCurveTexture
        }

        // Prepare uniforms & output layout
        var gradeUniforms = GradeUniforms.make(recipe: recipe, lut: lutEntry?.lut)
        let hasClarity = abs(recipe.detail.clarity) > 1e-6
        let hasSharpening = recipe.detail.sharpening > 1e-6
        let needsDetailPass = hasClarity || hasSharpening
        var detailUniforms = DetailUniforms.make(detail: recipe.detail, width: srcW, height: srcH)

        let layout = GeometryLayout.compute(
            sourceWidth: srcW,
            sourceHeight: srcH,
            geometry: recipe.geometry,
            maxLongEdge: options.maxLongEdge
        )
        var finishUniforms = FinishUniforms.make(
            layout: layout,
            detail: recipe.detail,
            geometry: recipe.geometry,
            options: options
        )

        // Allocate output texture (shared storage for zero-copy Apple Silicon CPU readback / ImageIO export)
        let outputDesc = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: options.pixelFormat.metalPixelFormat,
            width: layout.outWidth,
            height: layout.outHeight,
            mipmapped: false
        )
        outputDesc.storageMode = .shared
        outputDesc.usage = [.shaderRead, .shaderWrite]
        guard let outputTexture = device.makeTexture(descriptor: outputDesc) else {
            throw KomaMetalError.textureCreationFailed(
                width: layout.outWidth,
                height: layout.outHeight,
                format: options.pixelFormat.rawValue
            )
        }

        // Borrow transient GPU-private intermediate textures and recycle after completion
        var borrowedTextures: [any MTLTexture] = []
        defer {
            for tex in borrowedTextures {
                scratchPool.recycle(tex)
            }
        }

        let gradeOutTex = try scratchPool.borrow(
            width: srcW,
            height: srcH,
            pixelFormat: .rgba16Float,
            storageMode: .private,
            usage: [.shaderRead, .shaderWrite]
        )
        borrowedTextures.append(gradeOutTex)

        guard let commandBuffer = commandQueue.makeCommandBuffer() else {
            throw KomaMetalError.commandBufferFailed("Failed to create MTLCommandBuffer.")
        }

        // ---------------------------------------------------------------------
        // Pass 1: Fused Stages 1–5 (KomaGrade.metal)
        // ---------------------------------------------------------------------
        do {
            guard let enc = commandBuffer.makeComputeCommandEncoder() else {
                throw KomaMetalError.commandBufferFailed("Failed to create Pass 1 compute encoder.")
            }
            enc.setComputePipelineState(gradePSO)
            enc.setTexture(sourceTexture, index: 0)
            enc.setTexture(gradeOutTex, index: 1)
            enc.setTexture(lutEntry?.texture ?? dummyLUTTexture, index: 2)
            enc.setTexture(curveTexture, index: 3)
            enc.setBytes(&gradeUniforms, length: MemoryLayout<GradeUniforms>.stride, index: 0)
            dispatch2D(encoder: enc, pipeline: gradePSO, width: srcW, height: srcH)
            enc.endEncoding()
        }

        // ---------------------------------------------------------------------
        // Pass 2: Conditional Detail (Clarity / X-Trans-Safe Sharpening)
        // ---------------------------------------------------------------------
        var finishInputTex: any MTLTexture = gradeOutTex

        if needsDetailPass {
            let detailOutTex = try scratchPool.borrow(
                width: srcW,
                height: srcH,
                pixelFormat: .rgba16Float,
                storageMode: .private,
                usage: [.shaderRead, .shaderWrite]
            )
            borrowedTextures.append(detailOutTex)

            var baseSmallTex: any MTLTexture = dummyCurveTexture // placeholder if !hasClarity
            if hasClarity {
                let smallW = max(16, srcW / 4)
                let smallH = max(16, srcH / 4)
                let smallLuma = try scratchPool.borrow(
                    width: smallW,
                    height: smallH,
                    pixelFormat: .r16Float,
                    storageMode: .private,
                    usage: [.shaderRead, .shaderWrite]
                )
                let baseSmall = try scratchPool.borrow(
                    width: smallW,
                    height: smallH,
                    pixelFormat: .r16Float,
                    storageMode: .private,
                    usage: [.shaderRead, .shaderWrite]
                )
                borrowedTextures.append(smallLuma)
                borrowedTextures.append(baseSmall)
                baseSmallTex = baseSmall

                guard let enc = commandBuffer.makeComputeCommandEncoder() else {
                    throw KomaMetalError.commandBufferFailed("Failed to create Clarity compute encoder.")
                }
                enc.setComputePipelineState(detailDownsamplePSO)
                enc.setTexture(gradeOutTex, index: 0)
                enc.setTexture(smallLuma, index: 1)
                dispatch2D(encoder: enc, pipeline: detailDownsamplePSO, width: smallW, height: smallH)

                enc.setComputePipelineState(detailBilateralPSO)
                enc.setTexture(smallLuma, index: 0)
                enc.setTexture(baseSmall, index: 1)
                enc.setBytes(&detailUniforms, length: MemoryLayout<DetailUniforms>.stride, index: 0)
                dispatch2D(encoder: enc, pipeline: detailBilateralPSO, width: smallW, height: smallH)
                enc.endEncoding()
            }

            if hasSharpening {
                let lumaMid = try scratchPool.borrow(
                    width: srcW,
                    height: srcH,
                    pixelFormat: .r16Float,
                    storageMode: .private,
                    usage: [.shaderRead, .shaderWrite]
                )
                let lumaBlurH = try scratchPool.borrow(
                    width: srcW,
                    height: srcH,
                    pixelFormat: .r16Float,
                    storageMode: .private,
                    usage: [.shaderRead, .shaderWrite]
                )
                borrowedTextures.append(lumaMid)
                borrowedTextures.append(lumaBlurH)

                guard let enc = commandBuffer.makeComputeCommandEncoder() else {
                    throw KomaMetalError.commandBufferFailed("Failed to create Sharpen compute encoder.")
                }
                // Extract luminance (+ Clarity if enabled)
                enc.setComputePipelineState(detailExtractLumaPSO)
                enc.setTexture(gradeOutTex, index: 0)
                enc.setTexture(baseSmallTex, index: 1)
                enc.setTexture(lumaMid, index: 2)
                enc.setBytes(&detailUniforms, length: MemoryLayout<DetailUniforms>.stride, index: 0)
                dispatch2D(encoder: enc, pipeline: detailExtractLumaPSO, width: srcW, height: srcH)

                // Horizontal 1D Gaussian blur
                enc.setComputePipelineState(detailGaussHPSO)
                enc.setTexture(lumaMid, index: 0)
                enc.setTexture(lumaBlurH, index: 1)
                enc.setBytes(&detailUniforms, length: MemoryLayout<DetailUniforms>.stride, index: 0)
                dispatch2D(encoder: enc, pipeline: detailGaussHPSO, width: srcW, height: srcH)

                // Fused vertical 1D Gaussian + X-Trans-safe unsharp mask + RGB reconstruction
                enc.setComputePipelineState(detailSharpenCombinePSO)
                enc.setTexture(gradeOutTex, index: 0)
                enc.setTexture(lumaMid, index: 1)
                enc.setTexture(lumaBlurH, index: 2)
                enc.setTexture(detailOutTex, index: 3)
                enc.setBytes(&detailUniforms, length: MemoryLayout<DetailUniforms>.stride, index: 0)
                dispatch2D(encoder: enc, pipeline: detailSharpenCombinePSO, width: srcW, height: srcH)
                enc.endEncoding()
            } else {
                // Clarity only (no sharpening)
                guard let enc = commandBuffer.makeComputeCommandEncoder() else {
                    throw KomaMetalError.commandBufferFailed("Failed to create Clarity-only compute encoder.")
                }
                enc.setComputePipelineState(detailClarityOnlyPSO)
                enc.setTexture(gradeOutTex, index: 0)
                enc.setTexture(baseSmallTex, index: 1)
                enc.setTexture(detailOutTex, index: 2)
                enc.setBytes(&detailUniforms, length: MemoryLayout<DetailUniforms>.stride, index: 0)
                dispatch2D(encoder: enc, pipeline: detailClarityOnlyPSO, width: srcW, height: srcH)
                enc.endEncoding()
            }

            finishInputTex = detailOutTex
        }

        // ---------------------------------------------------------------------
        // Pass 3: Fused Grain + Vignette + Geometry + Output Transform
        // ---------------------------------------------------------------------
        do {
            guard let enc = commandBuffer.makeComputeCommandEncoder() else {
                throw KomaMetalError.commandBufferFailed("Failed to create Pass 3 compute encoder.")
            }
            enc.setComputePipelineState(finishPSO)
            enc.setTexture(finishInputTex, index: 0)
            enc.setTexture(outputTexture, index: 1)
            enc.setBytes(&finishUniforms, length: MemoryLayout<FinishUniforms>.stride, index: 0)
            dispatch2D(encoder: enc, pipeline: finishPSO, width: layout.outWidth, height: layout.outHeight)
            enc.endEncoding()
        }

        // ---------------------------------------------------------------------
        // Pass 4: Optional GPU 256-Bin Histogram & Clipping Counters
        // ---------------------------------------------------------------------
        var histBuffer: (any MTLBuffer)?
        if options.computeHistogram {
            let bufLen = Self.histogramBufferElementCount * MemoryLayout<UInt32>.stride
            guard let buf = device.makeBuffer(length: bufLen, options: .storageModeShared) else {
                throw KomaMetalError.commandBufferFailed("Failed to allocate GPU histogram buffer.")
            }
            memset(buf.contents(), 0, bufLen)
            histBuffer = buf

            guard let enc = commandBuffer.makeComputeCommandEncoder() else {
                throw KomaMetalError.commandBufferFailed("Failed to create Pass 4 histogram encoder.")
            }
            encodeHistogram(encoder: enc, texture: outputTexture, buffer: buf)
            enc.endEncoding()
        }

        commandBuffer.commit()
        commandBuffer.waitUntilCompleted()

        if let error = commandBuffer.error {
            throw KomaMetalError.commandBufferFailed("\(error)")
        }

        let histogramResult: GPUHistogramResult? = histBuffer.map {
            Self.parseHistogramBuffer($0, width: layout.outWidth, height: layout.outHeight)
        }

        return RenderedImage(
            texture: outputTexture,
            colorSpace: options.outputColorSpace,
            pixelFormat: options.pixelFormat,
            histogram: histogramResult
        )
    }

    /// Evaluate Stages 1–7 in Extended Linear Display P3 (`rgba16Float`) without highlight rolloff or gamma encoding.
    ///
    /// Useful for EDR output, verifying `> 1.0` linear highlight headroom preservation, and per-stage parity testing.
    public func evaluateLinear(
        sourceTexture: any MTLTexture,
        recipe: EditRecipe
    ) throws -> RenderedImage {
        try render(
            sourceTexture: sourceTexture,
            recipe: recipe,
            options: RenderOptions(
                outputColorSpace: .edr,
                pixelFormat: .rgba16Float,
                applyHighlightRolloff: false,
                computeHistogram: false
            )
        )
    }

    /// Compute a standalone GPU 256-bin RGB + Luma histogram & clipping metrics on a display-encoded texture.
    public func computeHistogram(texture: any MTLTexture) throws -> GPUHistogramResult {
        guard texture.width > 0 && texture.height > 0 else {
            throw KomaMetalError.invalidInputTexture("Histogram texture has zero dimensions.")
        }
        let bufLen = Self.histogramBufferElementCount * MemoryLayout<UInt32>.stride
        guard let buf = device.makeBuffer(length: bufLen, options: .storageModeShared) else {
            throw KomaMetalError.commandBufferFailed("Failed to allocate GPU histogram buffer.")
        }
        memset(buf.contents(), 0, bufLen)

        guard let commandBuffer = commandQueue.makeCommandBuffer(),
              let enc = commandBuffer.makeComputeCommandEncoder()
        else {
            throw KomaMetalError.commandBufferFailed("Failed to create command buffer for histogram.")
        }
        encodeHistogram(encoder: enc, texture: texture, buffer: buf)
        enc.endEncoding()
        commandBuffer.commit()
        commandBuffer.waitUntilCompleted()

        if let error = commandBuffer.error {
            throw KomaMetalError.commandBufferFailed("\(error)")
        }

        return Self.parseHistogramBuffer(buf, width: texture.width, height: texture.height)
    }

    /// Upload tightly packed RGBA float32 values (`width * height * 4`) to an `rgba16Float` Extended Linear Display P3 texture.
    public func makeLinearTexture(
        width: Int,
        height: Int,
        rgbaFloat32: [Float]
    ) throws -> any MTLTexture {
        let expected = width * height * 4
        guard width > 0, height > 0, rgbaFloat32.count == expected else {
            throw KomaMetalError.invalidInputTexture(
                "Expected \(expected) floats for \(width)x\(height) RGBA texture, got \(rgbaFloat32.count)."
            )
        }
        let halfBits = RenderedImage.convertFloat32ToFloat16Bits(rgbaFloat32)
        let desc = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .rgba16Float,
            width: width,
            height: height,
            mipmapped: false
        )
        desc.storageMode = .shared
        desc.usage = [.shaderRead]
        guard let tex = device.makeTexture(descriptor: desc) else {
            throw KomaMetalError.textureCreationFailed(width: width, height: height, format: "rgba16Float")
        }
        let region = MTLRegionMake2D(0, 0, width, height)
        halfBits.withUnsafeBytes { ptr in
            if let base = ptr.baseAddress {
                tex.replace(region: region, mipmapLevel: 0, withBytes: base, bytesPerRow: width * 8)
            }
        }
        return tex
    }

    /// Fast GPU downsample to a small `rgba8Unorm` buffer (`maxLongEdge`, e.g., 96px) for dominant color k-means.
    public func downsampleToRGBA8(
        texture: any MTLTexture,
        maxLongEdge: Int = 96
    ) throws -> (width: Int, height: Int, rgba8: [UInt8]) {
        let srcW = texture.width
        let srcH = texture.height
        guard srcW > 0, srcH > 0 else {
            return (0, 0, [])
        }

        let longEdge = max(srcW, srcH)
        let scale = min(1.0, Double(max(1, maxLongEdge)) / Double(longEdge))
        let dstW = max(1, Int((Double(srcW) * scale).rounded()))
        let dstH = max(1, Int((Double(srcH) * scale).rounded()))

        let desc = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .rgba8Unorm,
            width: dstW,
            height: dstH,
            mipmapped: false
        )
        desc.storageMode = .shared
        desc.usage = [.shaderWrite]
        guard let dstTex = device.makeTexture(descriptor: desc) else {
            throw KomaMetalError.textureCreationFailed(width: dstW, height: dstH, format: "rgba8Unorm")
        }

        guard let commandBuffer = commandQueue.makeCommandBuffer(),
              let enc = commandBuffer.makeComputeCommandEncoder()
        else {
            throw KomaMetalError.commandBufferFailed("Failed to create downsample command buffer.")
        }
        enc.setComputePipelineState(downsampleRGBPSO)
        enc.setTexture(texture, index: 0)
        enc.setTexture(dstTex, index: 1)
        dispatch2D(encoder: enc, pipeline: downsampleRGBPSO, width: dstW, height: dstH)
        enc.endEncoding()
        commandBuffer.commit()
        commandBuffer.waitUntilCompleted()

        if let error = commandBuffer.error {
            throw KomaMetalError.commandBufferFailed("\(error)")
        }

        var bytes = [UInt8](repeating: 0, count: dstW * dstH * 4)
        let region = MTLRegionMake2D(0, 0, dstW, dstH)
        bytes.withUnsafeMutableBytes { ptr in
            if let base = ptr.baseAddress {
                dstTex.getBytes(base, bytesPerRow: dstW * 4, from: region, mipmapLevel: 0)
            }
        }
        return (dstW, dstH, bytes)
    }

    /// Clear cached GPU 3D LUT and tone curve textures (e.g., after reloading custom LUTs on disk).
    public func clearCaches() {
        cacheLock.lock()
        lutTextureCache.removeAll()
        curveTextureCache = nil
        cacheLock.unlock()
    }

    // MARK: - Private Helpers

    private static let histogramBufferElementCount = 5 * 256 + 2

    private func encodeHistogram(
        encoder: any MTLComputeCommandEncoder,
        texture: any MTLTexture,
        buffer: any MTLBuffer
    ) {
        encoder.setComputePipelineState(histogramPSO)
        encoder.setTexture(texture, index: 0)
        encoder.setBuffer(buffer, offset: 0, index: 0)
        let tgSize = MTLSize(width: 16, height: 16, depth: 1)
        let tgGrid = MTLSize(
            width: (texture.width + 15) / 16,
            height: (texture.height + 15) / 16,
            depth: 1
        )
        encoder.dispatchThreadgroups(tgGrid, threadsPerThreadgroup: tgSize)
    }

    private static func parseHistogramBuffer(
        _ buffer: any MTLBuffer,
        width: Int,
        height: Int
    ) -> GPUHistogramResult {
        let ptr = buffer.contents().bindMemory(to: UInt32.self, capacity: histogramBufferElementCount)
        var histR = [Int](repeating: 0, count: 256)
        var histG = [Int](repeating: 0, count: 256)
        var histB = [Int](repeating: 0, count: 256)
        var histLuma = [Int](repeating: 0, count: 256)

        var satWeightedSum = 0.0
        var totalSatPixels = 0
        for i in 0..<256 {
            histR[i] = Int(ptr[i])
            histG[i] = Int(ptr[256 + i])
            histB[i] = Int(ptr[512 + i])
            histLuma[i] = Int(ptr[768 + i])
            let satCount = Int(ptr[1024 + i])
            satWeightedSum += (Double(i) / 255.0) * Double(satCount)
            totalSatPixels += satCount
        }
        let shadowClips = Int(ptr[1280])
        let highlightClips = Int(ptr[1281])
        let meanSat = totalSatPixels > 0 ? (satWeightedSum / Double(totalSatPixels)) : 0.0

        return GPUHistogramResult(
            width: width,
            height: height,
            histogramR: histR,
            histogramG: histG,
            histogramB: histB,
            histogramLuma: histLuma,
            shadowClipCount: shadowClips,
            highlightClipCount: highlightClips,
            meanSaturation: meanSat
        )
    }

    private func dispatch2D(
        encoder: any MTLComputeCommandEncoder,
        pipeline: any MTLComputePipelineState,
        width: Int,
        height: Int
    ) {
        let w = min(16, pipeline.threadExecutionWidth)
        let h = max(1, min(16, pipeline.maxTotalThreadsPerThreadgroup / max(1, w)))
        let threadsPerGroup = MTLSize(width: w, height: h, depth: 1)
        let gridSize = MTLSize(width: width, height: height, depth: 1)
        encoder.dispatchThreads(gridSize, threadsPerThreadgroup: threadsPerGroup)
    }

    /// Clear uploaded 3D LUT GPU texture cache (call after importing or removing `.cube` LUTs).
    public func clearLUTCache() {
        cacheLock.lock()
        lutTextureCache.removeAll()
        cacheLock.unlock()
    }

    private func cachedLUTTextureIfAvailable(for profileId: String) throws -> (lut: CubeLUT, texture: any MTLTexture)? {
        let key = profileId.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        cacheLock.lock()
        if let hit = lutTextureCache[key] {
            cacheLock.unlock()
            return hit
        }
        cacheLock.unlock()

        let lut: CubeLUT
        do {
            lut = try lutRegistry.lut(for: profileId)
        } catch CubeLUTError.profileNotFound {
            // Gracefully render neutral when a sidecar references a LUT not yet imported on this machine.
            return nil
        } catch {
            throw KomaMetalError.lutLoadFailed("\(error)")
        }

        let texture = try Self.uploadLUTTexture(lut: lut, device: device)
        cacheLock.lock()
        lutTextureCache[key] = (lut, texture)
        cacheLock.unlock()
        return (lut, texture)
    }

    private func cachedCurveTexture(for settings: ToneCurveSettings) throws -> any MTLTexture {
        cacheLock.lock()
        if let hit = curveTextureCache, hit.settings == settings {
            cacheLock.unlock()
            return hit.texture
        }
        cacheLock.unlock()

        let table = SplineLUT.buildToneCurveTable(curve: settings, size: SplineLUT.defaultSize)
        let tex = try Self.uploadCurveTexture(table: table, width: SplineLUT.defaultSize, device: device)
        cacheLock.lock()
        curveTextureCache = (settings, tex)
        cacheLock.unlock()
        return tex
    }

    private static func uploadLUTTexture(lut: CubeLUT, device: any MTLDevice) throws -> any MTLTexture {
        let desc = MTLTextureDescriptor()
        desc.textureType = .type3D
        desc.pixelFormat = .rgba32Float
        desc.width = lut.size
        desc.height = lut.size
        desc.depth = lut.size
        desc.mipmapLevelCount = 1
        desc.storageMode = .shared
        desc.usage = [.shaderRead]

        guard let texture = device.makeTexture(descriptor: desc) else {
            throw KomaMetalError.textureCreationFailed(
                width: lut.size,
                height: lut.size,
                format: "3D rgba32Float"
            )
        }

        let bytesPerRow = lut.size * MemoryLayout<SIMD4<Float>>.stride
        let bytesPerImage = bytesPerRow * lut.size
        let region = MTLRegionMake3D(0, 0, 0, lut.size, lut.size, lut.size)
        lut.table.withUnsafeBytes { ptr in
            if let base = ptr.baseAddress {
                texture.replace(
                    region: region,
                    mipmapLevel: 0,
                    slice: 0,
                    withBytes: base,
                    bytesPerRow: bytesPerRow,
                    bytesPerImage: bytesPerImage
                )
            }
        }
        return texture
    }

    private static func uploadCurveTexture(
        table: [Float],
        width: Int,
        device: any MTLDevice
    ) throws -> any MTLTexture {
        let desc = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .r32Float,
            width: width,
            height: 4,
            mipmapped: false
        )
        desc.storageMode = .shared
        desc.usage = [.shaderRead]
        guard let texture = device.makeTexture(descriptor: desc) else {
            throw KomaMetalError.textureCreationFailed(width: width, height: 4, format: "r32Float")
        }
        let region = MTLRegionMake2D(0, 0, width, 4)
        table.withUnsafeBytes { ptr in
            if let base = ptr.baseAddress {
                texture.replace(
                    region: region,
                    mipmapLevel: 0,
                    withBytes: base,
                    bytesPerRow: width * MemoryLayout<Float>.stride
                )
            }
        }
        return texture
    }

    private static func loadCombinedShaderSource() throws -> String {
        let shaderNames = [
            "KomaCommon",
            "KomaGrade",
            "KomaDetail",
            "KomaFinish",
            "KomaHistogram",
        ]

        var parts: [String] = []
        parts.reserveCapacity(shaderNames.count)

        for (index, name) in shaderNames.enumerated() {
            guard let url = resolveShaderURL(name: name) else {
                throw KomaMetalError.shaderResourceNotFound("\(name).metal")
            }
            var source: String
            do {
                source = try String(contentsOf: url, encoding: .utf8)
            } catch {
                throw KomaMetalError.shaderResourceNotFound("\(name).metal (\(error))")
            }
            if index > 0 {
                // Strip local #include "KomaCommon.metal" when concatenating into one runtime compile unit
                source = source
                    .split(omittingEmptySubsequences: false, whereSeparator: \.isNewline)
                    .filter { !$0.trimmingCharacters(in: .whitespaces).hasPrefix("#include \"KomaCommon.metal\"") }
                    .joined(separator: "\n")
            }
            parts.append("// === \(name).metal ===\n\(source)")
        }

        return parts.joined(separator: "\n\n")
    }

    private static func resolveShaderURL(name: String) -> URL? {
        // 1. Check standalone `.app` bundle resources (`Contents/Resources/Shaders/` or copied SwiftPM bundle)
        if let mainRes = Bundle.main.resourceURL {
            let candidates = [
                mainRes.appendingPathComponent("Shaders/\(name).metal"),
                mainRes.appendingPathComponent("Koma_KomaMetal.bundle/Contents/Resources/Shaders/\(name).metal"),
                mainRes.appendingPathComponent("Koma_KomaMetal.bundle/Shaders/\(name).metal"),
            ]
            for candidate in candidates where FileManager.default.fileExists(atPath: candidate.path) {
                return candidate
            }
        }
        // 2. Check `../Resources/Shaders/` relative to executable (for `Contents/Helpers/koma-mcp` & `koma-cli`)
        if let execURL = Bundle.main.executableURL?.standardizedFileURL.resolvingSymlinksInPath() {
            let contentsDir = execURL.deletingLastPathComponent().deletingLastPathComponent()
            let candidates = [
                contentsDir.appendingPathComponent("Resources/Shaders/\(name).metal"),
                contentsDir.appendingPathComponent("Resources/Koma_KomaMetal.bundle/Contents/Resources/Shaders/\(name).metal"),
                contentsDir.appendingPathComponent("Resources/Koma_KomaMetal.bundle/Shaders/\(name).metal"),
            ]
            for candidate in candidates where FileManager.default.fileExists(atPath: candidate.path) {
                return candidate
            }
        }
        // 3. SwiftPM `Bundle.module` resource bundle (dev builds & `swift test`)
        if let url = Bundle.module.url(forResource: name, withExtension: "metal", subdirectory: "Shaders") {
            return url
        }
        if let url = Bundle.module.url(forResource: name, withExtension: "metal") {
            return url
        }
        // 4. Fallback relative to source path for dev environments
        let fallback = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent() // Pipeline/
            .deletingLastPathComponent() // KomaMetal/
            .appendingPathComponent("Shaders/\(name).metal")
        if FileManager.default.fileExists(atPath: fallback.path) {
            return fallback
        }
        return nil
    }
}
