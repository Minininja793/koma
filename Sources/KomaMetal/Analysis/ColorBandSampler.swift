import CoreGraphics
import Foundation
import KomaCore
import Metal
import simd

/// Result of sampling a 5×5 neighborhood from a `.shared` Metal output texture
/// for the interactive Canvas Eyedropper (Targeted Adjustment Tool).
public struct SampledColorTarget: Equatable, Sendable {
    /// Display-encoded sRGB/P3 swatch RGB in `[0, 1]`.
    public let srgb: SIMD3<Float>
    /// Detected HLS hue in `[0, 360)`.
    public let hueDeg: Double
    /// Detected HLS saturation in `[0, 1]`.
    public let saturation: Double
    /// Detected HLS luminance in `[0, 1]`.
    public let luminance: Double
    /// Normalized multi-band weights summing to `1.0` across active bands (empty when `isNeutralGray`).
    public let bandWeights: [HSLBand: Double]
    /// Highest-weighted HSL band, if chromatic.
    public let primaryBand: HSLBand?
    /// True when the sampled area has negligible chroma (`saturation < 0.05`).
    public let isNeutralGray: Bool

    public init(
        srgb: SIMD3<Float>,
        hueDeg: Double,
        saturation: Double,
        luminance: Double,
        bandWeights: [HSLBand: Double],
        primaryBand: HSLBand?,
        isNeutralGray: Bool
    ) {
        self.srgb = srgb
        self.hueDeg = hueDeg
        self.saturation = saturation
        self.luminance = luminance
        self.bandWeights = bandWeights
        self.primaryBand = primaryBand
        self.isNeutralGray = isNeutralGray
    }
}

/// Zero-copy CPU color sampler aligned identically with Pass 1's 8-band HSL math in `KomaGrade.metal`.
public enum ColorBandSampler {
    /// Exact band order matching `KomaCommon.metal`.
    public static let orderedBands: [HSLBand] = [
        .red, .orange, .yellow, .green, .aqua, .blue, .purple, .magenta,
    ]

    /// Exact band centers (degrees in `[0, 360)`) matching `kHSLBandCenters` in `KomaCommon.metal`.
    public static let bandCenters: [Double] = [
        0.0, 30.0, 60.0, 120.0, 180.0, 235.0, 275.0, 320.0,
    ]

    /// Exact cosine² half-widths (degrees) matching `kHSLBandWidths` in `KomaCommon.metal`.
    public static let bandWidths: [Double] = [
        35.0, 30.0, 40.0, 55.0, 50.0, 45.0, 42.0, 42.0,
    ]

    /// Sample a 5×5 neighborhood directly from a `.shared` `MTLTexture` (`rgba16Float`,
    /// `rgba8Unorm`, or `bgra8Unorm`) at normalized image coordinates `(u, v) ∈ [0, 1]²`.
    ///
    /// - Parameters:
    ///   - texture: Zero-copy `.shared` Metal texture (`renderedAfterTexture`).
    ///   - normalizedPoint: `(u, v)` in `[0, 1]²` with `(0, 0)` at top-left.
    ///   - isLinear: Set `true` when sampling an Extended Linear (`edr`) `rgba16Float` texture
    ///     so linear values are display-encoded before HLS band analysis.
    public static func sample(
        texture: any MTLTexture,
        normalizedPoint pt: CGPoint,
        isLinear: Bool = false
    ) -> SampledColorTarget? {
        let w = texture.width
        let h = texture.height
        guard w > 0, h > 0 else { return nil }
        guard texture.storageMode == .shared || texture.storageMode == .managed else { return nil }

        let u = min(max(Double(pt.x), 0.0), 1.0)
        let v = min(max(Double(pt.y), 0.0), 1.0)
        let cx = min(max(Int((u * Double(w - 1)).rounded()), 0), w - 1)
        let cy = min(max(Int((v * Double(h - 1)).rounded()), 0), h - 1)

        let x0 = max(0, cx - 2)
        let y0 = max(0, cy - 2)
        let x1 = min(w - 1, cx + 2)
        let y1 = min(h - 1, cy + 2)
        let patchW = x1 - x0 + 1
        let patchH = y1 - y0 + 1
        let pixelCount = patchW * patchH
        let region = MTLRegionMake2D(x0, y0, patchW, patchH)

        var sumR: Double = 0
        var sumG: Double = 0
        var sumB: Double = 0

        switch texture.pixelFormat {
        case .rgba16Float:
            var raw = [UInt16](repeating: 0, count: pixelCount * 4)
            let bytesPerRow = patchW * 4 * MemoryLayout<UInt16>.stride
            raw.withUnsafeMutableBytes { buf in
                texture.getBytes(buf.baseAddress!, bytesPerRow: bytesPerRow, from: region, mipmapLevel: 0)
            }
            for i in 0..<pixelCount {
                let r = Double(Float(Float16(bitPattern: raw[i * 4 + 0])))
                let g = Double(Float(Float16(bitPattern: raw[i * 4 + 1])))
                let b = Double(Float(Float16(bitPattern: raw[i * 4 + 2])))
                sumR += r.isFinite ? r : 0
                sumG += g.isFinite ? g : 0
                sumB += b.isFinite ? b : 0
            }

        case .rgba8Unorm, .rgba8Unorm_srgb:
            var raw = [UInt8](repeating: 0, count: pixelCount * 4)
            let bytesPerRow = patchW * 4
            raw.withUnsafeMutableBytes { buf in
                texture.getBytes(buf.baseAddress!, bytesPerRow: bytesPerRow, from: region, mipmapLevel: 0)
            }
            let inv = 1.0 / 255.0
            for i in 0..<pixelCount {
                sumR += Double(raw[i * 4 + 0]) * inv
                sumG += Double(raw[i * 4 + 1]) * inv
                sumB += Double(raw[i * 4 + 2]) * inv
            }

        case .bgra8Unorm, .bgra8Unorm_srgb:
            var raw = [UInt8](repeating: 0, count: pixelCount * 4)
            let bytesPerRow = patchW * 4
            raw.withUnsafeMutableBytes { buf in
                texture.getBytes(buf.baseAddress!, bytesPerRow: bytesPerRow, from: region, mipmapLevel: 0)
            }
            let inv = 1.0 / 255.0
            for i in 0..<pixelCount {
                sumB += Double(raw[i * 4 + 0]) * inv
                sumG += Double(raw[i * 4 + 1]) * inv
                sumR += Double(raw[i * 4 + 2]) * inv
            }

        default:
            return nil
        }

        let invCount = 1.0 / Double(max(1, pixelCount))
        var r = sumR * invCount
        var g = sumG * invCount
        var b = sumB * invCount

        if isLinear {
            r = linearToSRGB(min(max(r, 0.0), 1.0))
            g = linearToSRGB(min(max(g, 0.0), 1.0))
            b = linearToSRGB(min(max(b, 0.0), 1.0))
        } else {
            r = min(max(r, 0.0), 1.0)
            g = min(max(g, 0.0), 1.0)
            b = min(max(b, 0.0), 1.0)
        }

        return sample(srgb: SIMD3<Float>(Float(r), Float(g), Float(b)))
    }

