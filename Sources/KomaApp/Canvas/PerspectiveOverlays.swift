import KomaCore
import KomaMetal
import SwiftUI

/// Non-hit-testing crisp rectilinear alignment grid shown automatically over `imageRect`
/// while dragging perspective / straighten sliders or when Guided Upright mode is active.
struct PerspectiveGridOverlayView: View {
    let imageRect: CGRect

    var body: some View {
        Canvas { context, _ in
            guard imageRect.width > 12, imageRect.height > 12 else { return }

            // Outer frame hairline
            context.stroke(
                Path(imageRect),
                with: .color(Color.white.opacity(0.35)),
                lineWidth: 1.0
            )

            // Fine 9×9 alignment grid (major thirds at indices 3 & 6)
            let subdivisions = 9
            for i in 1..<subdivisions {
                let frac = CGFloat(i) / CGFloat(subdivisions)
                let isMajor = (i % 3 == 0)
                let color = Color.white.opacity(isMajor ? 0.45 : 0.16)
                let width: CGFloat = isMajor ? 1.0 : 0.6

                let x = imageRect.minX + imageRect.width * frac
                var vLine = Path()
                vLine.move(to: CGPoint(x: x, y: imageRect.minY))
                vLine.addLine(to: CGPoint(x: x, y: imageRect.maxY))
                context.stroke(vLine, with: .color(color), lineWidth: width)

                let y = imageRect.minY + imageRect.height * frac
                var hLine = Path()
                hLine.move(to: CGPoint(x: imageRect.minX, y: y))
                hLine.addLine(to: CGPoint(x: imageRect.maxX, y: y))
                context.stroke(hLine, with: .color(color), lineWidth: width)
            }

            // Center emerald reference crosshair
            let cx = imageRect.midX
            let cy = imageRect.midY
            let arm: CGFloat = 14
            var cross = Path()
            cross.move(to: CGPoint(x: cx - arm, y: cy))
            cross.addLine(to: CGPoint(x: cx + arm, y: cy))
            cross.move(to: CGPoint(x: cx, y: cy - arm))
            cross.addLine(to: CGPoint(x: cx, y: cy + arm))
            context.stroke(cross, with: .color(KomaTheme.emerald.opacity(0.85)), lineWidth: 1.2)
        }
        .allowsHitTesting(false)
    }
}

/// Interactive Guided Upright Lines canvas overlay.
///
/// Users draw 1–4 reference lines along converging architectural verticals or tilted horizons;
/// dragging endpoints refines them and releasing auto-solves `straightenDeg`,
/// `perspectiveVertical`, and `perspectiveHorizontal` via `GuidedPerspectiveSolver`.
struct GuidedLinesOverlayView: View {
    @Bindable var model: StudioModel
    let imageRect: CGRect

    private enum DragTarget: Equatable {
        case newLine(startView: CGPoint, currentView: CGPoint)
        case endpoint(lineID: UUID, isStart: Bool)
    }

    @UIState private var dragTarget: DragTarget? = nil

