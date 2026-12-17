import CoreGraphics
import Foundation
import KomaCore

/// Auto-detected orientation of a user-drawn Guided Upright reference line.
public enum GuidedLineOrientation: String, Codable, Hashable, Sendable {
    case vertical
    case horizontal
}

/// A user-drawn reference line in normalized `[0, 1]²` rotated-source coordinates
/// for interactive Guided Upright perspective correction.
public struct GuidedLine: Identifiable, Equatable, Hashable, Sendable {
    public let id: UUID
    public var start: CGPoint
    public var end: CGPoint

    public init(id: UUID = UUID(), start: CGPoint, end: CGPoint) {
        self.id = id
        self.start = start
        self.end = end
    }

    /// Automatically classifies a guide as `.vertical` if `|Δy| >= |Δx|`, else `.horizontal`.
    public var orientation: GuidedLineOrientation {
        abs(end.y - start.y) >= abs(end.x - start.x) ? .vertical : .horizontal
    }

    /// Euclidean length in normalized `[0, 1]²` space.
    public var length: Double {
        hypot(Double(end.x - start.x), Double(end.y - start.y))
    }
}

/// Solution returned by `GuidedPerspectiveSolver.solve(...)`.
public struct GuidedSolveResult: Equatable, Sendable {
    public let straightenDeg: Double
    public let perspectiveVertical: Double
    public let perspectiveHorizontal: Double
    /// Root-mean-square residual angular deviation from true vertical/horizontal in degrees.
    public let residualErrorDeg: Double
    /// Whether the solver received at least one valid non-degenerate guide line.
    public let didSolve: Bool

    public init(
        straightenDeg: Double,
        perspectiveVertical: Double,
        perspectiveHorizontal: Double,
        residualErrorDeg: Double,
        didSolve: Bool
    ) {
        self.straightenDeg = straightenDeg
        self.perspectiveVertical = perspectiveVertical
        self.perspectiveHorizontal = perspectiveHorizontal
        self.residualErrorDeg = residualErrorDeg
        self.didSolve = didSolve
    }
}