    /// Analyze a display-encoded `[0, 1]` sRGB/P3 color and compute smooth multi-band weights
    /// using the exact same RGB→HLS conversion and cosine² hue-band kernels as `KomaGrade.metal`.
    public static func sample(srgb rawRGB: SIMD3<Float>) -> SampledColorTarget {
        let r = min(max(Double(rawRGB.x), 0.0), 1.0)
        let g = min(max(Double(rawRGB.y), 0.0), 1.0)
        let b = min(max(Double(rawRGB.z), 0.0), 1.0)
        let clamped = SIMD3<Float>(Float(r), Float(g), Float(b))

        let (hue, light, sat) = rgbToHLS(r: r, g: g, b: b)

        if sat < 0.05 {
            return SampledColorTarget(
                srgb: clamped,
                hueDeg: hue,
                saturation: sat,
                luminance: light,
                bandWeights: [:],
                primaryBand: nil,
                isNeutralGray: true
            )
        }

        var rawWeights: [(HSLBand, Double)] = []
        var totalWeight = 0.0

        for idx in 0..<orderedBands.count {
            let center = bandCenters[idx]
            let width = bandWidths[idx]
            let raw = hue - center + 180.0
            let wrapped = raw - 360.0 * floor(raw / 360.0)
            let angDiff = abs(wrapped - 180.0)
            let normD = min(max(angDiff / width, 0.0), 1.0)
            let c = cos(normD * (Double.pi * 0.5))
            let w = c * c
            if w > 1e-4 {
                rawWeights.append((orderedBands[idx], w))
                totalWeight += w
            }
        }

        guard totalWeight > 1e-6 else {
            return SampledColorTarget(
                srgb: clamped,
                hueDeg: hue,
                saturation: sat,
                luminance: light,
                bandWeights: [:],
                primaryBand: nil,
                isNeutralGray: true
            )
        }

        // Keep significant bands (> 2% contribution) and normalize cleanly to sum = 1.0
        let filtered = rawWeights
            .map { ($0.0, $0.1 / totalWeight) }
            .filter { $0.1 >= 0.02 }
        let filteredSum = filtered.reduce(0.0) { $0 + $1.1 }

        var weights: [HSLBand: Double] = [:]
        var primaryBand: HSLBand?
        var primaryWeight = -1.0
        for (band, w) in filtered {
            let normW = w / max(filteredSum, 1e-9)
            weights[band] = normW
            if normW > primaryWeight {
                primaryWeight = normW
                primaryBand = band
            }
        }

        return SampledColorTarget(
            srgb: clamped,
            hueDeg: hue,
            saturation: sat,
            luminance: light,
            bandWeights: weights,
            primaryBand: primaryBand,
            isNeutralGray: false
        )
    }

    // MARK: - Helpers (exact mirror of KomaCommon.metal)

    private static func rgbToHLS(r: Double, g: Double, b: Double) -> (h: Double, l: Double, s: Double) {
        let vmax = max(r, max(g, b))
        let vmin = min(r, min(g, b))
        let delta = vmax - vmin
        let l = 0.5 * (vmax + vmin)

        if delta <= 1e-7 {
            return (0.0, l, 0.0)
        }

        let s = (l < 0.5)
            ? (delta / max(vmax + vmin, 1e-7))
            : (delta / max(2.0 - vmax - vmin, 1e-7))

        var h: Double
        if vmax == r {
            h = 60.0 * ((g - b) / delta)
            if h < 0.0 { h += 360.0 }
        } else if vmax == g {
            h = 60.0 * (2.0 + (b - r) / delta)
        } else {
            h = 60.0 * (4.0 + (r - g) / delta)
        }
        h = h - 360.0 * floor(h / 360.0)
        return (h, l, min(max(s, 0.0), 1.0))
    }

    private static func linearToSRGB(_ x: Double) -> Double {
        if x <= 0.0031308 {
            return x * 12.92
        }
        return 1.055 * pow(max(x, 1e-12), 1.0 / 2.4) - 0.055
    }
}