    var body: some View {
        ZStack(alignment: .topLeading) {
            // Interactive drawing & handle-dragging canvas
            ZStack(alignment: .topLeading) {
                Color.clear
                    .contentShape(Rectangle())
                    .frame(width: imageRect.width, height: imageRect.height)
                    .position(x: imageRect.midX, y: imageRect.midY)
                    .gesture(
                        DragGesture(minimumDistance: 0, coordinateSpace: .local)
                            .onChanged { value in
                                let startPt = CGPoint(
                                    x: imageRect.minX + value.startLocation.x,
                                    y: imageRect.minY + value.startLocation.y
                                )
                                let currPt = CGPoint(
                                    x: clamp(imageRect.minX + value.location.x, imageRect.minX, imageRect.maxX),
                                    y: clamp(imageRect.minY + value.location.y, imageRect.minY, imageRect.maxY)
                                )
                                handleDragChanged(startView: startPt, currentView: currPt)
                            }
                            .onEnded { value in
                                let currPt = CGPoint(
                                    x: clamp(imageRect.minX + value.location.x, imageRect.minX, imageRect.maxX),
                                    y: clamp(imageRect.minY + value.location.y, imageRect.minY, imageRect.maxY)
                                )
                                handleDragEnded(endView: currPt)
                            }
                    )

                // Render committed lines + in-progress line
                Canvas { context, _ in
                    for line in model.guidedLines {
                        if let p0 = sourceToView(line.start), let p1 = sourceToView(line.end) {
                            drawGuideLine(
                                in: &context,
                                start: p0,
                                end: p1,
                                orientation: line.orientation,
                                isDraft: false
                            )
                        }
                    }

                    if case .newLine(let p0, let p1) = dragTarget {
                        let orient: GuidedLineOrientation = abs(p1.y - p0.y) >= abs(p1.x - p0.x) ? .vertical : .horizontal
                        drawGuideLine(in: &context, start: p0, end: p1, orientation: orient, isDraft: true)
                    }
                }
                .allowsHitTesting(false)

                // Midpoint V/H orientation badge + delete (`×`) button on each committed guide
                ForEach(model.guidedLines) { line in
                    if let p0 = sourceToView(line.start), let p1 = sourceToView(line.end) {
                        let mid = CGPoint(x: (p0.x + p1.x) * 0.5, y: (p0.y + p1.y) * 0.5)
                        let color = (line.orientation == .vertical) ? KomaTheme.emerald : KomaTheme.amber
                        HStack(spacing: 4) {
                            Text(line.orientation == .vertical ? "V" : "H")
                                .font(.system(size: 9, weight: .bold, design: .monospaced))
                                .foregroundStyle(Color.black)
                            Button {
                                removeLine(id: line.id)
                            } label: {
                                Image(systemName: "xmark")
                                    .font(.system(size: 8, weight: .bold))
                                    .foregroundStyle(Color.black.opacity(0.85))
                            }
                            .buttonStyle(.plain)
                            .help("Remove guide line")
                        }
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(color, in: Capsule())
                        .shadow(color: .black.opacity(0.45), radius: 3, y: 1)
                        .position(mid)
                    }
                }
            }

            // Top floating instruction pill
            VStack {
                topStatusBar
                    .padding(.top, 12)
                Spacer()
                bottomActionBar
                    .padding(.bottom, 16)
            }
            .frame(maxWidth: .infinity)
        }
    }

    // MARK: - Drawing & Endpoint Interaction

    private func handleDragChanged(startView: CGPoint, currentView: CGPoint) {
        if dragTarget == nil {
            // Check if grabbing an existing endpoint handle (within 14pt)
            if let hit = hitTestEndpoint(at: startView, radius: 14.0) {
                dragTarget = .endpoint(lineID: hit.lineID, isStart: hit.isStart)
            } else {
                dragTarget = .newLine(startView: startView, currentView: currentView)
            }
        }

        switch dragTarget {
        case .newLine(let s, _):
            dragTarget = .newLine(startView: s, currentView: currentView)

        case .endpoint(let lineID, let isStart):
            if let idx = model.guidedLines.firstIndex(where: { $0.id == lineID }),
               let srcPt = viewToSource(currentView)
            {
                if isStart {
                    model.guidedLines[idx].start = srcPt
                } else {
                    model.guidedLines[idx].end = srcPt
                }
            }

        case nil:
            break
        }
    }

    private func handleDragEnded(endView: CGPoint) {
        defer { dragTarget = nil }
        guard let target = dragTarget else { return }

        switch target {
        case .newLine(let startView, _):
            let dist = hypot(endView.x - startView.x, endView.y - startView.y)
            guard dist >= 18.0,
                  let sSrc = viewToSource(startView),
                  let eSrc = viewToSource(endView)
            else { return }

            let newLine = GuidedLine(start: sSrc, end: eSrc)
            if model.guidedLines.count >= 4 {
                model.guidedLines.removeFirst()
            }
            model.guidedLines.append(newLine)
            model.applyGuidedPerspectiveSolve()

        case .endpoint:
            model.applyGuidedPerspectiveSolve()
        }
    }

