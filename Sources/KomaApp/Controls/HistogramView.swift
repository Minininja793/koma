import KomaCore
import KomaMetal
import SwiftUI

/// Live GPU 256-bin RGB & Luminance Histogram with interactive shadow/highlight clipping triangles
/// plus Fujifilm EXIF & MakerNotes readout and one-click "Apply Camera Baseline".
struct HistogramCameraCardContent: View {
    @Bindable var model: StudioModel

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            // Live GPU RGB Histogram
            ZStack(alignment: .top) {
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .fill(Color(hex: 0x161616))
                    .overlay(
                        RoundedRectangle(cornerRadius: 6, style: .continuous)
                            .strokeBorder(KomaTheme.hairline, lineWidth: 1)
                    )

                if let hist = model.liveHistogram {
                    HistogramPlotCanvas(histogram: hist)
                        .padding(.horizontal, 4)
                        .padding(.top, 14)
                        .padding(.bottom, 2)
                } else {
                    Text("No histogram data")
                        .font(.system(size: 10))
                        .foregroundStyle(KomaTheme.textMuted)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                }

                // Shadow & Highlight clipping warning triangles (click toggles GPU clipping overlay `J`)
                HStack {
                    let totalPx = max(1, (model.liveHistogram?.width ?? 1) * (model.liveHistogram?.height ?? 1))
                    let shadowPct = Double(model.liveHistogram?.shadowClipCount ?? 0) * 100.0 / Double(totalPx)
                    let highlightPct = Double(model.liveHistogram?.highlightClipCount ?? 0) * 100.0 / Double(totalPx)

                    Button {
                        model.toggleClippingOverlay()
                    } label: {
                        HStack(spacing: 3) {
                            Image(systemName: "arrowtriangle.up.fill")
                                .font(.system(size: 8))
                                .foregroundStyle(shadowPct > 0.1 ? KomaTheme.cobalt : KomaTheme.textMuted)
                            if shadowPct >= 0.05 {
                                Text(String(format: "%.1f%%", shadowPct))
                                    .font(.system(size: 9, design: .monospaced))
                                    .foregroundStyle(KomaTheme.textSecondary)
                            }
                        }
                    }
                    .buttonStyle(.plain)
                    .help("Shadow clipping percentage. Click (or press J) to toggle clipping overlay.")

                    Spacer()

                    Button {
                        model.toggleClippingOverlay()
                    } label: {
                        HStack(spacing: 3) {
                            if highlightPct >= 0.05 {
                                Text(String(format: "%.1f%%", highlightPct))
                                    .font(.system(size: 9, design: .monospaced))
                                    .foregroundStyle(KomaTheme.textSecondary)
                            }
                            Image(systemName: "arrowtriangle.up.fill")
                                .font(.system(size: 8))
                                .foregroundStyle(highlightPct > 0.1 ? KomaTheme.crimson : KomaTheme.textMuted)
                        }
                    }
                    .buttonStyle(.plain)
                    .help("Highlight clipping percentage. Click (or press J) to toggle clipping overlay.")
                }
                .padding(.horizontal, 6)
                .padding(.top, 4)
            }
            .frame(height: 92)

