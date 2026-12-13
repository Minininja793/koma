import KomaCore
import KomaMetal
import SwiftUI

/// Interactive RGB / Master Tone Curve editor backed directly by `KomaMetal.SplineLUT.evaluate(points:size:)`
/// so the displayed Fritsch-Carlson monotonic cubic Hermite spline matches the Metal shader 1:1.
struct ToneCurveEditorView: View {
    enum Channel: String, CaseIterable, Identifiable {
        case master = "RGB"
        case r = "R"
        case g = "G"
        case b = "B"

        var id: String { rawValue }

        var color: Color {
            switch self {
            case .master: return Color.white
            case .r: return Color(red: 0.95, green: 0.34, blue: 0.34)
            case .g: return Color(red: 0.32, green: 0.88, blue: 0.45)
            case .b: return Color(red: 0.36, green: 0.62, blue: 1.0)
            }
        }
    }

    let settings: ToneCurveSettings
    let histogram: GPUHistogramResult?
    var isProposalModified: Bool = false
    let onChanged: (ToneCurveSettings) -> Void
    let onEditingBegan: () -> Void
    let onEditingEnded: () -> Void

    @UIState private var selectedChannel: Channel = .master
    @UIState private var draggedPointIndex: Int?
    @UIState private var isDragging = false

