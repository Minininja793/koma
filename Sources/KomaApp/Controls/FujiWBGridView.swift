import SwiftUI

/// Interactive 2D Fujifilm White Balance Shift Pad (`R: -9..+9`, `B: -9..+9`).
///
/// Mirrors Fujifilm's in-camera WB Shift grid:
/// - Horizontal axis: Cyan (`-9R`) ← 0 → Red (`+9R`)
/// - Vertical axis: Yellow/Amber (`-9B`, bottom) ← 0 → Blue (`+9B`, top)
/// Supports drag with integer snap, double-click reset to `(0, 0)`, and displays
/// a visual proposal vector when an agent suggests a WB shift.
struct FujiWBGridView: View {
    let redShift: Int
    let blueShift: Int
    var baseRedShift: Int? = nil
    var baseBlueShift: Int? = nil
    var isProposalModified: Bool = false
    let onChanged: (Int, Int) -> Void
    let onEditingBegan: () -> Void
    let onEditingEnded: () -> Void

    @UIState private var isDragging = false

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                if isProposalModified {
                    Circle()
                        .fill(KomaTheme.amber)
                        .frame(width: 5, height: 5)
                }
                Text("Fuji WB Shift")
                    .font(KomaTheme.controlLabelFont)
                    .foregroundStyle((redShift != 0 || blueShift != 0) ? KomaTheme.textPrimary : KomaTheme.textSecondary)
                Spacer()
                if isProposalModified, let bR = baseRedShift, let bB = baseBlueShift {
                    let dR = redShift - bR
                    let dB = blueShift - bB
                    Text("\(signed(dR))R / \(signed(dB))B")
                        .font(.system(size: 9, weight: .bold, design: .monospaced))
                        .foregroundStyle(Color.black)
                        .padding(.horizontal, 5)
                        .padding(.vertical, 1)
                        .background(KomaTheme.amber, in: Capsule())
                }
                Text("R \(signed(redShift))  B \(signed(blueShift))")
                    .font(KomaTheme.monoReadoutFont)
                    .foregroundStyle((redShift != 0 || blueShift != 0) ? KomaTheme.emerald : KomaTheme.textMuted)
            }

            GeometryReader { geo in
                let size = min(geo.size.width, geo.size.height)
                let pad: CGFloat = 14
                let inner = max(10, size - pad * 2)

                ZStack {
                    // Subtle 4-corner color-tinted studio backdrop
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .fill(Color(hex: 0x171717))
                        .overlay(
                            LinearGradient(
                                colors: [Color.cyan.opacity(0.16), Color.clear, Color.red.opacity(0.18)],
                                startPoint: .leading,
                                endPoint: .trailing
                            )
                            .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                        )
                        .overlay(
                            LinearGradient(
                                colors: [Color.blue.opacity(0.18), Color.clear, Color.yellow.opacity(0.16)],
                                startPoint: .top,
                                endPoint: .bottom
                            )
                            .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                        )
                        .overlay(
                            RoundedRectangle(cornerRadius: 6, style: .continuous)
                                .strokeBorder(isProposalModified ? KomaTheme.amber.opacity(0.75) : KomaTheme.hairline, lineWidth: 1)
                        )

                    // Grid lines & axes
                    Canvas { ctx, sz in
                        let rect = CGRect(x: pad, y: pad, width: sz.width - pad * 2, height: sz.height - pad * 2)
                        let stepX = rect.width / 18.0
                        let stepY = rect.height / 18.0

                        // Minor ticks every 3 steps
                        for i in stride(from: -9, through: 9, by: 3) {
                            let gx = rect.minX + CGFloat(i + 9) * stepX
                            let gy = rect.minY + CGFloat(9 - i) * stepY
                            let isCenter = (i == 0)
                            let color = isCenter ? Color.white.opacity(0.32) : Color.white.opacity(0.08)

                            var vPath = Path()
                            vPath.move(to: CGPoint(x: gx, y: rect.minY))
                            vPath.addLine(to: CGPoint(x: gx, y: rect.maxY))
                            ctx.stroke(vPath, with: .color(color), lineWidth: isCenter ? 1.2 : 0.75)

                            var hPath = Path()
                            hPath.move(to: CGPoint(x: rect.minX, y: gy))
                            hPath.addLine(to: CGPoint(x: rect.maxX, y: gy))
                            ctx.stroke(hPath, with: .color(color), lineWidth: isCenter ? 1.2 : 0.75)
                        }

                        // Dashed proposal delta vector from base -> proposed
                        if isProposalModified, let bR = baseRedShift, let bB = baseBlueShift {
                            let p0 = CGPoint(
                                x: rect.minX + CGFloat(bR + 9) * stepX,
                                y: rect.minY + CGFloat(9 - bB) * stepY
                            )
                            let p1 = CGPoint(
                                x: rect.minX + CGFloat(redShift + 9) * stepX,
                                y: rect.minY + CGFloat(9 - blueShift) * stepY
                            )
                            var line = Path()
                            line.move(to: p0)
                            line.addLine(to: p1)
                            ctx.stroke(line, with: .color(KomaTheme.amber.opacity(0.85)), style: StrokeStyle(lineWidth: 1.5, dash: [3, 2]))
                            ctx.fill(Path(ellipseIn: CGRect(x: p0.x - 3, y: p0.y - 3, width: 6, height: 6)), with: .color(Color.white.opacity(0.5)))
                        }
                    }

                    // Axis labels (B / Ye / Cy / R)
                    Text("B").font(.system(size: 8, weight: .bold)).foregroundStyle(Color.blue.opacity(0.85))
                        .position(x: geo.size.width * 0.5, y: 7)
                    Text("Ye").font(.system(size: 8, weight: .bold)).foregroundStyle(Color.yellow.opacity(0.85))
                        .position(x: geo.size.width * 0.5, y: geo.size.height - 7)
                    Text("Cy").font(.system(size: 8, weight: .bold)).foregroundStyle(Color.cyan.opacity(0.85))
                        .position(x: 9, y: geo.size.height * 0.5)
                    Text("R").font(.system(size: 8, weight: .bold)).foregroundStyle(Color.red.opacity(0.85))
                        .position(x: geo.size.width - 8, y: geo.size.height * 0.5)

                    // Draggable handle dot
                    let dotX = pad + (CGFloat(redShift + 9) / 18.0) * (geo.size.width - pad * 2)
                    let dotY = pad + (CGFloat(9 - blueShift) / 18.0) * (geo.size.height - pad * 2)
                    Circle()
                        .fill(isProposalModified ? KomaTheme.amber : KomaTheme.emerald)
                        .frame(width: 11, height: 11)
                        .overlay(Circle().stroke(Color.white, lineWidth: 1.5))
                        .shadow(color: .black.opacity(0.6), radius: 2)
                        .position(x: dotX, y: dotY)
                        .accessibilityLabel("WB Shift R \(redShift) B \(blueShift)")
                }
                .contentShape(Rectangle())
                .gesture(
                    DragGesture(minimumDistance: 0)
                        .onChanged { value in
                            if !isDragging {
                                isDragging = true
                                onEditingBegan()
                            }
                            let rectW = max(1, geo.size.width - pad * 2)
                            let rectH = max(1, geo.size.height - pad * 2)
                            let normX = (value.location.x - pad) / rectW
                            let normY = (value.location.y - pad) / rectH
                            let r = max(-9, min(9, Int((normX * 18.0 - 9.0).rounded())))
                            let b = max(-9, min(9, Int((9.0 - normY * 18.0).rounded())))
                            if r != redShift || b != blueShift {
                                onChanged(r, b)
                            }
                        }
                        .onEnded { _ in
                            isDragging = false
                            onEditingEnded()
                        }
                )
                .onTapGesture(count: 2) {
                    onEditingBegan()
                    onChanged(0, 0)
                    onEditingEnded()
                }
                .frame(width: geo.size.width, height: inner + pad * 2)
            }
            .frame(height: 132)
        }
        .help("Fujifilm 2D White Balance Shift (-9..+9 Red/Blue). Drag to fine-tune color cast; double-click to reset to (0, 0).")
    }

    private func signed(_ v: Int) -> String {
        v >= 0 ? "+\(v)" : "\(v)"
    }
}
