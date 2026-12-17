import Foundation
import KomaCore
import simd

// MARK: - GPU Uniform Structs (exact byte layout match with KomaCommon.metal)

internal struct HSLBandUniform: Sendable {
    var hue: Float = 0.0
    var saturation: Float = 0.0
    var luminance: Float = 0.0
    var active: UInt32 = 0
}

internal struct GradeUniforms: Sendable {
    var wbGains: SIMD4<Float> = SIMD4<Float>(1, 1, 1, 0)

    var exposureMult: Float = 1.0
    var shadows: Float = 0.0
    var highlights: Float = 0.0
    var blacks: Float = 0.0

    var whites: Float = 0.0
    var contrast: Float = 0.0
    var hasExposure: UInt32 = 0
    var hasTone: UInt32 = 0

    var lutDomainMin: SIMD4<Float> = SIMD4<Float>(0, 0, 0, 0)
    var lutDomainMax: SIMD4<Float> = SIMD4<Float>(1, 1, 1, 2)

    var hasLUT: UInt32 = 0
    var hasColorStage: UInt32 = 0
    var hasToneCurve: UInt32 = 0
    var hasHSL: UInt32 = 0

    var colorChromeAmt: Float = 0.0
    var vibrance: Float = 0.0
    var saturation: Float = 0.0
    var toneCurveFlags: UInt32 = 0

    var lutInputSpace: UInt32 = 0
    var _gradePad0: UInt32 = 0
    var _gradePad1: UInt32 = 0
    var _gradePad2: UInt32 = 0

    var hslBands: (
        HSLBandUniform, HSLBandUniform, HSLBandUniform, HSLBandUniform,
        HSLBandUniform, HSLBandUniform, HSLBandUniform, HSLBandUniform
    ) = (
        HSLBandUniform(), HSLBandUniform(), HSLBandUniform(), HSLBandUniform(),
        HSLBandUniform(), HSLBandUniform(), HSLBandUniform(), HSLBandUniform()
    )

    static func make(recipe: EditRecipe, lut: CubeLUT?) -> GradeUniforms {
        var u = GradeUniforms()

        // Stage 1: White Balance & Fujifilm 2D R/B shift
        let wb = recipe.whiteBalance
        if abs(wb.tempShift) >= 1e-6 || abs(wb.tint) >= 1e-6 || wb.fujiWbR != 0 || wb.fujiWbB != 0 {
            let tempNorm = wb.tempShift / 4000.0
            let tintNorm = wb.tint / 100.0
            let fujiR = Double(wb.fujiWbR) * 0.022
            let fujiB = Double(wb.fujiWbB) * 0.022

            let gainR = exp(tempNorm * 0.42 + tintNorm * 0.12 + fujiR - fujiB * 0.35)
            let gainG = exp(-tintNorm * 0.24 - fujiR * 0.18 - fujiB * 0.12)
            let gainB = exp(-tempNorm * 0.48 + tintNorm * 0.12 + fujiB - fujiR * 0.35)

            let lumaScale = 0.22897 * gainR + 0.69174 * gainG + 0.07929 * gainB
            u.wbGains = SIMD4<Float>(
                Float(gainR / lumaScale),
                Float(gainG / lumaScale),
                Float(gainB / lumaScale),
                1.0
            )
        }

        // Stage 2: Exposure & Light / Tone
        let light = recipe.light
        if abs(light.exposure) > 1e-6 {
            u.exposureMult = Float(pow(2.0, light.exposure))
            u.hasExposure = 1
        }
        let hasTone = abs(light.highlights) > 1e-6
            || abs(light.shadows) > 1e-6
            || abs(light.whites) > 1e-6
            || abs(light.blacks) > 1e-6
            || abs(light.contrast) > 1e-6
        if hasTone {
            u.hasTone = 1
            u.shadows = Float((light.shadows / 100.0) * 0.42)
            u.highlights = Float((light.highlights / 100.0) * 0.36)
            u.blacks = Float((light.blacks / 100.0) * 0.22)
            u.whites = Float((light.whites / 100.0) * 0.25)
            u.contrast = Float(light.contrast / 100.0)
        }

        // Stage 3: Film Simulation 3D .cube LUT
        if let lut, recipe.filmSim.strength > 1e-6 {
            u.hasLUT = 1
            u.lutInputSpace = lut.inputSpace.gpuCode
            u.lutDomainMin = SIMD4<Float>(
                lut.domainMin.x, lut.domainMin.y, lut.domainMin.z, Float(recipe.filmSim.strength)
            )
            u.lutDomainMax = SIMD4<Float>(
                lut.domainMax.x, lut.domainMax.y, lut.domainMax.z, Float(lut.size)
            )
        }

        // Stage 4: Color Chrome, Vibrance, Saturation
        let color = recipe.color
        let ccAmt: Float
        switch color.colorChrome {
        case .off: ccAmt = 0.0
        case .weak: ccAmt = 0.24
        case .strong: ccAmt = 0.45
        }
        if color.colorChrome != .off || abs(color.vibrance) >= 1e-6 || abs(color.saturation) >= 1e-6 {
            u.hasColorStage = 1
            u.colorChromeAmt = ccAmt
            u.vibrance = Float(color.vibrance / 100.0)
            u.saturation = Float(color.saturation / 100.0)
        }

        // Stage 5a: Tone Curve flags (bit0=R, bit1=G, bit2=B, bit3=Master)
        if !recipe.toneCurve.isIdentity {
            var flags: UInt32 = 0
            if !SplineLUT.isLinearCurve(recipe.toneCurve.r) { flags |= 1 }
            if !SplineLUT.isLinearCurve(recipe.toneCurve.g) { flags |= 2 }
            if !SplineLUT.isLinearCurve(recipe.toneCurve.b) { flags |= 4 }
            if !SplineLUT.isLinearCurve(recipe.toneCurve.master) { flags |= 8 }
            if flags != 0 {
                u.hasToneCurve = 1
                u.toneCurveFlags = flags
            }
        }

        // Stage 5b: 8-Band HSL Color Mixer
        let orderedBands: [HSLBand] = [
            .red, .orange, .yellow, .green, .aqua, .blue, .purple, .magenta,
        ]
        var bandArray = [HSLBandUniform](repeating: HSLBandUniform(), count: 8)
        var anyHSL = false
        for (idx, band) in orderedBands.enumerated() {
            if let adj = recipe.hsl[band.rawValue], !adj.isNeutral {
                anyHSL = true
                bandArray[idx] = HSLBandUniform(
                    hue: Float((adj.hue / 100.0) * 30.0),
                    saturation: Float(adj.saturation / 100.0),
                    luminance: Float((adj.luminance / 100.0) * 0.35),
                    active: 1
                )
            }
        }
        if anyHSL {
            u.hasHSL = 1
            u.hslBands = (
                bandArray[0], bandArray[1], bandArray[2], bandArray[3],
                bandArray[4], bandArray[5], bandArray[6], bandArray[7]
            )
        }

        return u
    }
}