    private var activePoints: [CurvePoint] {
        switch selectedChannel {
        case .master: return settings.master
        case .r: return settings.r ?? ToneCurveSettings.defaultLinearCurve
        case .g: return settings.g ?? ToneCurveSettings.defaultLinearCurve
        case .b: return settings.b ?? ToneCurveSettings.defaultLinearCurve
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            // Channel selector tabs + Reset
            HStack(spacing: 4) {
                ForEach(Channel.allCases) { ch in
                    let isSelected = (ch == selectedChannel)
                    let hasEdits = isChannelEdited(ch)
                    Button {
                        selectedChannel = ch
                    } label: {
                        HStack(spacing: 3) {
                            Circle()
                                .fill(ch.color)
                                .frame(width: 6, height: 6)
                            Text(ch.rawValue)
                                .font(.system(size: 10, weight: isSelected ? .bold : .medium))
                            if hasEdits {
                                Circle()
                                    .fill(KomaTheme.emerald)
                                    .frame(width: 4, height: 4)
                            }
                        }
                        .padding(.horizontal, 7)
                        .padding(.vertical, 3)
                        .foregroundStyle(isSelected ? KomaTheme.textPrimary : KomaTheme.textSecondary)
                        .background(
                            RoundedRectangle(cornerRadius: 4)
                                .fill(isSelected ? KomaTheme.controlBackground : Color.clear)
                        )
                        .overlay(
                            RoundedRectangle(cornerRadius: 4)
                                .strokeBorder(isSelected ? KomaTheme.strongHairline : Color.clear, lineWidth: 1)
                        )
                    }
                    .buttonStyle(.plain)
                }

                Spacer()

                Button("Reset") {
                    onEditingBegan()
                    updatePoints(ToneCurveSettings.defaultLinearCurve)
                    onEditingEnded()
                }
                .buttonStyle(.plain)
                .font(.system(size: 10, weight: .medium))
                .foregroundStyle(KomaTheme.textMuted)
                .help("Reset \(selectedChannel.rawValue) curve channel to linear")
            }

            // Interactive Spline Canvas
            GeometryReader { geo in
                let pad: CGFloat = 10
                let plotW = max(10, geo.size.width - pad * 2)
                let plotH = max(10, geo.size.height - pad * 2)

                ZStack {
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .fill(Color(hex: 0x161616))
                        .overlay(
                            RoundedRectangle(cornerRadius: 6, style: .continuous)
                                .strokeBorder(isProposalModified ? KomaTheme.amber.opacity(0.7) : KomaTheme.hairline, lineWidth: 1)
                        )

                    Canvas { ctx, sz in
                        let rect = CGRect(x: pad, y: pad, width: sz.width - pad * 2, height: sz.height - pad * 2)

                        // Subtle background luma histogram
                        if let hist = histogram {
                            let peak = Double(max(1, hist.histogramLuma[2..<254].max() ?? 1)) * 1.15
                            var histPath = Path()
                            histPath.move(to: CGPoint(x: rect.minX, y: rect.maxY))
                            for i in 0..<min(256, hist.histogramLuma.count) {
                                let x = rect.minX + rect.width * CGFloat(i) / 255.0
                                let y = rect.maxY - rect.height * CGFloat(min(1.0, Double(hist.histogramLuma[i]) / peak)) * 0.75
                                histPath.addLine(to: CGPoint(x: x, y: y))
                            }
                            histPath.addLine(to: CGPoint(x: rect.maxX, y: rect.maxY))
                            histPath.closeSubpath()
                            ctx.fill(histPath, with: .color(Color.white.opacity(0.07)))
                        }

                        // 4×4 grid lines
                        for i in 1...3 {
                            let fx = rect.minX + rect.width * CGFloat(i) / 4.0
                            let fy = rect.minY + rect.height * CGFloat(i) / 4.0
                            var vp = Path()
                            vp.move(to: CGPoint(x: fx, y: rect.minY))
                            vp.addLine(to: CGPoint(x: fx, y: rect.maxY))
                            ctx.stroke(vp, with: .color(Color.white.opacity(0.08)), lineWidth: 0.75)

                            var hp = Path()
                            hp.move(to: CGPoint(x: rect.minX, y: fy))
                            hp.addLine(to: CGPoint(x: rect.maxX, y: fy))
                            ctx.stroke(hp, with: .color(Color.white.opacity(0.08)), lineWidth: 0.75)
                        }

                        // Identity diagonal reference
                        var diag = Path()
                        diag.move(to: CGPoint(x: rect.minX, y: rect.maxY))
                        diag.addLine(to: CGPoint(x: rect.maxX, y: rect.minY))
                        ctx.stroke(diag, with: .color(Color.white.opacity(0.16)), style: StrokeStyle(lineWidth: 1, dash: [3, 3]))

                        // Faint inactive channel curves when viewing Master
                        if selectedChannel == .master {
                            for (pts, col) in [(settings.r, Channel.r.color), (settings.g, Channel.g.color), (settings.b, Channel.b.color)] {
                                if let pts, !pts.allSatisfy({ abs($0.x - $0.y) < 1e-5 }) {
                                    drawSpline(points: pts, in: rect, color: col.opacity(0.35), lineWidth: 1.0, ctx: &ctx)
                                }
                            }
                        }

                        // Active channel spline evaluated by KomaMetal.SplineLUT
                        drawSpline(points: activePoints, in: rect, color: selectedChannel.color, lineWidth: 2.0, ctx: &ctx)
                    }

                    // Control point handles
                    ForEach(Array(activePoints.enumerated()), id: \.offset) { idx, pt in
                        let px = pad + CGFloat(pt.x) * plotW
                        let py = pad + CGFloat(1.0 - pt.y) * plotH
                        let isInterior = idx > 0 && idx < activePoints.count - 1
                        Circle()
                            .fill(draggedPointIndex == idx ? KomaTheme.emerald : selectedChannel.color)
                            .frame(width: 9, height: 9)
                            .overlay(Circle().stroke(Color.black, lineWidth: 1.2))
                            .position(x: px, y: py)
                            .onTapGesture(count: 2) {
                                if isInterior {
                                    removePoint(at: idx)
                                }
                            }
                            .contextMenu {
                                if isInterior {
                                    Button("Remove Control Point") {
                                        removePoint(at: idx)
                                    }
                                }
                                Button("Reset Channel") {
                                    onEditingBegan()
                                    updatePoints(ToneCurveSettings.defaultLinearCurve)
                                    onEditingEnded()
                                }
                            }
                    }
                }
                .contentShape(Rectangle())
                .gesture(
                    DragGesture(minimumDistance: 0)
                        .onChanged { value in
                            let nx = max(0.0, min(1.0, Double((value.location.x - pad) / plotW)))
                            let ny = max(0.0, min(1.0, Double(1.0 - (value.location.y - pad) / plotH)))

                            if !isDragging {
                                isDragging = true
                                onEditingBegan()
                                // Hit-test existing points within 14pt
                                var pts = activePoints
                                if let hitIdx = findNearestPoint(to: value.location, in: CGSize(width: plotW, height: plotH), pad: pad) {
                                    draggedPointIndex = hitIdx
                                } else {
                                    // Add a new control point at click location (avoid exact duplicate X)
                                    let safeX = nudgeDistinctX(nx, existing: pts)
                                    let newPt = CurvePoint(x: safeX, y: ny)
                                    pts.append(newPt)
                                    pts.sort { $0.x < $1.x }
                                    draggedPointIndex = pts.firstIndex(of: newPt)
                                    updatePoints(pts)
                                }
                            }

                            guard let idx = draggedPointIndex else { return }
                            var pts = activePoints
                            guard idx >= 0 && idx < pts.count else { return }

                            if idx == 0 {
                                // Left endpoint: allow raising blacks (y) or shifting black point (x < next)
                                let maxX = max(0.0, pts[1].x - 0.02)
                                pts[0] = CurvePoint(x: min(nx, maxX), y: ny)
                            } else if idx == pts.count - 1 {
                                let minX = min(1.0, pts[pts.count - 2].x + 0.02)
                                pts[idx] = CurvePoint(x: max(nx, minX), y: ny)
                            } else {
                                let minX = pts[idx - 1].x + 0.015
                                let maxX = pts[idx + 1].x - 0.015
                                pts[idx] = CurvePoint(x: max(minX, min(maxX, nx)), y: ny)
                            }
                            updatePoints(pts)
                        }
                        .onEnded { _ in
                            isDragging = false
                            draggedPointIndex = nil
                            onEditingEnded()
                        }
                )
            }
            .frame(height: 170)

            Text("Click curve to add point · Drag to shape · Double-click point to remove")
                .font(.system(size: 9))
                .foregroundStyle(KomaTheme.textMuted)
        }
        .help("Fritsch-Carlson monotonic cubic spline tone curve matching the Metal GPU pipeline.")
    }

