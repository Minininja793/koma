import KomaCore
import SwiftUI

/// Interactive non-destructive Crop & Straighten overlay rendered atop the Metal photo canvas.
///
/// Features dimmed exterior mask, rule-of-thirds grid, 8 corner/edge handles, aspect-ratio locking,
/// and drag-to-reposition interior box, writing directly to `recipe.geometry.crop` (`[0, 1]`).
struct CropOverlayView: View {
    @Bindable var model: StudioModel
    let imageRect: CGRect

    @UIState private var dragStartCrop: CropRect?

    private enum Handle {
        case topLeft, topRight, bottomLeft, bottomRight
        case top, bottom, left, right
        case move
    }

    private var crop: CropRect {
        model.displayedRecipe.geometry.crop
    }

    private var cropScreenRect: CGRect {
        CGRect(
            x: imageRect.minX + CGFloat(crop.x) * imageRect.width,
            y: imageRect.minY + CGFloat(crop.y) * imageRect.height,
            width: CGFloat(crop.width) * imageRect.width,
            height: CGFloat(crop.height) * imageRect.height
        )
    }

    var body: some View {
        GeometryReader { _ in
            let rect = cropScreenRect
            ZStack(alignment: .topLeading) {
                // Dimmed exterior matte around crop region
                Path { path in
                    path.addRect(imageRect)
                    path.addRect(rect)
                }
                .fill(Color.black.opacity(0.62), style: FillStyle(eoFill: true))

                // Rule-of-thirds grid & crisp crop border
                Path { path in
                    path.addRect(rect)
                    let thirdW = rect.width / 3.0
                    let thirdH = rect.height / 3.0
                    for i in 1...2 {
                        let x = rect.minX + thirdW * CGFloat(i)
                        path.move(to: CGPoint(x: x, y: rect.minY))
                        path.addLine(to: CGPoint(x: x, y: rect.maxY))
                        let y = rect.minY + thirdH * CGFloat(i)
                        path.move(to: CGPoint(x: rect.minX, y: y))
                        path.addLine(to: CGPoint(x: rect.maxX, y: y))
                    }
                }
                .stroke(Color.white.opacity(0.65), lineWidth: 1)

                Rectangle()
                    .stroke(Color.white, lineWidth: 1.5)
                    .frame(width: rect.width, height: rect.height)
                    .position(x: rect.midX, y: rect.midY)

                // Move interior gesture area
                Color.clear
                    .contentShape(Rectangle())
                    .frame(width: max(12, rect.width - 20), height: max(12, rect.height - 20))
                    .position(x: rect.midX, y: rect.midY)
                    .gesture(dragGesture(for: .move))

                // 4 Corner handles
                cornerHandle(at: CGPoint(x: rect.minX, y: rect.minY), handle: .topLeft)
                cornerHandle(at: CGPoint(x: rect.maxX, y: rect.minY), handle: .topRight)
                cornerHandle(at: CGPoint(x: rect.minX, y: rect.maxY), handle: .bottomLeft)
                cornerHandle(at: CGPoint(x: rect.maxX, y: rect.maxY), handle: .bottomRight)

                // 4 Edge handles
                edgeHandle(at: CGPoint(x: rect.midX, y: rect.minY), horizontal: true, handle: .top)
                edgeHandle(at: CGPoint(x: rect.midX, y: rect.maxY), horizontal: true, handle: .bottom)
                edgeHandle(at: CGPoint(x: rect.minX, y: rect.midY), horizontal: false, handle: .left)
                edgeHandle(at: CGPoint(x: rect.maxX, y: rect.midY), horizontal: false, handle: .right)

                // Floating Done / Reset bar below crop box
                HStack(spacing: 8) {
                    Text(String(format: "%.0f%% × %.0f%%", crop.width * 100, crop.height * 100))
                        .font(KomaTheme.monoReadoutFont)
                        .foregroundStyle(KomaTheme.textSecondary)
                    Button("Reset Crop") {
                        model.performAtomicEdit(label: "Reset Crop") { recipe in
                            recipe.geometry.crop = .full
                        }
                    }
                    .buttonStyle(.plain)
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(KomaTheme.textPrimary)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                    .background(KomaTheme.controlBackground, in: RoundedRectangle(cornerRadius: 4))

                    Button("Done") {
                        model.toggleCropMode()
                    }
                    .buttonStyle(.plain)
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(Color.black)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 4)
                    .background(KomaTheme.emerald, in: RoundedRectangle(cornerRadius: 4))
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
                .background(Color.black.opacity(0.8), in: RoundedRectangle(cornerRadius: 7))
                .position(x: imageRect.midX, y: min(imageRect.maxY - 22, rect.maxY + 24))
            }
        }
    }