    private func removeLine(id: UUID) {
        model.guidedLines.removeAll { $0.id == id }
        if !model.guidedLines.isEmpty {
            model.applyGuidedPerspectiveSolve()
        } else {
            model.lastGuidedResidualDeg = nil
        }
    }

    private func hitTestEndpoint(at pt: CGPoint, radius: CGFloat) -> (lineID: UUID, isStart: Bool)? {
        var best: (UUID, Bool, CGFloat)?
        for line in model.guidedLines {
            if let p0 = sourceToView(line.start) {
                let d0 = hypot(pt.x - p0.x, pt.y - p0.y)
                if d0 <= radius && (best == nil || d0 < best!.2) {
                    best = (line.id, true, d0)
                }
            }
            if let p1 = sourceToView(line.end) {
                let d1 = hypot(pt.x - p1.x, pt.y - p1.y)
                if d1 <= radius && (best == nil || d1 < best!.2) {
                    best = (line.id, false, d1)
                }
            }
        }
        return best.map { ($0.0, $0.1) }
    }

    // MARK: - Coordinate Conversion (View <-> Transformed Frame <-> Source Rotated Frame)

    private func viewToSource(_ viewPt: CGPoint) -> CGPoint? {
        guard imageRect.width > 1, imageRect.height > 1 else { return nil }
        let uView = Double((viewPt.x - imageRect.minX) / imageRect.width)
        let vView = Double((viewPt.y - imageRect.minY) / imageRect.height)

        let geom = model.displayedRecipe.geometry
        let uFrame = geom.crop.x + uView * geom.crop.width
        let vFrame = geom.crop.y + vView * geom.crop.height
        let framePt = CGPoint(x: uFrame, y: vFrame)

        if !geom.hasPerspective && abs(geom.straightenDeg) < 1e-4 {
            return framePt
        }
        let dims = model.activeRotatedDimensions()
        return PerspectiveTransform.inverseMap(
            normalizedPoint: framePt,
            width: dims.width,
            height: dims.height,
            geometry: geom
        )
    }

    private func sourceToView(_ srcPt: CGPoint) -> CGPoint? {
        guard imageRect.width > 1, imageRect.height > 1 else { return nil }
        let geom = model.displayedRecipe.geometry
        let framePt: CGPoint
        if !geom.hasPerspective && abs(geom.straightenDeg) < 1e-4 {
            framePt = srcPt
        } else {
            let dims = model.activeRotatedDimensions()
            guard let mapped = PerspectiveTransform.forwardMap(
                normalizedPoint: srcPt,
                width: dims.width,
                height: dims.height,
                geometry: geom
            ) else { return nil }
            framePt = mapped
        }

        let uView = (Double(framePt.x) - geom.crop.x) / max(geom.crop.width, 1e-6)
        let vView = (Double(framePt.y) - geom.crop.y) / max(geom.crop.height, 1e-6)
        return CGPoint(
            x: imageRect.minX + CGFloat(uView) * imageRect.width,
            y: imageRect.minY + CGFloat(vView) * imageRect.height
        )
    }

    // MARK: - Guide Line Rendering & Floating Bars

    private func drawGuideLine(
        in context: inout GraphicsContext,
        start: CGPoint,
        end: CGPoint,
        orientation: GuidedLineOrientation,
        isDraft: Bool
    ) {
        let color = (orientation == .vertical) ? KomaTheme.emerald : KomaTheme.amber

        var path = Path()
        path.move(to: start)
        path.addLine(to: end)

        // Subtle dark casing for contrast on bright skies
        context.stroke(path, with: .color(Color.black.opacity(0.65)), lineWidth: 4.0)
        context.stroke(
            path,
            with: .color(color.opacity(isDraft ? 0.85 : 1.0)),
            style: StrokeStyle(lineWidth: 2.0, dash: isDraft ? [6, 4] : [])
        )

        // Endpoint handles
        let r: CGFloat = 5.5
        for pt in [start, end] {
            let rect = CGRect(x: pt.x - r, y: pt.y - r, width: r * 2, height: r * 2)
            context.fill(Path(ellipseIn: rect), with: .color(Color.white))
            context.stroke(Path(ellipseIn: rect), with: .color(color), lineWidth: 2.0)
        }
    }