internal struct DetailUniforms: Sendable {
    var clarityAmt: Float = 0.0
    var sharpAmt: Float = 0.0
    var bilateralSigmaS: Float = 1.0
    var bilateralSigmaC: Float = 0.18

    var sharpSigma: Float = 0.85
    var sharpThreshold: Float = 0.012
    var sharpRamp: Float = 0.025
    var flags: UInt32 = 0

    static func make(detail: DetailSettings, width: Int, height: Int) -> DetailUniforms {
        let hasClarity = abs(detail.clarity) > 1e-6
        let hasSharpening = detail.sharpening > 1e-6
        let minDim = Double(min(width, height))
        let sigmaPx = max(3.0, minDim * 0.015)

        var flags: UInt32 = 0
        if hasClarity { flags |= 1 }
        if hasSharpening { flags |= 2 }

        return DetailUniforms(
            clarityAmt: Float((detail.clarity / 100.0) * 0.75),
            sharpAmt: Float((detail.sharpening / 100.0) * 1.15),
            bilateralSigmaS: Float(sigmaPx / 4.0),
            bilateralSigmaC: 0.18,
            sharpSigma: min(width, height) <= 1800 ? 0.85 : 1.15,
            sharpThreshold: 0.012,
            sharpRamp: 0.025,
            flags: flags
        )
    }
}

internal struct FinishUniforms: Sendable {
    var srcWidth: UInt32 = 1
    var srcHeight: UInt32 = 1
    var rotWidth: UInt32 = 1
    var rotHeight: UInt32 = 1

    var inscribedWidth: UInt32 = 1
    var inscribedHeight: UInt32 = 1
    var inscribedX0: UInt32 = 0
    var inscribedY0: UInt32 = 0

    var cropX0: UInt32 = 0
    var cropY0: UInt32 = 0
    var cropWidth: UInt32 = 1
    var cropHeight: UInt32 = 1

    var outWidth: UInt32 = 1
    var outHeight: UInt32 = 1
    var rotate90: UInt32 = 0
    var geomFlags: UInt32 = 0

