import CoreGraphics
import Foundation
import KomaCore
import simd

/// Pure-Swift 3×3 projective homography engine for Pass 3 GPU perspective correction,
/// exact auto-crop (`constrainCrop`), and Guided Upright Lines solving.
///
/// Coordinate conventions:
/// - Normalized device coordinates (NDC): `(u, v) ∈ [-1, 1]²`, with `(-1, -1)` at top-left
///   and `(+1, +1)` at bottom-right of the post-rotate90 frame `(rotWidth, rotHeight)`.
/// - Normalized image coordinates: `(x, y) ∈ [0, 1]²`, with `(0, 0)` at top-left
///   and `(1, 1)` at bottom-right.
/// - Forward homography `H_fwd` maps input (source rotated frame) → output (corrected frame).
/// - Inverse homography `H_inv` maps output → input, evaluated per pixel in `koma_finish_kernel`.
public enum PerspectiveTransform {
    /// Virtual camera focal length in longest-half-side isotropic units.
    /// Guarantees denominator `w > 0.7` across the entire `[-100, 100]` vertical/horizontal range
    /// for any image aspect ratio.
    public static let focalLength: Double = 2.0

    /// Maximum virtual tilt angle in degrees at ±100 vertical/horizontal slider extremes.
    public static let maxTiltDegrees: Double = 22.0

    /// Build the forward 3×3 homography `H_fwd` (NDC input → NDC output) and its exact inverse
    /// `H_inv` (NDC output → NDC input), along with the computed auto-crop zoom factor `autoZoom`.
    public static func matrices(
        width: Int,
        height: Int,
        geometry: GeometrySettings
    ) -> (forward: simd_double3x3, inverse: simd_double3x3, autoZoom: Double) {
        let unscaled = unscaledForwardMatrix(width: width, height: height, geometry: geometry)
        let unscaledInv = unscaled.inverse

        let autoZoom: Double
        if geometry.constrainCrop {
            autoZoom = computeAutoCropZoom(unscaledInverse: unscaledInv)
        } else {
            autoZoom = 1.0
        }

        let userScale = max(0.5, min(1.5, geometry.perspectiveScale / 100.0))
        let totalScale = autoZoom * userScale

        let scaleMat = simd_double3x3(diagonal: SIMD3<Double>(totalScale, totalScale, 1.0))
        let invScaleMat = simd_double3x3(diagonal: SIMD3<Double>(1.0 / totalScale, 1.0 / totalScale, 1.0))

        let forward = scaleMat * unscaled
        let inverse = unscaledInv * invScaleMat
        return (forward, inverse, autoZoom)
    }

    /// Return the 3 rows of the inverse 3×3 homography (NDC output → NDC input) packed into
    /// `SIMD4<Float>` uniforms (`xyz` = row entries, `w = 0`) for Pass 3 `FinishUniforms`.
    public static func inverseMatrixRows(
        width: Int,
        height: Int,
        geometry: GeometrySettings
    ) -> (SIMD4<Float>, SIMD4<Float>, SIMD4<Float>) {
        let (_, inv, _) = matrices(width: width, height: height, geometry: geometry)
        // simd_double3x3 is column-major: inv[col][row]
        let r0 = SIMD4<Float>(Float(inv[0][0]), Float(inv[1][0]), Float(inv[2][0]), 0.0)
        let r1 = SIMD4<Float>(Float(inv[0][1]), Float(inv[1][1]), Float(inv[2][1]), 0.0)
        let r2 = SIMD4<Float>(Float(inv[0][2]), Float(inv[1][2]), Float(inv[2][2]), 0.0)
        return (r0, r1, r2)
    }

    /// Forward-map a normalized `[0, 1]²` point from the rotated source frame to the corrected output frame.
    public static func forwardMap(
        normalizedPoint pt: CGPoint,
        width: Int,
        height: Int,
        geometry: GeometrySettings
    ) -> CGPoint? {
        let (fwd, _, _) = matrices(width: width, height: height, geometry: geometry)
        let ndc = SIMD2<Double>(pt.x * 2.0 - 1.0, pt.y * 2.0 - 1.0)
        guard let mapped = apply(fwd, to: ndc) else { return nil }
        return CGPoint(x: (mapped.x + 1.0) * 0.5, y: (mapped.y + 1.0) * 0.5)
    }

    /// Inverse-map a normalized `[0, 1]²` point from the corrected output frame back to the rotated source frame.
    public static func inverseMap(
        normalizedPoint pt: CGPoint,
        width: Int,
        height: Int,
        geometry: GeometrySettings
    ) -> CGPoint? {
        let (_, inv, _) = matrices(width: width, height: height, geometry: geometry)
        let ndc = SIMD2<Double>(pt.x * 2.0 - 1.0, pt.y * 2.0 - 1.0)
        guard let mapped = apply(inv, to: ndc) else { return nil }
        return CGPoint(x: (mapped.x + 1.0) * 0.5, y: (mapped.y + 1.0) * 0.5)
    }

    /// Forward-map an NDC `[-1, 1]²` point using the given geometry.
    public static func forwardMapNDC(
        _ ndc: SIMD2<Double>,
        width: Int,
        height: Int,
        geometry: GeometrySettings
    ) -> SIMD2<Double>? {
        let (fwd, _, _) = matrices(width: width, height: height, geometry: geometry)
        return apply(fwd, to: ndc)
    }

    /// Inverse-map an NDC `[-1, 1]²` point using the given geometry.
    public static func inverseMapNDC(
        _ ndc: SIMD2<Double>,
        width: Int,
        height: Int,
        geometry: GeometrySettings
    ) -> SIMD2<Double>? {
        let (_, inv, _) = matrices(width: width, height: height, geometry: geometry)
        return apply(inv, to: ndc)
    }