/// Fast pure-Swift Levenberg-Marquardt homography solver for interactive Guided Upright Lines.
///
/// Minimizes the true pixel-space angular deviation of each mapped guide line from exact
/// vertical (`Δx' = 0`) or horizontal (`Δy' = 0`):
/// - 1 line → solves `straightenDeg` only
/// - 2+ vertical lines → solves `straightenDeg` + `perspectiveVertical`
/// - 2+ horizontal lines → solves `straightenDeg` + `perspectiveHorizontal`
/// - Mixed vertical + horizontal lines → jointly solves `straightenDeg`, `perspectiveVertical`,
///   and `perspectiveHorizontal`
public enum GuidedPerspectiveSolver {
    public static func solve(
        lines: [GuidedLine],
        imageWidth: Int,
        imageHeight: Int,
        initial: GeometrySettings = GeometrySettings()
    ) -> GuidedSolveResult {
        let validLines = lines.filter { $0.length > 1e-3 }
        guard !validLines.isEmpty else {
            return GuidedSolveResult(
                straightenDeg: initial.straightenDeg,
                perspectiveVertical: initial.perspectiveVertical,
                perspectiveHorizontal: initial.perspectiveHorizontal,
                residualErrorDeg: 0.0,
                didSolve: false
            )
        }

        let w = Double(max(1, imageWidth))
        let h = Double(max(1, imageHeight))

        let vCount = validLines.filter { $0.orientation == .vertical }.count
        let hCount = validLines.filter { $0.orientation == .horizontal }.count

        // Determine active parameters (indices: 0 = straightenDeg, 1 = perspV, 2 = perspH)
        var activeParams: [Int] = [0]
        if vCount >= 2 && hCount == 0 {
            activeParams = [0, 1]
        } else if hCount >= 2 && vCount == 0 {
            activeParams = [0, 2]
        } else if vCount >= 1 && hCount >= 1 {
            activeParams = [0, 1, 2]
        }

        // Light Tikhonov regularization only when under-determined (1V + 1H -> 2 equations, 3 unknowns)
        let underDetermined = (validLines.count < activeParams.count)
        let regWeight = underDetermined ? 1e-4 : 0.0

        let params = [
            clamp(initial.straightenDeg, -45.0, 45.0),
            clamp(initial.perspectiveVertical, -100.0, 100.0),
            clamp(initial.perspectiveHorizontal, -100.0, 100.0),
        ]

        func geometryFor(_ p: [Double]) -> GeometrySettings {
            var g = initial
            g.straightenDeg = p[0]
            g.perspectiveVertical = p[1]
            g.perspectiveHorizontal = p[2]
            return g
        }

        /// Signed angular residual in radians for each guide line.
        func residuals(_ p: [Double]) -> [Double] {
            let g = geometryFor(p)
            // Use unscaled forward matrix directly so auto-crop zoom doesn't add staircase noise
            // to finite-difference derivatives (uniform isotropic zoom does not change line angles!).
            let fwd = PerspectiveTransform.unscaledForwardMatrix(
                width: imageWidth,
                height: imageHeight,
                geometry: g
            )

            var out: [Double] = []
            out.reserveCapacity(validLines.count)

            for line in validLines {
                let ndc0 = SIMD2<Double>(Double(line.start.x) * 2.0 - 1.0, Double(line.start.y) * 2.0 - 1.0)
                let ndc1 = SIMD2<Double>(Double(line.end.x) * 2.0 - 1.0, Double(line.end.y) * 2.0 - 1.0)
                guard let m0 = PerspectiveTransform.apply(fwd, to: ndc0),
                      let m1 = PerspectiveTransform.apply(fwd, to: ndc1)
                else {
                    out.append(.pi * 0.5)
                    continue
                }

                // True pixel-space displacement vector
                var dx = (m1.x - m0.x) * 0.5 * w
                var dy = (m1.y - m0.y) * 0.5 * h

                switch line.orientation {
                case .vertical:
                    if dy < 0 {
                        dx = -dx
                        dy = -dy
                    }
                    // Target: dx == 0, dy > 0
                    out.append(atan2(dx, max(dy, 1e-9)))
                case .horizontal:
                    if dx < 0 {
                        dx = -dx
                        dy = -dy
                    }
                    // Target: dy == 0, dx > 0
                    out.append(atan2(dy, max(dx, 1e-9)))
                }
            }
            return out
        }

        func cost(_ p: [Double], _ r: [Double]) -> Double {
            var sum = 0.0
            for v in r { sum += v * v }
            if regWeight > 0 {
                // Penalize unnecessary perspective warp slightly when under-determined
                sum += regWeight * ((p[1] / 100.0) * (p[1] / 100.0) + (p[2] / 100.0) * (p[2] / 100.0))
            }
            return 0.5 * sum
        }

        // Start from both current initial parameters and neutral (0, 0, 0), pick whichever gives lower residual.
        let candidates: [[Double]] = [
            [0.0, 0.0, 0.0],
            params,
        ]

        var bestParams = params
        var bestCost = Double.infinity

        for start in candidates {
            var cur = start
            var r = residuals(cur)
            var curCost = cost(cur, r)
            var lambda = 1e-3

            let n = activeParams.count
            let m = validLines.count
            let stepSizes = [0.02, 0.05, 0.05] // finite-difference step for [straighten, V, H]

            for _ in 0..<45 {
                if curCost < 1e-11 { break }

                // Central-difference Jacobian J (m × n)
                var jac = Array(repeating: Array(repeating: 0.0, count: n), count: m)
                for (col, pIdx) in activeParams.enumerated() {
                    let hStep = stepSizes[pIdx]
                    var pPlus = cur
                    var pMinus = cur
                    pPlus[pIdx] += hStep
                    pMinus[pIdx] -= hStep
                    let rPlus = residuals(pPlus)
                    let rMinus = residuals(pMinus)
                    let inv2h = 1.0 / (2.0 * hStep)
                    for row in 0..<m {
                        jac[row][col] = (rPlus[row] - rMinus[row]) * inv2h
                    }
                }

                // Normal equations: (J^T J + reg + lambda * diag) * delta = -(J^T r + regGrad)
                var jtj = Array(repeating: Array(repeating: 0.0, count: n), count: n)
                var jtr = Array(repeating: 0.0, count: n)
                for row in 0..<m {
                    for i in 0..<n {
                        jtr[i] += jac[row][i] * r[row]
                        for j in 0..<n {
                            jtj[i][j] += jac[row][i] * jac[row][j]
                        }
                    }
                }

                if regWeight > 0 {
                    for (i, pIdx) in activeParams.enumerated() where pIdx != 0 {
                        let scale = 1.0 / 10000.0
                        jtj[i][i] += regWeight * scale
                        jtr[i] += regWeight * cur[pIdx] * scale
                    }
                }

                var accepted = false
                for _ in 0..<10 {
                    var mat = jtj
                    for i in 0..<n {
                        mat[i][i] += lambda * max(jtj[i][i], 1e-6)
                    }
                    let rhs = jtr.map { -$0 }
                    guard let delta = solveLinearSystem(mat, rhs) else {
                        lambda *= 10.0
                        continue
                    }

                    var next = cur
                    for (i, pIdx) in activeParams.enumerated() {
                        next[pIdx] += delta[i]
                    }
                    next[0] = clamp(next[0], -45.0, 45.0)
                    next[1] = clamp(next[1], -100.0, 100.0)
                    next[2] = clamp(next[2], -100.0, 100.0)

                    let rNext = residuals(next)
                    let nextCost = cost(next, rNext)
                    if nextCost < curCost {
                        cur = next
                        r = rNext
                        curCost = nextCost
                        lambda = max(lambda * 0.3, 1e-8)
                        accepted = true
                        break
                    } else {
                        lambda = min(lambda * 5.0, 1e6)
                    }
                }

                if !accepted { break }
            }

            if curCost < bestCost {
                bestCost = curCost
                bestParams = cur
            }
        }

        // Compute final RMS angular residual in degrees using the full forward matrix
        let finalResiduals = residuals(bestParams)
        let meanSq = finalResiduals.reduce(0.0) { $0 + $1 * $1 } / Double(max(1, finalResiduals.count))
        let rmsDeg = sqrt(meanSq) * 180.0 / .pi

        // Round cleanly to 2 decimal places for crisp UI/JSON representation
        let solvedStraighten = (clamp(bestParams[0], -45.0, 45.0) * 100.0).rounded() / 100.0
        let solvedV = (clamp(bestParams[1], -100.0, 100.0) * 10.0).rounded() / 10.0
        let solvedH = (clamp(bestParams[2], -100.0, 100.0) * 10.0).rounded() / 10.0

        return GuidedSolveResult(
            straightenDeg: abs(solvedStraighten) < 0.01 ? 0.0 : solvedStraighten,
            perspectiveVertical: abs(solvedV) < 0.05 ? 0.0 : solvedV,
            perspectiveHorizontal: abs(solvedH) < 0.05 ? 0.0 : solvedH,
            residualErrorDeg: rmsDeg,
            didSolve: true
        )
    }