    var cosTheta: Float = 1.0
    var sinTheta: Float = 0.0
    var grainAmp: Float = 0.0
    var grainSize: UInt32 = 0

    var vignetteAmt: Float = 0.0
    var grainSeed: UInt32 = 20261211
    var outputColorSpace: UInt32 = 0
    var applyRolloff: UInt32 = 1

    var perspInvRow0: SIMD4<Float> = SIMD4<Float>(1, 0, 0, 0)
    var perspInvRow1: SIMD4<Float> = SIMD4<Float>(0, 1, 0, 0)
    var perspInvRow2: SIMD4<Float> = SIMD4<Float>(0, 0, 1, 0)

    static func make(
        layout: GeometryLayout,
        detail: DetailSettings,
        geometry: GeometrySettings,
        options: RenderOptions
    ) -> FinishUniforms {
        let hasPerspective = geometry.hasPerspective
        let hasStraighten = !hasPerspective && abs(geometry.straightenDeg) > 1e-4
        let isResized = (layout.outWidth != layout.cropWidth) || (layout.outHeight != layout.cropHeight)
        let needsBicubic = hasPerspective || hasStraighten || isResized
        let isIdentity = geometry.isIdentity && !isResized
        let matteOutOfBounds = hasPerspective && (!geometry.constrainCrop || geometry.perspectiveScale < 99.99)

        var geomFlags: UInt32 = 0
        if geometry.flipH { geomFlags |= 1 }
        if geometry.flipV { geomFlags |= 2 }
        if hasStraighten { geomFlags |= 4 }
        if needsBicubic { geomFlags |= 8 }
        if isIdentity { geomFlags |= 16 }
        if hasPerspective { geomFlags |= 32 }
        if matteOutOfBounds { geomFlags |= 64 }

        let (invRow0, invRow1, invRow2): (SIMD4<Float>, SIMD4<Float>, SIMD4<Float>)
        if hasPerspective {
            (invRow0, invRow1, invRow2) = PerspectiveTransform.inverseMatrixRows(
                width: layout.rotWidth,
                height: layout.rotHeight,
                geometry: geometry
            )
        } else {
            invRow0 = SIMD4<Float>(1, 0, 0, 0)
            invRow1 = SIMD4<Float>(0, 1, 0, 0)
            invRow2 = SIMD4<Float>(0, 0, 1, 0)
        }

        let theta = geometry.straightenDeg * .pi / 180.0
        let csCode: UInt32
        switch options.outputColorSpace {
        case .displayP3: csCode = 0
        case .sRGB: csCode = 1
        case .edr: csCode = 2
        }

        return FinishUniforms(
            srcWidth: UInt32(layout.srcWidth),
            srcHeight: UInt32(layout.srcHeight),
            rotWidth: UInt32(layout.rotWidth),
            rotHeight: UInt32(layout.rotHeight),
            inscribedWidth: UInt32(layout.inscribedWidth),
            inscribedHeight: UInt32(layout.inscribedHeight),
            inscribedX0: UInt32(layout.inscribedX0),
            inscribedY0: UInt32(layout.inscribedY0),
            cropX0: UInt32(layout.cropX0),
            cropY0: UInt32(layout.cropY0),
            cropWidth: UInt32(layout.cropWidth),
            cropHeight: UInt32(layout.cropHeight),
            outWidth: UInt32(layout.outWidth),
            outHeight: UInt32(layout.outHeight),
            rotate90: UInt32(geometry.rotate90),
            geomFlags: geomFlags,
            cosTheta: Float(cos(theta)),
            sinTheta: Float(sin(theta)),
            grainAmp: detail.grainStrength > 1e-6 ? Float((detail.grainStrength / 100.0) * 0.065) : 0.0,
            grainSize: detail.grainSize == .coarse ? 1 : 0,
            vignetteAmt: abs(detail.vignette) > 1e-6 ? Float((detail.vignette / 100.0) * 0.75) : 0.0,
            grainSeed: 20261211,
            outputColorSpace: csCode,
            applyRolloff: options.applyHighlightRolloff ? 1 : 0,
            perspInvRow0: invRow0,
            perspInvRow1: invRow1,
            perspInvRow2: invRow2
        )
    }
}

// MARK: - Geometry Layout Math (Exact match with cpu_backend.py)

internal struct GeometryLayout: Sendable {
    let srcWidth: Int
    let srcHeight: Int
    let rotWidth: Int
    let rotHeight: Int
    let inscribedWidth: Int
    let inscribedHeight: Int
    let inscribedX0: Int
    let inscribedY0: Int
    let cropX0: Int
    let cropY0: Int
    let cropWidth: Int
    let cropHeight: Int
    let outWidth: Int
    let outHeight: Int