            // Exposure & Camera EXIF Readout
            if let meta = model.activeMetadata {
                VStack(alignment: .leading, spacing: 5) {
                    if let camera = formattedCameraLine(meta) {
                        Text(camera)
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(KomaTheme.textPrimary)
                            .lineLimit(1)
                    }
                    if let lens = meta.lensModel, !lens.isEmpty {
                        Text(lens)
                            .font(.system(size: 10))
                            .foregroundStyle(KomaTheme.textSecondary)
                            .lineLimit(1)
                    }

                    // Exposure triangle line
                    let exposureLine = formattedExposureLine(meta)
                    if !exposureLine.isEmpty {
                        Text(exposureLine)
                            .font(KomaTheme.monoReadoutFont)
                            .foregroundStyle(KomaTheme.textSecondary)
                    }

                    // Fujifilm MakerNotes Readout Card
                    if let fuji = meta.fuji {
                        VStack(alignment: .leading, spacing: 4) {
                            HStack(spacing: 6) {
                                Image(systemName: "film")
                                    .font(.system(size: 10))
                                    .foregroundStyle(KomaTheme.emerald)
                                Text(fuji.filmMode ?? "Fujifilm Recipe")
                                    .font(.system(size: 11, weight: .semibold))
                                    .foregroundStyle(KomaTheme.emerald)
                                Spacer()
                                if let dr = fuji.developmentDynamicRange ?? (fuji.dynamicRange != nil ? nil : nil) {
                                    Text("DR\(dr)")
                                        .font(KomaTheme.badgeFont)
                                        .foregroundStyle(KomaTheme.textPrimary)
                                        .padding(.horizontal, 5)
                                        .padding(.vertical, 1)
                                        .background(KomaTheme.controlBackground, in: RoundedRectangle(cornerRadius: 3))
                                } else if let drStr = fuji.dynamicRange {
                                    Text(drStr)
                                        .font(KomaTheme.badgeFont)
                                        .foregroundStyle(KomaTheme.textPrimary)
                                        .padding(.horizontal, 5)
                                        .padding(.vertical, 1)
                                        .background(KomaTheme.controlBackground, in: RoundedRectangle(cornerRadius: 3))
                                }
                            }

                            let tags = fujiDetailTags(fuji)
                            if !tags.isEmpty {
                                Text(tags.joined(separator: " · "))
                                    .font(.system(size: 10))
                                    .foregroundStyle(KomaTheme.textSecondary)
                                    .fixedSize(horizontal: false, vertical: true)
                            }

                            Button {
                                model.applyCameraBaseline()
                            } label: {
                                HStack {
                                    Image(systemName: "wand.and.stars")
                                        .font(.system(size: 10))
                                    Text("Apply Camera Baseline")
                                        .font(.system(size: 11, weight: .medium))
                                }
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 5)
                                .foregroundStyle(KomaTheme.emerald)
                                .background(KomaTheme.emeraldSoft, in: RoundedRectangle(cornerRadius: 5))
                                .overlay(
                                    RoundedRectangle(cornerRadius: 5)
                                        .strokeBorder(KomaTheme.emerald.opacity(0.45), lineWidth: 1)
                                )
                            }
                            .buttonStyle(.plain)
                            .padding(.top, 2)
                            .help("Map the camera's in-body Film Simulation, Color Chrome, and Grain settings onto this photo's recipe.")
                        }
                        .padding(8)
                        .background(KomaTheme.elevatedSurface, in: RoundedRectangle(cornerRadius: 6))
                        .overlay(
                            RoundedRectangle(cornerRadius: 6)
                                .strokeBorder(KomaTheme.hairline, lineWidth: 1)
                        )
                    }
                }
            }
        }
    }

    private func formattedCameraLine(_ meta: PhotoMetadata) -> String? {
        let parts = [meta.cameraMake, meta.cameraModel].compactMap { $0?.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        return parts.isEmpty ? nil : parts.joined(separator: " ")
    }

    private func formattedExposureLine(_ meta: PhotoMetadata) -> String {
        var parts: [String] = []
        if let fl = meta.focalLengthMm {
            parts.append(String(format: "%.0fmm", fl))
        }
        if let f = meta.aperture {
            parts.append(String(format: "f/%.1f", f))
        }
        if let s = meta.shutterSpeed {
            parts.append(s)
        }
        if let iso = meta.iso {
            parts.append("ISO \(iso)")
        }
        return parts.joined(separator: " · ")
    }

    private func fujiDetailTags(_ fuji: FujiMakerNotes) -> [String] {
        var tags: [String] = []
        if let r = fuji.wbShiftR, let b = fuji.wbShiftB {
            let rStr = r >= 0 ? "+\(r)R" : "\(r)R"
            let bStr = b >= 0 ? "+\(b)B" : "\(b)B"
            tags.append("WB \(rStr)/\(bStr)")
        }
        if let cc = fuji.colorChromeEffect, !cc.isEmpty {
            tags.append("Chrome: \(cc)")
        }
        if let gr = fuji.grainRoughness, !gr.isEmpty, gr.lowercased() != "off" {
            let gs = fuji.grainSize.map { " \($0)" } ?? ""
            tags.append("Grain: \(gr)\(gs)")
        }
        if let h = fuji.highlightTone, let s = fuji.shadowTone {
            tags.append(String(format: "H%+.1f / S%+.1f", h, s))
        }
        return tags
    }
}

/// High-speed SwiftUI `Canvas` drawing the 256-bin R, G, B, and Luminance curves.
struct HistogramPlotCanvas: View {
    let histogram: GPUHistogramResult

    var body: some View {
        Canvas { context, size in
            let w = size.width
            let h = size.height
            guard w > 4, h > 4 else { return }

            // Subtle tonal zone vertical dividers (Blacks | Shadows | Midtones | Highlights | Whites)
            for i in 1...3 {
                let x = w * CGFloat(i) / 4.0
                var gridPath = Path()
                gridPath.move(to: CGPoint(x: x, y: 0))
                gridPath.addLine(to: CGPoint(x: x, y: h))
                context.stroke(gridPath, with: .color(Color.white.opacity(0.06)), lineWidth: 1)
            }

            // Compute robust peak excluding extreme 0 & 255 clip spikes so midtones remain readable
            let innerPeak = max(
                1,
                max(
                    histogram.histogramR[2..<254].max() ?? 1,
                    max(
                        histogram.histogramG[2..<254].max() ?? 1,
                        max(
                            histogram.histogramB[2..<254].max() ?? 1,
                            histogram.histogramLuma[2..<254].max() ?? 1
                        )
                    )
                )
            )
            let peak = Double(innerPeak) * 1.05

            func makePath(bins: [Int]) -> Path {
                var path = Path()
                path.move(to: CGPoint(x: 0, y: h))
                for i in 0..<min(256, bins.count) {
                    let x = w * CGFloat(i) / 255.0
                    let norm = min(1.0, Double(bins[i]) / peak)
                    let y = h - CGFloat(norm) * h
                    path.addLine(to: CGPoint(x: x, y: y))
                }
                path.addLine(to: CGPoint(x: w, y: h))
                path.closeSubpath()
                return path
            }

            // Additive screen-like channel layers
            context.fill(makePath(bins: histogram.histogramR), with: .color(Color(red: 0.92, green: 0.25, blue: 0.25, opacity: 0.36)))
            context.fill(makePath(bins: histogram.histogramG), with: .color(Color(red: 0.25, green: 0.85, blue: 0.38, opacity: 0.34)))
            context.fill(makePath(bins: histogram.histogramB), with: .color(Color(red: 0.28, green: 0.55, blue: 0.98, opacity: 0.36)))
            context.stroke(makePath(bins: histogram.histogramLuma), with: .color(Color.white.opacity(0.45)), lineWidth: 1)
        }
    }
}