    // MARK: - Internal Homography Math

    /// Builds the unscaled forward homography (without `autoZoom` or `perspectiveScale`),
    /// composing:
    ///   NDC [-1, 1]² → isotropic coords → 3D pitch/yaw/roll projection → NDC → aspect stretch.
    internal static func unscaledForwardMatrix(
        width: Int,
        height: Int,
        geometry: GeometrySettings
    ) -> simd_double3x3 {
        let w = Double(max(1, width))
        let h = Double(max(1, height))
        let maxDim = max(w, h)
        // Isotropic scale factors with max(sx, sy) == 1.0 so pixel aspect is preserved
        // and coordinates stay strictly inside [-1, 1] for every aspect ratio.
        let sx = w / maxDim
        let sy = h / maxDim

        let toIso = simd_double3x3(diagonal: SIMD3<Double>(sx, sy, 1.0))
        let fromIso = simd_double3x3(diagonal: SIMD3<Double>(1.0 / sx, 1.0 / sy, 1.0))

        let tx = (geometry.perspectiveVertical / 100.0) * (maxTiltDegrees * .pi / 180.0)
        let ty = (geometry.perspectiveHorizontal / 100.0) * (maxTiltDegrees * .pi / 180.0)
        let tz = geometry.straightenDeg * .pi / 180.0

        // 3D rotation matrices (column-major in simd_double3x3)
        let cx = cos(tx), sxRot = sin(tx)
        let rx = simd_double3x3(
            SIMD3<Double>(1.0, 0.0, 0.0),
            SIMD3<Double>(0.0, cx, sxRot),
            SIMD3<Double>(0.0, -sxRot, cx)
        )

        let cy = cos(ty), syRot = sin(ty)
        let ry = simd_double3x3(
            SIMD3<Double>(cy, 0.0, -syRot),
            SIMD3<Double>(0.0, 1.0, 0.0),
            SIMD3<Double>(syRot, 0.0, cy)
        )

        let cz = cos(tz), szRot = sin(tz)
        // CW rotation in screen coordinates (x right, y down):
        // x' = cos(tz)*x - sin(tz)*y, y' = sin(tz)*x + cos(tz)*y
        // Matches Pass 3's Milestone 2 straighten sign convention identically.
        let rz = simd_double3x3(
            SIMD3<Double>(cz, szRot, 0.0),
            SIMD3<Double>(-szRot, cz, 0.0),
            SIMD3<Double>(0.0, 0.0, 1.0)
        )

        let rot = rz * ry * rx

        // Image plane centered at z = 0 viewed by pinhole camera at (0, 0, -f):
        // P' = R * (x, y, 0)^T, depth = f + P'.z, proj = f * (P'.x, P'.y) / (f + P'.z).
        // Dividing homogeneously by f yields:
        //   [ R00,    R01,    0 ]
        //   [ R10,    R11,    0 ]
        //   [ R20/f,  R21/f,  1 ]
        // Center (0, 0) is strictly fixed under all pitch/yaw/roll combinations.
        let invF = 1.0 / focalLength
        let proj = simd_double3x3(
            SIMD3<Double>(rot[0][0], rot[0][1], rot[0][2] * invF),
            SIMD3<Double>(rot[1][0], rot[1][1], rot[1][2] * invF),
            SIMD3<Double>(0.0, 0.0, 1.0)
        )

        // Area-preserving aspect stretch: k = 2^((aspect / 100) * 0.35)
        let k = pow(2.0, (geometry.perspectiveAspect / 100.0) * 0.35)
        let aspectMat = simd_double3x3(diagonal: SIMD3<Double>(k, 1.0 / k, 1.0))

        return aspectMat * fromIso * proj * toIso
    }

    /// Apply a 3×3 homography to a 2D point `(x, y)` in homogeneous coordinates.
    internal static func apply(_ m: simd_double3x3, to p: SIMD2<Double>) -> SIMD2<Double>? {
        let v = m * SIMD3<Double>(p.x, p.y, 1.0)
        guard v.z.isFinite, v.z > 1e-7 else { return nil }
        return SIMD2<Double>(v.x / v.z, v.y / v.z)
    }

    /// Computes the exact minimum zoom factor `z >= 1.0` via 28-iteration binary search
    /// so that all 4 output NDC corners `(±1, ±1)` inverse-map strictly inside `[-1, 1]²`.
    /// Because projective homographies preserve convexity, this guarantees zero blank
    /// corner triangles anywhere in the output frame.
    private static func computeAutoCropZoom(unscaledInverse inv: simd_double3x3) -> Double {
        let corners: [SIMD2<Double>] = [
            SIMD2<Double>(-1.0, -1.0),
            SIMD2<Double>( 1.0, -1.0),
            SIMD2<Double>( 1.0,  1.0),
            SIMD2<Double>(-1.0,  1.0),
        ]

        // Small safety margin inside [-1, 1] to prevent floating-point boundary flicker on GPU.
        let limit = 1.0 - 1e-6

        func isValid(zoom z: Double) -> Bool {
            let invZ = 1.0 / z
            for corner in corners {
                guard let src = apply(inv, to: corner * invZ) else { return false }
                if abs(src.x) > limit || abs(src.y) > limit {
                    return false
                }
            }
            return true
        }

        if isValid(zoom: 1.0) {
            return 1.0
        }

        var lo = 1.0
        var hi = 1.25
        while !isValid(zoom: hi) && hi < 32.0 {
            lo = hi
            hi *= 2.0
        }
        if !isValid(zoom: hi) {
            return hi
        }

        for _ in 0..<28 {
            let mid = 0.5 * (lo + hi)
            if isValid(zoom: mid) {
                hi = mid
            } else {
                lo = mid
            }
        }
        return hi
    }
}