    /// Largest axis-aligned rectangle inside a rotated `w x h` frame (matches `_largest_rotated_rect`).
    static func largestRotatedRect(width w: Int, height h: Int, angleRad: Double) -> (Int, Int) {
        let sinA = abs(sin(angleRad))
        let cosA = abs(cos(angleRad))
        if sinA < 1e-6 {
            return (w, h)
        }
        let widthIsLonger = w >= h
        let sideLong = Double(widthIsLonger ? w : h)
        let sideShort = Double(widthIsLonger ? h : w)
        let wr: Double
        let hr: Double
        if sideShort <= 2.0 * sinA * cosA * sideLong || abs(sinA - cosA) < 1e-6 {
            let x = 0.5 * sideShort
            if widthIsLonger {
                wr = x / sinA
                hr = x / cosA
            } else {
                wr = x / cosA
                hr = x / sinA
            }
        } else {
            let cos2a = cosA * cosA - sinA * sinA
            wr = (Double(w) * cosA - Double(h) * sinA) / cos2a
            hr = (Double(h) * cosA - Double(w) * sinA) / cos2a
        }
        return (max(1, Int(floor(wr))), max(1, Int(floor(hr))))
    }

    static func compute(
        sourceWidth: Int,
        sourceHeight: Int,
        geometry: GeometrySettings,
        maxLongEdge: Int? = nil
    ) -> GeometryLayout {
        let w0 = max(1, sourceWidth)
        let h0 = max(1, sourceHeight)

        // 7a. Rotate 90°
        let rotW: Int
        let rotH: Int
        if geometry.rotate90 == 90 || geometry.rotate90 == 270 {
            rotW = h0
            rotH = w0
        } else {
            rotW = w0
            rotH = h0
        }

        // 7c. Straighten + inscribed rect (skipped when unified perspective homography handles auto-crop)
        let rw: Int
        let rh: Int
        let rx0: Int
        let ry0: Int
        if !geometry.hasPerspective && abs(geometry.straightenDeg) > 1e-4 {
            let (inW, inH) = largestRotatedRect(
                width: rotW,
                height: rotH,
                angleRad: geometry.straightenDeg * .pi / 180.0
            )
            rw = inW
            rh = inH
            rx0 = max(0, (rotW - rw) / 2)
            ry0 = max(0, (rotH - rh) / 2)
        } else {
            rw = rotW
            rh = rotH
            rx0 = 0
            ry0 = 0
        }

        // 7d. Normalized crop [x, y, w, h]
        let cx = geometry.crop.x
        let cy = geometry.crop.y
        let cw = geometry.crop.width
        let ch = geometry.crop.height
        let cropX0: Int
        let cropY0: Int
        let cropW: Int
        let cropH: Int
        if abs(cx) > 1e-6 || abs(cy) > 1e-6 || abs(cw - 1.0) > 1e-6 || abs(ch - 1.0) > 1e-6 {
            let x0 = max(0, min(rw - 1, Int((cx * Double(rw)).rounded())))
            let y0 = max(0, min(rh - 1, Int((cy * Double(rh)).rounded())))
            let x1 = max(x0 + 1, min(rw, Int(((cx + cw) * Double(rw)).rounded())))
            let y1 = max(y0 + 1, min(rh, Int(((cy + ch) * Double(rh)).rounded())))
            cropX0 = x0
            cropY0 = y0
            cropW = x1 - x0
            cropH = y1 - y0
        } else {
            cropX0 = 0
            cropY0 = 0
            cropW = rw
            cropH = rh
        }

        // Optional output resize (downscale only if maxLongEdge < current long edge)
        let outW: Int
        let outH: Int
        if let maxEdge = maxLongEdge, maxEdge > 0, max(cropW, cropH) > maxEdge {
            let scale = Double(maxEdge) / Double(max(cropW, cropH))
            outW = max(1, Int((Double(cropW) * scale).rounded()))
            outH = max(1, Int((Double(cropH) * scale).rounded()))
        } else {
            outW = cropW
            outH = cropH
        }

        return GeometryLayout(
            srcWidth: w0,
            srcHeight: h0,
            rotWidth: rotW,
            rotHeight: rotH,
            inscribedWidth: rw,
            inscribedHeight: rh,
            inscribedX0: rx0,
            inscribedY0: ry0,
            cropX0: cropX0,
            cropY0: cropY0,
            cropWidth: cropW,
            cropHeight: cropH,
            outWidth: outW,
            outHeight: outH
        )
    }
}
