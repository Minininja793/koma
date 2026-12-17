import KomaCore
import KomaMetal
import SwiftUI

/// Interactive Canvas Eyedropper (Targeted Adjustment Tool) overlay.
///
/// Clicking and dragging vertically anywhere inside `imageRect` samples a 5×5 neighborhood
/// directly from `model.renderedAfterTexture` via `ColorBandSampler`, computes smooth multi-band
/// cosine² weights matching `KomaGrade.metal`, highlights the affected band(s) live on the
/// Polar Color Wheel, and scales Saturation / Luminance / Hue proportionally at 60+ FPS.
struct ColorEyedropperOverlayView: View {
    @Bindable var model: StudioModel
    let imageRect: CGRect

    @UIState private var isDragging: Bool = false
    @UIState private var sampledTarget: SampledColorTarget? = nil
    @UIState private var startHSL: [String: HSLBandAdjustment] = [:]
    @UIState private var currentDelta: Double = 0.0
    @UIState private var cursorPoint: CGPoint = .zero

    var body: some View {
        ZStack(alignment: .topLeading) {
            // Interactive drag surface covering the rendered photo frame
            Color.clear
                .contentShape(Rectangle())
                .frame(width: imageRect.width, height: imageRect.height)
                .position(x: imageRect.midX, y: imageRect.midY)
                .gesture(
                    DragGesture(minimumDistance: 0, coordinateSpace: .local)
                        .onChanged { value in
                            handleDragChanged(value)
                        }
                        .onEnded { _ in
                            handleDragEnded()
                        }
                )

            // Live cursor sampling crosshair & floating HUD pill while dragging
            if isDragging, let sampled = sampledTarget {
                cursorHUD(sampled: sampled)
            }

            // Top floating status & channel picker bar
            VStack {
                topStatusBar
                    .padding(.top, 12)
                Spacer()
            }
            .frame(maxWidth: .infinity)
        }
    }

    // MARK: - Drag Handling

    private func handleDragChanged(_ value: DragGesture.Value) {
        let localStart = value.startLocation
        let u = min(max(Double(localStart.x / max(1.0, imageRect.width)), 0.0), 1.0)
        let v = min(max(Double(localStart.y / max(1.0, imageRect.height)), 0.0), 1.0)
        cursorPoint = CGPoint(
            x: imageRect.minX + value.location.x,
            y: imageRect.minY + value.location.y
        )

        if !isDragging {
            isDragging = true
            currentDelta = 0.0
            startHSL = model.displayedRecipe.hsl

            if let tex = model.renderedAfterTexture,
               let target = ColorBandSampler.sample(
                   texture: tex,
                   normalizedPoint: CGPoint(x: u, y: v),
                   isLinear: model.renderedTexturesAreLinear
               )
            {
                sampledTarget = target
                model.activeEyedropperWeights = target.bandWeights
                if let primary = target.primaryBand {
                    model.selectedHSLBand = primary
                }
                if !target.isNeutralGray {
                    model.beginEditSession(label: "Eyedropper \(model.activeHSLChannel.fullName)")
                }
            } else {
                sampledTarget = nil
            }
        }

        guard let target = sampledTarget, !target.isNeutralGray, !target.bandWeights.isEmpty else {
            return
        }

        // Dragging UP (-translation.height) boosts; dragging DOWN reduces
        let delta = max(-100.0, min(100.0, Double(-value.translation.height) / 1.5))
        currentDelta = delta

        let base = startHSL
        let channel = model.activeHSLChannel
        let weights = target.bandWeights

        model.updateDisplayedRecipe { recipe in
            var nextHSL = base
            for (band, weight) in weights {
                let key = band.rawValue
                var adj = base[key] ?? HSLBandAdjustment()
                let scaledDelta = delta * weight
                switch channel {
                case .saturation:
                    adj.saturation = max(-100.0, min(100.0, (adj.saturation + scaledDelta).rounded()))
                case .luminance:
                    adj.luminance = max(-100.0, min(100.0, (adj.luminance + scaledDelta).rounded()))
                case .hue:
                    adj.hue = max(-100.0, min(100.0, (adj.hue + scaledDelta).rounded()))
                }
                if adj.isNeutral {
                    nextHSL.removeValue(forKey: key)
                } else {
                    nextHSL[key] = adj
                }
            }
            recipe.hsl = nextHSL
        }
    }