    private func drawSpline(
        points: [CurvePoint],
        in rect: CGRect,
        color: Color,
        lineWidth: CGFloat,
        ctx: inout GraphicsContext
    ) {
        let samples = SplineLUT.evaluate(points: points, size: 128)
        var path = Path()
        for (i, yVal) in samples.enumerated() {
            let x = rect.minX + rect.width * CGFloat(i) / CGFloat(samples.count - 1)
            let y = rect.minY + rect.height * CGFloat(1.0 - Double(yVal))
            if i == 0 {
                path.move(to: CGPoint(x: x, y: y))
            } else {
                path.addLine(to: CGPoint(x: x, y: y))
            }
        }
        ctx.stroke(path, with: .color(color), lineWidth: lineWidth)
    }

    private func findNearestPoint(to loc: CGPoint, in size: CGSize, pad: CGFloat) -> Int? {
        var bestIdx: Int?
        var bestDist: CGFloat = 14.0
        for (idx, pt) in activePoints.enumerated() {
            let px = pad + CGFloat(pt.x) * size.width
            let py = pad + CGFloat(1.0 - pt.y) * size.height
            let dist = hypot(loc.x - px, loc.y - py)
            if dist < bestDist {
                bestDist = dist
                bestIdx = idx
            }
        }
        return bestIdx
    }

    private func nudgeDistinctX(_ x: Double, existing: [CurvePoint]) -> Double {
        var candidate = max(0.02, min(0.98, x))
        for pt in existing {
            if abs(pt.x - candidate) < 0.015 {
                candidate = min(0.98, pt.x + 0.02)
            }
        }
        return candidate
    }

    private func removePoint(at idx: Int) {
        var pts = activePoints
        guard idx > 0 && idx < pts.count - 1 else { return }
        onEditingBegan()
        pts.remove(at: idx)
        updatePoints(pts)
        onEditingEnded()
    }

    private func updatePoints(_ points: [CurvePoint]) {
        var next = settings
        let isLinear = points.count == 2
            && abs(points[0].x) < 1e-5 && abs(points[0].y) < 1e-5
            && abs(points[1].x - 1.0) < 1e-5 && abs(points[1].y - 1.0) < 1e-5
        switch selectedChannel {
        case .master: next.master = points
        case .r: next.r = isLinear ? nil : points
        case .g: next.g = isLinear ? nil : points
        case .b: next.b = isLinear ? nil : points
        }
        onChanged(next)
    }

    private func isChannelEdited(_ ch: Channel) -> Bool {
        let pts: [CurvePoint]?
        switch ch {
        case .master: pts = settings.master
        case .r: pts = settings.r
        case .g: pts = settings.g
        case .b: pts = settings.b
        }
        guard let pts else { return false }
        return !pts.allSatisfy { abs($0.x - $0.y) < 1e-5 }
    }
}