    private func cornerHandle(at point: CGPoint, handle: Handle) -> some View {
        Circle()
            .fill(Color.white)
            .frame(width: 12, height: 12)
            .overlay(Circle().stroke(Color.black.opacity(0.6), lineWidth: 1))
            .position(point)
            .gesture(dragGesture(for: handle))
    }

    private func edgeHandle(at point: CGPoint, horizontal: Bool, handle: Handle) -> some View {
        Capsule()
            .fill(Color.white)
            .frame(width: horizontal ? 24 : 6, height: horizontal ? 6 : 24)
            .overlay(Capsule().stroke(Color.black.opacity(0.5), lineWidth: 0.75))
            .position(point)
            .gesture(dragGesture(for: handle))
    }

    private func dragGesture(for handle: Handle) -> some Gesture {
        DragGesture(minimumDistance: 0)
            .onChanged { value in
                if dragStartCrop == nil {
                    dragStartCrop = crop
                    model.beginEditSession(label: "Crop")
                }
                guard let start = dragStartCrop, imageRect.width > 1, imageRect.height > 1 else { return }
                let dx = Double(value.translation.width / imageRect.width)
                let dy = Double(value.translation.height / imageRect.height)

                let updated = computeUpdatedCrop(start: start, handle: handle, dx: dx, dy: dy)
                model.updateDisplayedRecipe { recipe in
                    recipe.geometry.crop = updated
                }
            }
            .onEnded { _ in
                dragStartCrop = nil
                model.commitEditSession()
            }
    }

    private func computeUpdatedCrop(
        start: CropRect,
        handle: Handle,
        dx: Double,
        dy: Double
    ) -> CropRect {
        let minSize = 0.05
        var x0 = start.x
        var y0 = start.y
        var x1 = start.x + start.width
        var y1 = start.y + start.height

        switch handle {
        case .move:
            let clampedDx = max(-start.x, min(1.0 - x1, dx))
            let clampedDy = max(-start.y, min(1.0 - y1, dy))
            return CropRect(
                x: start.x + clampedDx,
                y: start.y + clampedDy,
                width: start.width,
                height: start.height
            )
        case .topLeft:
            x0 = max(0, min(x1 - minSize, x0 + dx))
            y0 = max(0, min(y1 - minSize, y0 + dy))
        case .topRight:
            x1 = max(x0 + minSize, min(1.0, x1 + dx))
            y0 = max(0, min(y1 - minSize, y0 + dy))
        case .bottomLeft:
            x0 = max(0, min(x1 - minSize, x0 + dx))
            y1 = max(y0 + minSize, min(1.0, y1 + dy))
        case .bottomRight:
            x1 = max(x0 + minSize, min(1.0, x1 + dx))
            y1 = max(y0 + minSize, min(1.0, y1 + dy))
        case .top:
            y0 = max(0, min(y1 - minSize, y0 + dy))
        case .bottom:
            y1 = max(y0 + minSize, min(1.0, y1 + dy))
        case .left:
            x0 = max(0, min(x1 - minSize, x0 + dx))
        case .right:
            x1 = max(x0 + minSize, min(1.0, x1 + dx))
        }

        // Enforce aspect ratio lock when a preset is selected
        let imageAspect = Double(imageRect.width / max(imageRect.height, 1.0))
        if let targetAspect = model.cropAspectPreset.numericRatio(imageAspect: imageAspect) {
            // In normalized coordinates: (w * imgW) / (h * imgH) == targetAspect  =>  w / h == targetAspect / imageAspect
            let normRatio = targetAspect / max(imageAspect, 1e-4)
            var w = x1 - x0
            var h = y1 - y0
            switch handle {
            case .top, .bottom:
                w = min(1.0, h * normRatio)
                let cx = (x0 + x1) * 0.5
                x0 = max(0, min(1.0 - w, cx - w * 0.5))
                x1 = x0 + w
            default:
                h = w / normRatio
                if handle == .topLeft || handle == .topRight {
                    y0 = y1 - h
                    if y0 < 0 {
                        y0 = 0
                        h = y1
                        w = h * normRatio
                        if handle == .topLeft { x0 = x1 - w } else { x1 = x0 + w }
                    }
                } else {
                    y1 = y0 + h
                    if y1 > 1.0 {
                        y1 = 1.0
                        h = 1.0 - y0
                        w = h * normRatio
                        if handle == .bottomLeft { x0 = x1 - w } else { x1 = x0 + w }
                    }
                }
            }
        }

        let finalX = max(0.0, min(0.95, x0))
        let finalY = max(0.0, min(0.95, y0))
        let finalW = max(minSize, min(1.0 - finalX, x1 - finalX))
        let finalH = max(minSize, min(1.0 - finalY, y1 - finalY))
        return CropRect(x: finalX, y: finalY, width: finalW, height: finalH)
    }
}