    private func handleDragEnded() {
        if let target = sampledTarget, !target.isNeutralGray {
            model.commitEditSession()
        }
        isDragging = false
        sampledTarget = nil
        currentDelta = 0.0
        model.activeEyedropperWeights = [:]
    }

    // MARK: - Floating Chrome

    private var topStatusBar: some View {
        HStack(spacing: 8) {
            Image(systemName: "eyedropper.halffull")
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(KomaTheme.emerald)

            Text("Color Eyedropper · Drag up/down to adjust")
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(KomaTheme.textPrimary)

            HStack(spacing: 3) {
                ForEach(HSLChannel.allCases) { ch in
                    let active = (model.activeHSLChannel == ch)
                    Button {
                        model.activeHSLChannel = ch
                    } label: {
                        Text(ch.rawValue)
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(active ? Color.black : KomaTheme.textSecondary)
                            .padding(.horizontal, 7)
                            .padding(.vertical, 3)
                            .background(
                                Capsule().fill(active ? KomaTheme.emerald : KomaTheme.controlBackground)
                            )
                    }
                    .buttonStyle(.plain)
                }
            }

            Divider().frame(height: 12)

            Button("Done") {
                model.toggleColorPickerMode()
            }
            .buttonStyle(.plain)
            .font(.system(size: 10, weight: .semibold))
            .foregroundStyle(Color.black)
            .padding(.horizontal, 9)
            .padding(.vertical, 3)
            .background(KomaTheme.emerald, in: Capsule())
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
        .background(Color.black.opacity(0.82), in: Capsule())
        .overlay(Capsule().strokeBorder(KomaTheme.emerald.opacity(0.6), lineWidth: 1))
        .shadow(color: .black.opacity(0.45), radius: 8, y: 3)
    }

    private func cursorHUD(sampled: SampledColorTarget) -> some View {
        let swatch = Color(
            .sRGB,
            red: Double(sampled.srgb.x),
            green: Double(sampled.srgb.y),
            blue: Double(sampled.srgb.z),
            opacity: 1.0
        )
        let sortedBands = sampled.bandWeights.sorted { $0.value > $1.value }
        let bandSummary = sortedBands.map { band, weight in
            "\(band.rawValue.capitalized) \(Int((weight * 100.0).rounded()))%"
        }.joined(separator: " · ")

        let hudX = min(max(cursorPoint.x + 18, imageRect.minX + 95), imageRect.maxX - 115)
        let hudY = min(max(cursorPoint.y - 26, imageRect.minY + 46), imageRect.maxY - 26)

        return HStack(spacing: 7) {
            Circle()
                .fill(swatch)
                .frame(width: 14, height: 14)
                .overlay(Circle().strokeBorder(Color.white, lineWidth: 1.2))

            if sampled.isNeutralGray {
                Text("Neutral gray — sample a chromatic tone")
                    .font(.system(size: 10, weight: .medium))
                    .foregroundStyle(KomaTheme.textSecondary)
            } else {
                Text(bandSummary)
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(KomaTheme.textPrimary)

                Text(String(format: "%@ %+.0f", model.activeHSLChannel.rawValue, currentDelta))
                    .font(.system(size: 10, weight: .bold, design: .monospaced))
                    .foregroundStyle(Color.black)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(KomaTheme.emerald, in: Capsule())
            }
        }
        .padding(.horizontal, 9)
        .padding(.vertical, 5)
        .background(Color.black.opacity(0.86), in: Capsule())
        .overlay(Capsule().strokeBorder(KomaTheme.hairline, lineWidth: 1))
        .shadow(color: .black.opacity(0.5), radius: 6, y: 2)
        .position(x: hudX, y: hudY)
        .allowsHitTesting(false)
    }
}