    // MARK: - Small Dense Gaussian Elimination (n <= 3)

    private static func solveLinearSystem(_ a: [[Double]], _ b: [Double]) -> [Double]? {
        let n = b.count
        var m = a
        var rhs = b

        for col in 0..<n {
            // Partial pivoting
            var pivotRow = col
            var maxVal = abs(m[col][col])
            for row in (col + 1)..<n {
                if abs(m[row][col]) > maxVal {
                    maxVal = abs(m[row][col])
                    pivotRow = row
                }
            }
            guard maxVal > 1e-14 else { return nil }
            if pivotRow != col {
                m.swapAt(col, pivotRow)
                rhs.swapAt(col, pivotRow)
            }

            let pivot = m[col][col]
            for row in (col + 1)..<n {
                let factor = m[row][col] / pivot
                for k in col..<n {
                    m[row][k] -= factor * m[col][k]
                }
                rhs[row] -= factor * rhs[col]
            }
        }

        var x = Array(repeating: 0.0, count: n)
        for row in stride(from: n - 1, through: 0, by: -1) {
            var sum = rhs[row]
            for k in (row + 1)..<n {
                sum -= m[row][k] * x[k]
            }
            x[row] = sum / m[row][row]
            if !x[row].isFinite { return nil }
        }
        return x
    }

    private static func clamp(_ v: Double, _ lo: Double, _ hi: Double) -> Double {
        min(max(v, lo), hi)
    }
}
