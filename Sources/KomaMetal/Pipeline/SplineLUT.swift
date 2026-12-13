import Foundation
import KomaCore

/// Fritsch-Carlson monotonic cubic Hermite spline evaluator for Tone Curves.
///
/// Produces overshoot-free 1D `[0, 1]` LUTs suitable both for GPU texture upload
/// (`1024 x 4` `r32Float`: rows R, G, B, Master) and interactive UI curve rendering.
public enum SplineLUT: Sendable {
    public static let defaultSize: Int = 1024

    /// Return a linear identity ramp of `size` floats spanning `[0.0, 1.0]`.
    public static func identity(size: Int = defaultSize) -> [Float] {
        let n = max(2, size)
        let denom = Double(n - 1)
        var out = [Float](repeating: 0, count: n)
        for i in 0..<n {
            out[i] = Float(Double(i) / denom)
        }
        return out
    }

    /// Evaluate a Fritsch-Carlson monotonic cubic Hermite spline onto a `[0, 1]` 1D LUT of `size` samples.
    ///
    /// Matches `_eval_monotonic_spline_lut` from the Python reference implementation.
    public static func evaluate(points: [CurvePoint], size: Int = defaultSize) -> [Float] {
        let lutSize = max(2, size)
        guard !points.isEmpty else {
            return identity(size: lutSize)
        }

        let sorted = points.sorted { $0.x < $1.x }
        let n = sorted.count
        if n == 1 {
            let y = Float(min(max(sorted[0].y, 0.0), 1.0))
            return [Float](repeating: y, count: lutSize)
        }

        let xs = sorted.map(\.x)
        let ys = sorted.map(\.y)
        let denomGrid = Double(lutSize - 1)

        if n == 2 {
            var out = [Float](repeating: 0, count: lutSize)
            let dx = max(xs[1] - xs[0], 1e-12)
            for i in 0..<lutSize {
                let gx = Double(i) / denomGrid
                let val: Double
                if gx <= xs[0] {
                    val = ys[0]
                } else if gx >= xs[1] {
                    val = ys[1]
                } else {
                    let t = (gx - xs[0]) / dx
                    val = ys[0] + (ys[1] - ys[0]) * t
                }
                out[i] = Float(min(max(val, 0.0), 1.0))
            }
            return out
        }

        // Compute interval widths h[i] and secant slopes delta[i]
        var h = [Double](repeating: 0, count: n - 1)
        var delta = [Double](repeating: 0, count: n - 1)
        for i in 0..<(n - 1) {
            h[i] = xs[i + 1] - xs[i]
            delta[i] = (ys[i + 1] - ys[i]) / max(h[i], 1e-12)
        }

        // Initialize tangents
        var m = [Double](repeating: 0, count: n)
        m[0] = delta[0]
        m[n - 1] = delta[n - 2]
        for i in 1..<(n - 1) {
            if delta[i - 1] * delta[i] <= 0.0 {
                m[i] = 0.0
            } else {
                m[i] = 0.5 * (delta[i - 1] + delta[i])
            }
        }

        // Fritsch-Carlson monotonicity clamping to prevent overshoot
        for i in 0..<(n - 1) {
            if abs(delta[i]) < 1e-12 {
                m[i] = 0.0
                m[i + 1] = 0.0
            } else {
                let alpha = m[i] / delta[i]
                let beta = m[i + 1] / delta[i]
                let hyp = hypot(alpha, beta)
                if hyp > 3.0 {
                    let tau = 3.0 / hyp
                    m[i] = tau * alpha * delta[i]
                    m[i + 1] = tau * beta * delta[i]
                }
            }
        }

        // Evaluate cubic Hermite basis across uniform [0, 1] grid
        var out = [Float](repeating: 0, count: lutSize)
        var seg = 0
        for i in 0..<lutSize {
            let gx = Double(i) / denomGrid
            if gx <= xs[0] {
                out[i] = Float(min(max(ys[0], 0.0), 1.0))
                continue
            }
            if gx >= xs[n - 1] {
                out[i] = Float(min(max(ys[n - 1], 0.0), 1.0))
                continue
            }

            while seg < n - 2 && xs[seg + 1] <= gx {
                seg += 1
            }

            let dx = max(h[seg], 1e-12)
            let t = (gx - xs[seg]) / dx
            let t2 = t * t
            let t3 = t2 * t

            let h00 = 2.0 * t3 - 3.0 * t2 + 1.0
            let h10 = t3 - 2.0 * t2 + t
            let h01 = -2.0 * t3 + 3.0 * t2
            let h11 = t3 - t2

            let val = h00 * ys[seg]
                + h10 * dx * m[seg]
                + h01 * ys[seg + 1]
                + h11 * dx * m[seg + 1]
            out[i] = Float(min(max(val, 0.0), 1.0))
        }

        return out
    }

    /// Build a tightly packed `4 * size` table for GPU `r32Float` (`size x 4`) upload:
    ///   row 0 = R, row 1 = G, row 2 = B, row 3 = Master.
    public static func buildToneCurveTable(
        curve: ToneCurveSettings,
        size: Int = defaultSize
    ) -> [Float] {
        let lutSize = max(2, size)
        let idRamp = identity(size: lutSize)
        let rowR = isLinearCurve(curve.r) ? idRamp : evaluate(points: curve.r!, size: lutSize)
        let rowG = isLinearCurve(curve.g) ? idRamp : evaluate(points: curve.g!, size: lutSize)
        let rowB = isLinearCurve(curve.b) ? idRamp : evaluate(points: curve.b!, size: lutSize)
        let rowM = isLinearCurve(curve.master) ? idRamp : evaluate(points: curve.master, size: lutSize)

        var table = [Float]()
        table.reserveCapacity(lutSize * 4)
        table.append(contentsOf: rowR)
        table.append(contentsOf: rowG)
        table.append(contentsOf: rowB)
        table.append(contentsOf: rowM)
        return table
    }

    internal static func isLinearCurve(_ points: [CurvePoint]?) -> Bool {
        guard let points, !points.isEmpty else { return true }
        return points.allSatisfy { abs($0.x - $0.y) < 1e-6 }
    }
}