    private var topStatusBar: some View {
        HStack(spacing: 8) {
            Image(systemName: "trapezoid.and.line.vertical")
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(KomaTheme.emerald)

            Text("Guided Upright · Draw 2–4 lines along vertical edges or horizons")
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(KomaTheme.textPrimary)

            Text("\(model.guidedLines.count)/4")
                .font(.system(size: 10, weight: .bold, design: .monospaced))
                .foregroundStyle(KomaTheme.textSecondary)
                .padding(.horizontal, 6)
                .padding(.vertical, 2)
                .background(KomaTheme.controlBackground, in: Capsule())

            if let res = model.lastGuidedResidualDeg, !model.guidedLines.isEmpty {
                Text(String(format: "±%.1f°", res))
                    .font(.system(size: 10, weight: .bold, design: .monospaced))
                    .foregroundStyle(res < 0.8 ? KomaTheme.emerald : KomaTheme.amber)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
        .background(Color.black.opacity(0.82), in: Capsule())
        .overlay(Capsule().strokeBorder(KomaTheme.emerald.opacity(0.6), lineWidth: 1))
        .shadow(color: .black.opacity(0.45), radius: 8, y: 3)
    }

    private var bottomActionBar: some View {
        HStack(spacing: 8) {
            if !model.guidedLines.isEmpty {
                Button {
                    model.applyGuidedPerspectiveSolve()
                } label: {
                    Label("Apply Upright", systemImage: "wand.and.stars")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(Color.black)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 5)
                        .background(KomaTheme.emerald, in: Capsule())
                }
                .buttonStyle(.plain)

                Button("Clear Lines") {
                    model.guidedLines.removeAll()
                    model.lastGuidedResidualDeg = nil
                }
                .buttonStyle(.plain)
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(KomaTheme.textPrimary)
                .padding(.horizontal, 9)
                .padding(.vertical, 5)
                .background(KomaTheme.controlBackground, in: Capsule())
            }

            Button("Reset Perspective") {
                model.guidedLines.removeAll()
                model.lastGuidedResidualDeg = nil
                model.performAtomicEdit(label: "Reset Perspective") { r in
                    r.geometry.straightenDeg = 0
                    r.geometry.perspectiveVertical = 0
                    r.geometry.perspectiveHorizontal = 0
                    r.geometry.perspectiveAspect = 0
                    r.geometry.perspectiveScale = 100
                }
            }
            .buttonStyle(.plain)
            .font(.system(size: 11, weight: .medium))
            .foregroundStyle(KomaTheme.textSecondary)
            .padding(.horizontal, 9)
            .padding(.vertical, 5)
            .background(KomaTheme.controlBackground, in: Capsule())

            Button("Done") {
                model.toggleGuidedPerspectiveMode()
            }
            .buttonStyle(.plain)
            .font(.system(size: 11, weight: .semibold))
            .foregroundStyle(KomaTheme.textPrimary)
            .padding(.horizontal, 10)
            .padding(.vertical, 5)
            .background(Color.white.opacity(0.14), in: Capsule())
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 7)
        .background(Color.black.opacity(0.84), in: Capsule())
        .overlay(Capsule().strokeBorder(KomaTheme.hairline, lineWidth: 1))
        .shadow(color: .black.opacity(0.45), radius: 8, y: 3)
    }

    private func clamp(_ v: CGFloat, _ lo: CGFloat, _ hi: CGFloat) -> CGFloat {
        min(max(v, lo), hi)
    }
}
