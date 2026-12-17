import KomaCore
import SwiftUI

/// Interactive 8-band Polar Color Wheel + Canvas Eyedropper trigger + compact gradient fine-tune sliders.
///
/// Opposing complementary counter-color pairs sit directly across 4 highlighted axes:
/// `Red ↔ Aqua`, `Orange ↔ Blue`, `Yellow ↔ Purple`, `Green ↔ Magenta`.
struct ColorWheelMixerView: View {
    @Bindable var model: StudioModel

    /// Local drag snapshot to avoid stale SwiftUI reads during high-rate 60+ FPS radial drags.
    @UIState private var dragValues: [HSLBand: Double]? = nil
    @UIState private var draggingBand: HSLBand? = nil
    @UIState private var hoveredBand: HSLBand? = nil

    private static let wheelSize: CGFloat = 224
    private static let innerRadius: CGFloat = 22
    private static let neutralRadius: CGFloat = 58
    private static let outerRadius: CGFloat = 94

    private static let orderedBands: [HSLBand] = [
        .red, .orange, .yellow, .green, .aqua, .blue, .purple, .magenta,
    ]

    private var recipe: EditRecipe { model.displayedRecipe }
    private var channel: HSLChannel { model.activeHSLChannel }
    private var selectedBand: HSLBand { model.selectedHSLBand }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            // Top control row: Sat | Lum | Hue + Eyedropper + Reset Channel
            HStack(spacing: 6) {
                Picker("Channel", selection: Binding(
                    get: { model.activeHSLChannel },
                    set: { model.activeHSLChannel = $0 }
                )) {
                    ForEach(HSLChannel.allCases) { ch in
                        Text(ch.rawValue).tag(ch)
                    }
                }
                .pickerStyle(.segmented)
                .labelsHidden()

                Button {
                    model.toggleColorPickerMode()
                } label: {
                    Image(systemName: "eyedropper")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(model.isColorPickerMode ? Color.black : KomaTheme.textPrimary)
                        .frame(width: 26, height: 22)
                        .background(
                            RoundedRectangle(cornerRadius: 5, style: .continuous)
                                .fill(model.isColorPickerMode ? KomaTheme.emerald : KomaTheme.controlBackground)
                        )
                        .overlay(
                            RoundedRectangle(cornerRadius: 5, style: .continuous)
                                .strokeBorder(model.isColorPickerMode ? KomaTheme.emerald : KomaTheme.hairline, lineWidth: 1)
                        )
                }
                .buttonStyle(.plain)
                .help("Canvas Color Eyedropper: click and drag up/down directly on the photo to adjust \(channel.fullName)")

                Button {
                    resetActiveChannel()
                } label: {
                    Text("Reset")
                        .font(.system(size: 10, weight: .medium))
                        .foregroundStyle(KomaTheme.textSecondary)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 4)
                        .background(KomaTheme.controlBackground, in: RoundedRectangle(cornerRadius: 5, style: .continuous))
                }
                .buttonStyle(.plain)
                .help("Reset \(channel.fullName) across all 8 color bands")
            }

            // Interactive 224×224 Polar Wheel
            HStack {
                Spacer(minLength: 0)
                polarWheel
                Spacer(minLength: 0)
            }

            // Selected Band Header + Counter-Color Jump + Reset Band
            selectedBandHeader

            // Compact Gradient Fine-Tune Sliders for Selected Band
            selectedBandSliders
        }
    }

    // MARK: - Polar Wheel Canvas & Gesture Layer

    private var polarWheel: some View {
        let size = Self.wheelSize
        let center = CGPoint(x: size * 0.5, y: size * 0.5)
        let focusBand = draggingBand ?? hoveredBand ?? selectedBand
        let oppositeFocus = Self.oppositeBand(of: focusBand)

        return ZStack {
            Canvas { context, canvasSize in
                let c = CGPoint(x: canvasSize.width * 0.5, y: canvasSize.height * 0.5)

                // Dark circular studio background
                let bgCircle = Path(ellipseIn: CGRect(
                    x: c.x - Self.outerRadius - 12,
                    y: c.y - Self.outerRadius - 12,
                    width: (Self.outerRadius + 12) * 2,
                    height: (Self.outerRadius + 12) * 2
                ))
                context.fill(bgCircle, with: .color(Color(hex: 0x161616)))
                context.stroke(bgCircle, with: .color(KomaTheme.hairline), lineWidth: 1)

                // Concentric rings: -100 inner, 0 neutral dashed, +100 outer
                drawRing(in: &context, center: c, radius: Self.innerRadius, color: KomaTheme.hairline.opacity(0.65), dashed: false)
                drawRing(in: &context, center: c, radius: Self.neutralRadius, color: KomaTheme.textMuted.opacity(0.55), dashed: true)
                drawRing(in: &context, center: c, radius: Self.outerRadius, color: KomaTheme.hairline.opacity(0.85), dashed: false)

                // 4 Complementary Counter-Color Axes (0↔4, 1↔5, 2↔6, 3↔7)
                for pairIdx in 0..<4 {
                    let bandA = Self.orderedBands[pairIdx]
                    let bandB = Self.orderedBands[pairIdx + 4]
                    let pA = pointOnWheel(center: c, bandIndex: pairIdx, radius: Self.outerRadius)
                    let pB = pointOnWheel(center: c, bandIndex: pairIdx + 4, radius: Self.outerRadius)
                    let isHighlighted = (bandA == focusBand || bandB == focusBand)

                    var axisPath = Path()
                    axisPath.move(to: pA)
                    axisPath.addLine(to: pB)
                    context.stroke(
                        axisPath,
                        with: .color(isHighlighted ? KomaTheme.emerald.opacity(0.65) : KomaTheme.hairline.opacity(0.45)),
                        style: StrokeStyle(lineWidth: isHighlighted ? 1.5 : 0.75, dash: isHighlighted ? [] : [2, 3])
                    )
                }

                // Compute 8 current node points
                var nodePoints: [CGPoint] = []
                nodePoints.reserveCapacity(8)
                for (idx, band) in Self.orderedBands.enumerated() {
                    let val = currentValue(for: band)
                    let r = radiusForValue(val)
                    nodePoints.append(pointOnWheel(center: c, bandIndex: idx, radius: r))
                }

                // Smooth closed Catmull-Rom spline polygon + subtle emerald radial fill
                let splinePath = closedCatmullRomPath(points: nodePoints)
                context.fill(splinePath, with: .color(KomaTheme.emerald.opacity(0.14)))
                context.stroke(splinePath, with: .color(KomaTheme.emerald.opacity(0.85)), lineWidth: 1.6)

                // Colored rays from neutral baseline ring to each adjusted handle
                for (idx, band) in Self.orderedBands.enumerated() {
                    let val = currentValue(for: band)
                    if abs(val) > 0.5 {
                        let pNeutral = pointOnWheel(center: c, bandIndex: idx, radius: Self.neutralRadius)
                        let pNode = nodePoints[idx]
                        var ray = Path()
                        ray.move(to: pNeutral)
                        ray.addLine(to: pNode)
                        context.stroke(ray, with: .color(Self.swatchColor(band).opacity(0.8)), lineWidth: 2.0)
                    }
                }

                // Draw outer band letter ticks & 8 node handles
                for (idx, band) in Self.orderedBands.enumerated() {
                    let pNode = nodePoints[idx]
                    let isSelected = (band == selectedBand)
                    let isDragging = (band == draggingBand)
                    let isOpposite = (band == oppositeFocus && band != focusBand)
                    let eyedropperWeight = model.activeEyedropperWeights[band] ?? 0.0
                    let isProposed = model.activeChangedFields.contains("hsl.\(band.rawValue).hue")
                        || model.activeChangedFields.contains("hsl.\(band.rawValue).saturation")
                        || model.activeChangedFields.contains("hsl.\(band.rawValue).luminance")

                    // Live Canvas Eyedropper highlight halo
                    if eyedropperWeight > 0.01 {
                        let haloR = CGFloat(10.0 + eyedropperWeight * 6.0)
                        let haloRect = CGRect(x: pNode.x - haloR, y: pNode.y - haloR, width: haloR * 2, height: haloR * 2)
                        context.fill(Path(ellipseIn: haloRect), with: .color(KomaTheme.emerald.opacity(0.28 * eyedropperWeight)))
                        context.stroke(Path(ellipseIn: haloRect), with: .color(KomaTheme.emerald.opacity(0.95)), lineWidth: 1.5)
                    }

                    // Counter-color opposite amber/gold ring
                    if isOpposite {
                        let ringR: CGFloat = 9.0
                        let ringRect = CGRect(x: pNode.x - ringR, y: pNode.y - ringR, width: ringR * 2, height: ringR * 2)
                        context.stroke(Path(ellipseIn: ringRect), with: .color(KomaTheme.amber.opacity(0.9)), lineWidth: 1.5)
                    }

                    let nodeRadius: CGFloat = (isDragging || isSelected) ? 6.5 : 5.2
                    let nodeRect = CGRect(x: pNode.x - nodeRadius, y: pNode.y - nodeRadius, width: nodeRadius * 2, height: nodeRadius * 2)
                    context.fill(Path(ellipseIn: nodeRect), with: .color(Self.swatchColor(band)))
                    context.stroke(
                        Path(ellipseIn: nodeRect),
                        with: .color((isDragging || isSelected) ? Color.white : Color.black.opacity(0.7)),
                        lineWidth: (isDragging || isSelected) ? 1.8 : 1.0
                    )

                    // Amber proposal indicator dot just outside node
                    if isProposed {
                        let badgePos = pointOnWheel(center: c, bandIndex: idx, radius: Self.outerRadius + 5.5)
                        let badgeRect = CGRect(x: badgePos.x - 2.5, y: badgePos.y - 2.5, width: 5, height: 5)
                        context.fill(Path(ellipseIn: badgeRect), with: .color(KomaTheme.amber))
                    }
                }

                // Subtle center indicator ("-100" / "0" / "+100" reference)
                let centerDot = CGRect(x: c.x - 2, y: c.y - 2, width: 4, height: 4)
                context.fill(Path(ellipseIn: centerDot), with: .color(KomaTheme.textMuted.opacity(0.6)))
            }
            .frame(width: size, height: size)

            // Outer band labels positioned around perimeter
            ForEach(Array(Self.orderedBands.enumerated()), id: \.element) { idx, band in
                let labelPos = pointOnWheel(center: center, bandIndex: idx, radius: Self.outerRadius + 13)
                let isFocus = (band == focusBand)
                let isOpp = (band == oppositeFocus)
                Text(Self.shortLabel(band))
                    .font(.system(size: 8.5, weight: (isFocus || isOpp) ? .bold : .medium, design: .rounded))
                    .foregroundStyle(isFocus ? Self.swatchColor(band) : (isOpp ? KomaTheme.amber : KomaTheme.textMuted))
                    .position(labelPos)
                    .allowsHitTesting(false)
            }

            // Live numeric readout pill in center while dragging a handle
            if let band = draggingBand {
                let val = currentValue(for: band)
                Text(String(format: "%+.0f", val))
                    .font(.system(size: 10, weight: .bold, design: .monospaced))
                    .foregroundStyle(Color.black)
                    .padding(.horizontal, 5)
                    .padding(.vertical, 2)
                    .background(Self.swatchColor(band), in: Capsule())
                    .position(center)
                    .allowsHitTesting(false)
            }
        }
        .frame(width: size, height: size)
        .contentShape(Rectangle())
        .onContinuousHover { phase in
            switch phase {
            case .active(let loc):
                hoveredBand = nearestBand(to: loc, center: center, maxDistance: 22)
            case .ended:
                hoveredBand = nil
            }
        }
        .gesture(
            DragGesture(minimumDistance: 0)
                .onChanged { value in
                    if draggingBand == nil {
                        guard let picked = nearestBand(to: value.startLocation, center: center, maxDistance: 28) else {
                            return
                        }
                        draggingBand = picked
                        model.selectedHSLBand = picked
                        var snapshot: [HSLBand: Double] = [:]
                        for b in Self.orderedBands {
                            snapshot[b] = recipeValue(for: b, channel: channel)
                        }
                        dragValues = snapshot
                        model.beginEditSession(label: "HSL \(picked.rawValue.capitalized) \(channel.fullName)")
                    }
                    guard let band = draggingBand,
                          let idx = Self.orderedBands.firstIndex(of: band)
                    else { return }

                    // Project pointer onto the band's unit spoke vector so outward = +100, inward = -100
                    let angle = Self.angleForBandIndex(idx)
                    let dx = value.location.x - center.x
                    let dy = value.location.y - center.y
                    let radial = dx * cos(angle) + dy * sin(angle)
                    let newValue = valueForRadius(radial).rounded()

                    dragValues?[band] = newValue
                    applyValue(newValue, to: band, channel: channel)
                }
                .onEnded { _ in
                    if draggingBand != nil {
                        model.commitEditSession()
                    }
                    draggingBand = nil
                    dragValues = nil
                }
        )
        .simultaneousGesture(
            SpatialTapGesture(count: 2)
                .onEnded { event in
                    if let band = nearestBand(to: event.location, center: center, maxDistance: 24) {
                        model.selectedHSLBand = band
                        model.performAtomicEdit(label: "Reset HSL \(band.rawValue.capitalized) \(channel.fullName)") { r in
                            var adj = r.hsl[band.rawValue] ?? HSLBandAdjustment()
                            switch channel {
                            case .hue: adj.hue = 0
                            case .saturation: adj.saturation = 0
                            case .luminance: adj.luminance = 0
                            }
                            if adj.isNeutral {
                                r.hsl.removeValue(forKey: band.rawValue)
                            } else {
                                r.hsl[band.rawValue] = adj
                            }
                        }
                    }
                }
        )
    }

    // MARK: - Selected Band Header & Compact Gradient Sliders

    private var selectedBandHeader: some View {
        let bandKey = selectedBand.rawValue
        let adj = recipe.hsl[bandKey] ?? HSLBandAdjustment()
        let opposite = Self.oppositeBand(of: selectedBand)

        return HStack(spacing: 6) {
            Circle()
                .fill(Self.swatchColor(selectedBand))
                .frame(width: 9, height: 9)
            Text(selectedBand.rawValue.capitalized)
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(KomaTheme.textPrimary)

            Button {
                model.selectedHSLBand = opposite
            } label: {
                HStack(spacing: 3) {
                    Text("↔")
                        .foregroundStyle(KomaTheme.textMuted)
                    Circle()
                        .fill(Self.swatchColor(opposite))
                        .frame(width: 6, height: 6)
                    Text(opposite.rawValue.capitalized)
                        .foregroundStyle(KomaTheme.amber)
                }
                .font(.system(size: 10, weight: .medium))
                .padding(.horizontal, 5)
                .padding(.vertical, 1.5)
                .background(KomaTheme.controlBackground, in: Capsule())
            }
            .buttonStyle(.plain)
            .help("Select opposite counter-color (\(opposite.rawValue.capitalized))")

            Spacer()

            if !adj.isNeutral {
                Button("Reset Band") {
                    model.performAtomicEdit(label: "Reset HSL \(selectedBand.rawValue.capitalized)") { r in
                        r.hsl.removeValue(forKey: bandKey)
                    }
                }
                .buttonStyle(.plain)
                .font(.system(size: 10))
                .foregroundStyle(KomaTheme.textMuted)
            }
        }
    }

    private var selectedBandSliders: some View {
        let bandKey = selectedBand.rawValue
        let adj = recipe.hsl[bandKey] ?? HSLBandAdjustment()
        let swatch = Self.swatchColor(selectedBand)
        let (prevColor, nextColor) = Self.neighborColors(for: selectedBand)

        return VStack(spacing: 7) {
            LabeledSlider(
                label: "Hue",
                value: adj.hue,
                range: -100...100,
                defaultValue: 0,
                helpText: "Shifts \(selectedBand.rawValue) hues toward neighboring bands.",
                deltaBadge: numericDeltaBadge("hsl.\(bandKey).hue") { $0.hsl[bandKey]?.hue ?? 0 },
                trackGradient: LinearGradient(
                    colors: [prevColor.opacity(0.75), swatch.opacity(0.85), nextColor.opacity(0.75)],
                    startPoint: .leading,
                    endPoint: .trailing
                ),
                onChanged: { v in applyValue(v, to: selectedBand, channel: .hue) },
                onEditingBegan: { model.beginEditSession(label: "HSL \(selectedBand.rawValue.capitalized) Hue") },
                onEditingEnded: { model.commitEditSession() }
            )

            LabeledSlider(
                label: "Saturation",
                value: adj.saturation,
                range: -100...100,
                defaultValue: 0,
                helpText: "Controls color richness of \(selectedBand.rawValue) tones.",
                deltaBadge: numericDeltaBadge("hsl.\(bandKey).saturation") { $0.hsl[bandKey]?.saturation ?? 0 },
                trackGradient: LinearGradient(
                    colors: [Color(hex: 0x4A4A4A), swatch.opacity(0.45), swatch],
                    startPoint: .leading,
                    endPoint: .trailing
                ),
                onChanged: { v in applyValue(v, to: selectedBand, channel: .saturation) },
                onEditingBegan: { model.beginEditSession(label: "HSL \(selectedBand.rawValue.capitalized) Saturation") },
                onEditingEnded: { model.commitEditSession() }
            )

            LabeledSlider(
                label: "Luminance",
                value: adj.luminance,
                range: -100...100,
                defaultValue: 0,
                helpText: "Darkens or brightens \(selectedBand.rawValue) tones.",
                deltaBadge: numericDeltaBadge("hsl.\(bandKey).luminance") { $0.hsl[bandKey]?.luminance ?? 0 },
                trackGradient: LinearGradient(
                    colors: [Color(hex: 0x1A1A1A), swatch.opacity(0.75), Color.white.opacity(0.85)],
                    startPoint: .leading,
                    endPoint: .trailing
                ),
                onChanged: { v in applyValue(v, to: selectedBand, channel: .luminance) },
                onEditingBegan: { model.beginEditSession(label: "HSL \(selectedBand.rawValue.capitalized) Luminance") },
                onEditingEnded: { model.commitEditSession() }
            )
        }
    }

    // MARK: - Helpers & Geometry Math

    private func currentValue(for band: HSLBand) -> Double {
        if let dragValues, let v = dragValues[band] {
            return v
        }
        return recipeValue(for: band, channel: channel)
    }

    private func recipeValue(for band: HSLBand, channel: HSLChannel) -> Double {
        guard let adj = recipe.hsl[band.rawValue] else { return 0.0 }
        switch channel {
        case .hue: return adj.hue
        case .saturation: return adj.saturation
        case .luminance: return adj.luminance
        }
    }

    private func applyValue(_ value: Double, to band: HSLBand, channel: HSLChannel) {
        let clamped = max(-100.0, min(100.0, value))
        model.updateDisplayedRecipe { r in
            var adj = r.hsl[band.rawValue] ?? HSLBandAdjustment()
            switch channel {
            case .hue: adj.hue = clamped
            case .saturation: adj.saturation = clamped
            case .luminance: adj.luminance = clamped
            }
            if adj.isNeutral {
                r.hsl.removeValue(forKey: band.rawValue)
            } else {
                r.hsl[band.rawValue] = adj
            }
        }
    }

    private func resetActiveChannel() {
        model.performAtomicEdit(label: "Reset HSL \(channel.fullName)") { r in
            for band in HSLBand.allCases {
                guard var adj = r.hsl[band.rawValue] else { continue }
                switch channel {
                case .hue: adj.hue = 0
                case .saturation: adj.saturation = 0
                case .luminance: adj.luminance = 0
                }
                if adj.isNeutral {
                    r.hsl.removeValue(forKey: band.rawValue)
                } else {
                    r.hsl[band.rawValue] = adj
                }
            }
        }
    }

    private static func angleForBandIndex(_ index: Int) -> CGFloat {
        // Place Red at top (-90°), proceeding clockwise in 45° steps so opposite pairs are 180° apart.
        -CGFloat.pi * 0.5 + CGFloat(index) * (CGFloat.pi / 4.0)
    }

    private func pointOnWheel(center: CGPoint, bandIndex: Int, radius: CGFloat) -> CGPoint {
        let a = Self.angleForBandIndex(bandIndex)
        return CGPoint(x: center.x + cos(a) * radius, y: center.y + sin(a) * radius)
    }

    private func radiusForValue(_ value: Double) -> CGFloat {
        let t = CGFloat((max(-100.0, min(100.0, value)) + 100.0) / 200.0)
        return Self.innerRadius + t * (Self.outerRadius - Self.innerRadius)
    }

    private func valueForRadius(_ radius: CGFloat) -> Double {
        let clamped = max(Self.innerRadius, min(Self.outerRadius, radius))
        let t = Double((clamped - Self.innerRadius) / (Self.outerRadius - Self.innerRadius))
        return max(-100.0, min(100.0, t * 200.0 - 100.0))
    }

    private func nearestBand(to point: CGPoint, center: CGPoint, maxDistance: CGFloat) -> HSLBand? {
        var bestBand: HSLBand?
        var bestDist = maxDistance
        for (idx, band) in Self.orderedBands.enumerated() {
            let r = radiusForValue(currentValue(for: band))
            let nodePt = pointOnWheel(center: center, bandIndex: idx, radius: r)
            let d = hypot(point.x - nodePt.x, point.y - nodePt.y)
            if d < bestDist {
                bestDist = d
                bestBand = band
            }
        }
        return bestBand
    }

    private func drawRing(in context: inout GraphicsContext, center: CGPoint, radius: CGFloat, color: Color, dashed: Bool) {
        let rect = CGRect(x: center.x - radius, y: center.y - radius, width: radius * 2, height: radius * 2)
        let style = dashed ? StrokeStyle(lineWidth: 1.0, dash: [3, 3]) : StrokeStyle(lineWidth: 0.75)
        context.stroke(Path(ellipseIn: rect), with: .color(color), style: style)
    }

    /// Smooth closed centripetal Catmull-Rom spline through all 8 polar nodes.
    private func closedCatmullRomPath(points: [CGPoint]) -> Path {
        var path = Path()
        let n = points.count
        guard n >= 3 else { return path }

        path.move(to: points[0])
        for i in 0..<n {
            let p0 = points[(i - 1 + n) % n]
            let p1 = points[i]
            let p2 = points[(i + 1) % n]
            let p3 = points[(i + 2) % n]

            let cp1 = CGPoint(
                x: p1.x + (p2.x - p0.x) / 6.0,
                y: p1.y + (p2.y - p0.y) / 6.0
            )
            let cp2 = CGPoint(
                x: p2.x - (p3.x - p1.x) / 6.0,
                y: p2.y - (p3.y - p1.y) / 6.0
            )
            path.addCurve(to: p2, control1: cp1, control2: cp2)
        }
        path.closeSubpath()
        return path
    }

    private func numericDeltaBadge(
        _ fieldKey: String,
        extract: (EditRecipe) -> Double
    ) -> ControlDeltaBadge? {
        model.deltaBadge(for: fieldKey) { base, prop in
            let delta = extract(prop) - extract(base)
            guard abs(delta) > 1e-4 else { return nil }
            return String(format: "%+.0f", delta)
        }
    }

    // MARK: - Band Colors & Counter-Color Pairs

    static func oppositeBand(of band: HSLBand) -> HSLBand {
        switch band {
        case .red: return .aqua
        case .orange: return .blue
        case .yellow: return .purple
        case .green: return .magenta
        case .aqua: return .red
        case .blue: return .orange
        case .purple: return .yellow
        case .magenta: return .green
        }
    }

    static func swatchColor(_ band: HSLBand) -> Color {
        switch band {
        case .red: return Color(hex: 0xE5484D)
        case .orange: return Color(hex: 0xF76B15)
        case .yellow: return Color(hex: 0xF5D90A)
        case .green: return Color(hex: 0x46A758)
        case .aqua: return Color(hex: 0x12A594)
        case .blue: return Color(hex: 0x0090FF)
        case .purple: return Color(hex: 0x8E4EC6)
        case .magenta: return Color(hex: 0xD6409F)
        }
    }

    private static func shortLabel(_ band: HSLBand) -> String {
        switch band {
        case .red: return "R"
        case .orange: return "O"
        case .yellow: return "Y"
        case .green: return "G"
        case .aqua: return "A"
        case .blue: return "B"
        case .purple: return "P"
        case .magenta: return "M"
        }
    }

    private static func neighborColors(for band: HSLBand) -> (Color, Color) {
        guard let idx = orderedBands.firstIndex(of: band) else {
            return (.gray, .gray)
        }
        let prev = orderedBands[(idx - 1 + orderedBands.count) % orderedBands.count]
        let next = orderedBands[(idx + 1) % orderedBands.count]
        return (swatchColor(prev), swatchColor(next))
    }
}
