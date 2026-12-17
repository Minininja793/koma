import AppKit
import KomaCore
import KomaMetal
import Metal
import MetalKit
import SwiftUI

/// Layout geometry computed in both view points and physical Retina drawable pixels.
struct CanvasImageLayout: Equatable {
    let drawableSize: CGSize
    let backingScale: CGFloat
    let nativePixelSize: CGSize
    let effectiveScale: Double
    let imageRectPoints: CGRect
    let imageRectPixels: CGRect

    static let empty = CanvasImageLayout(
        drawableSize: .zero,
        backingScale: 2.0,
        nativePixelSize: .zero,
        effectiveScale: 1.0,
        imageRectPoints: .zero,
        imageRectPixels: .zero
    )
}

/// Custom `MTKView` subclass implementing event-driven 0%-idle-GPU rendering,
/// pixel-accurate Retina 1:1 loupe math, native trackpad pinch-to-zoom (`magnify(with:)`),
/// two-finger inertial pan (`scrollWheel(with:)`), and double-click Fit ↔ 100% toggling.
final class KomaCanvasNSView: MTKView, MTKViewDelegate {
    var renderer: CanvasRenderer?
    weak var studioModel: StudioModel?

    var afterTexture: (any MTLTexture)?
    var beforeTexture: (any MTLTexture)?
    var nativeWidth: Int = 0
    var nativeHeight: Int = 0
    var proxyWidth: Int = 0
    var proxyHeight: Int = 0
    var inputIsLinear: Bool = false
    var inputIsSRGB: Bool = false
    var showClipping: Bool = false
    var compareMode: BeforeAfterMode = .off
    var splitPosition: Double = 0.5
    var isCropMode: Bool = false
    var zoomMode: CanvasZoomMode = .fit
    var zoomScale: Double = 1.0
    var panOffset: CGSize = .zero

    var onLayoutChanged: ((CanvasImageLayout) -> Void)?
    var onSplitChanged: ((Double) -> Void)?
    var onZoomChanged: ((CanvasZoomMode, Double, CGSize) -> Void)?
    var onRequestFullRes: (() -> Void)?

    private var lastLayout: CanvasImageLayout = .empty
    private var isDraggingPan: Bool = false
    private var isDraggingSplit: Bool = false
    private var dragStartPoint: NSPoint = .zero
    private var dragStartPan: CGSize = .zero

    override var acceptsFirstResponder: Bool { true }

    init(frame: CGRect, device: any MTLDevice, commandQueue: any MTLCommandQueue) {
        super.init(frame: frame, device: device)
        self.delegate = self
        self.colorPixelFormat = .rgba16Float
        self.colorspace = CGColorSpace(name: CGColorSpace.extendedLinearDisplayP3)
        self.clearColor = MTLClearColor(red: 0.01033, green: 0.01033, blue: 0.01033, alpha: 1.0)
        // Event-driven rendering: 0% idle GPU usage; redraws only on setNeedsDisplay
        self.isPaused = true
        self.enableSetNeedsDisplay = true
        self.framebufferOnly = true
        self.wantsLayer = true
        if let metalLayer = self.layer as? CAMetalLayer {
            metalLayer.wantsExtendedDynamicRangeContent = true
            metalLayer.pixelFormat = .rgba16Float
            metalLayer.colorspace = CGColorSpace(name: CGColorSpace.extendedLinearDisplayP3)
        }
        self.renderer = try? CanvasRenderer(device: device, commandQueue: commandQueue)
    }

    required init(coder: NSCoder) {
        fatalError("init(coder:) not supported")
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        if let metalLayer = self.layer as? CAMetalLayer {
            metalLayer.wantsExtendedDynamicRangeContent = true
        }
        needsDisplay = true
    }

    // MARK: - Pixel-Accurate Retina Layout

    func computeLayout() -> CanvasImageLayout {
        let scale = window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2.0
        let dw = max(1.0, bounds.width * scale)
        let dh = max(1.0, bounds.height * scale)

        let nW = CGFloat(max(nativeWidth, afterTexture?.width ?? 0))
        let nH = CGFloat(max(nativeHeight, afterTexture?.height ?? 0))
        guard nW > 0, nH > 0 else { return .empty }

        let padPx = 28.0 * scale
        let fitScale = min(max(0.01, (dw - padPx) / nW), max(0.01, (dh - padPx) / nH))

        let effectiveScale: Double
        let clampedPan: CGSize
        switch zoomMode {
        case .fit:
            effectiveScale = Double(fitScale)
            clampedPan = .zero
        case .actualPixels:
            effectiveScale = 1.0
            clampedPan = clampPan(panOffset, imgW: nW, imgH: nH, dw: dw, dh: dh)
        case .custom(let s):
            effectiveScale = max(Double(fitScale) * 0.5, min(8.0, s))
            clampedPan = clampPan(
                panOffset,
                imgW: nW * CGFloat(effectiveScale),
                imgH: nH * CGFloat(effectiveScale),
                dw: dw,
                dh: dh
            )
        }

        let imgWPx = nW * CGFloat(effectiveScale)
        let imgHPx = nH * CGFloat(effectiveScale)
        let originXPx = (dw - imgWPx) * 0.5 + clampedPan.width * scale
        let originYPx = (dh - imgHPx) * 0.5 + clampedPan.height * scale

        let rectPx = CGRect(x: originXPx, y: originYPx, width: imgWPx, height: imgHPx)
        let rectPts = CGRect(
            x: originXPx / scale,
            y: originYPx / scale,
            width: imgWPx / scale,
            height: imgHPx / scale
        )

        return CanvasImageLayout(
            drawableSize: CGSize(width: dw, height: dh),
            backingScale: scale,
            nativePixelSize: CGSize(width: nW, height: nH),
            effectiveScale: effectiveScale,
            imageRectPoints: rectPts,
            imageRectPixels: rectPx
        )
    }

    private func clampPan(_ pan: CGSize, imgW: CGFloat, imgH: CGFloat, dw: CGFloat, dh: CGFloat) -> CGSize {
        let scale = window?.backingScaleFactor ?? 2.0
        let maxPanX = max(0, (imgW - dw * 0.5) / (2.0 * scale))
        let maxPanY = max(0, (imgH - dh * 0.5) / (2.0 * scale))
        return CGSize(
            width: max(-maxPanX, min(maxPanX, pan.width)),
            height: max(-maxPanY, min(maxPanY, pan.height))
        )
    }

    private func checkFullResThreshold(effectiveScale: Double) {
        guard nativeWidth > 0, proxyWidth > 0, proxyWidth < nativeWidth else { return }
        let proxyRatio = Double(proxyWidth) / Double(nativeWidth)
        if effectiveScale > proxyRatio * 1.05 {
            onRequestFullRes?()
        }
    }

    // MARK: - MTKViewDelegate

    func mtkView(_ view: MTKView, drawableSizeWillChange size: CGSize) {
        needsDisplay = true
    }

    func draw(in view: MTKView) {
        let layout = computeLayout()
        if layout != lastLayout {
            lastLayout = layout
            DispatchQueue.main.async { [weak self] in
                self?.onLayoutChanged?(layout)
            }
        }

        let compareCode: UInt32
        switch compareMode {
        case .off: compareCode = 0
        case .toggleHold: compareCode = 1
        case .split: compareCode = 2
        }

        let splitPixel = Float(layout.imageRectPixels.minX + layout.imageRectPixels.width * CGFloat(splitPosition))

        let uniforms = CanvasUniforms(
            viewportSize: SIMD2<Float>(Float(layout.drawableSize.width), Float(layout.drawableSize.height)),
            imageOrigin: SIMD2<Float>(Float(layout.imageRectPixels.origin.x), Float(layout.imageRectPixels.origin.y)),
            imageSize: SIMD2<Float>(Float(layout.imageRectPixels.width), Float(layout.imageRectPixels.height)),
            splitXPixel: splitPixel,
            compareMode: compareCode,
            inputIsLinear: inputIsLinear ? 1 : 0,
            inputIsSRGB: inputIsSRGB ? 1 : 0,
            showClipping: showClipping ? 1 : 0,
            hasBeforeTexture: beforeTexture != nil ? 1 : 0
        )

        // Use nearest-neighbor magnification above 200% so pixel inspection is razor sharp
        renderer?.draw(
            in: view,
            afterTexture: afterTexture,
            beforeTexture: beforeTexture,
            uniforms: uniforms,
            useNearestMag: layout.effectiveScale >= 2.0
        )
    }

    // MARK: - Native macOS Gestures & Pointer Interaction

    override func magnify(with event: NSEvent) {
        guard afterTexture != nil else { return }
        let layout = computeLayout()
        let oldScale = layout.effectiveScale
        let factor = max(0.25, 1.0 + Double(event.magnification))
        let newScale = max(0.05, min(8.0, oldScale * factor))

        // Anchor zoom at cursor location
        let loc = convert(event.locationInWindow, from: nil)
        let topLeftY = bounds.height - loc.y
        let cursorFromCenterX = loc.x - bounds.width * 0.5
        let cursorFromCenterY = topLeftY - bounds.height * 0.5

        let ratio = newScale / max(oldScale, 1e-6)
        let newPan = CGSize(
            width: cursorFromCenterX - (cursorFromCenterX - panOffset.width) * ratio,
            height: cursorFromCenterY - (cursorFromCenterY - panOffset.height) * ratio
        )

        let fitScale = computeFitScale()
        if newScale <= fitScale * 1.01 {
            zoomMode = .fit
            zoomScale = fitScale
            panOffset = .zero
        } else {
            zoomMode = .custom(newScale)
            zoomScale = newScale
            panOffset = newPan
        }

        checkFullResThreshold(effectiveScale: newScale)
        onZoomChanged?(zoomMode, zoomScale, panOffset)
        needsDisplay = true
    }

    override func scrollWheel(with event: NSEvent) {
        guard afterTexture != nil else { return }

        // Option or Command + scroll wheel performs smooth zoom
        if event.modifierFlags.contains(.option) || event.modifierFlags.contains(.command) {
            let layout = computeLayout()
            let delta = Double(event.scrollingDeltaY) * (event.hasPreciseScrollingDeltas ? 0.005 : 0.04)
            let newScale = max(0.05, min(8.0, layout.effectiveScale * exp(delta)))
            let fitScale = computeFitScale()
            if newScale <= fitScale * 1.01 {
                zoomMode = .fit
                zoomScale = fitScale
                panOffset = .zero
            } else {
                zoomMode = .custom(newScale)
                zoomScale = newScale
            }
            checkFullResThreshold(effectiveScale: newScale)
            onZoomChanged?(zoomMode, zoomScale, panOffset)
            needsDisplay = true
            return
        }

        // Two-finger inertial trackpad pan (when zoomed beyond Fit)
        guard zoomMode != .fit else { return }
        let mult: CGFloat = event.hasPreciseScrollingDeltas ? 1.0 : 12.0
        let proposed = CGSize(
            width: panOffset.width + event.scrollingDeltaX * mult,
            height: panOffset.height + event.scrollingDeltaY * mult
        )
        let layout = computeLayout()
        panOffset = clampPan(
            proposed,
            imgW: layout.imageRectPixels.width,
            imgH: layout.imageRectPixels.height,
            dw: layout.drawableSize.width,
            dh: layout.drawableSize.height
        )
        onZoomChanged?(zoomMode, zoomScale, panOffset)
        needsDisplay = true
    }

    override func mouseDown(with event: NSEvent) {
        guard afterTexture != nil, !isCropMode else { return }
        let loc = convert(event.locationInWindow, from: nil)
        let topLeftLoc = CGPoint(x: loc.x, y: bounds.height - loc.y)
        let layout = computeLayout()

        // Double-click toggles Fit <-> 100% Loupe centered on clicked point
        if event.clickCount == 2 {
            if zoomMode == .fit {
                let targetScale = 1.0
                let ratio = targetScale / max(layout.effectiveScale, 1e-6)
                let dx = topLeftLoc.x - bounds.width * 0.5
                let dy = topLeftLoc.y - bounds.height * 0.5
                zoomMode = .actualPixels
                zoomScale = targetScale
                panOffset = CGSize(width: -dx * (ratio - 1.0), height: -dy * (ratio - 1.0))
                checkFullResThreshold(effectiveScale: targetScale)
            } else {
                zoomMode = .fit
                zoomScale = computeFitScale()
                panOffset = .zero
            }
            onZoomChanged?(zoomMode, zoomScale, panOffset)
            needsDisplay = true
            return
        }

        // Check if clicking near Before/After split divider
        if compareMode == .split && beforeTexture != nil {
            let splitX = layout.imageRectPoints.minX + layout.imageRectPoints.width * CGFloat(splitPosition)
            if abs(topLeftLoc.x - splitX) <= 14.0 {
                isDraggingSplit = true
                NSCursor.resizeLeftRight.push()
                return
            }
        }

        // Otherwise drag to pan when zoomed in
        if zoomMode != .fit {
            isDraggingPan = true
            dragStartPoint = topLeftLoc
            dragStartPan = panOffset
            NSCursor.closedHand.push()
        }
    }

    override func mouseDragged(with event: NSEvent) {
        let loc = convert(event.locationInWindow, from: nil)
        let topLeftLoc = CGPoint(x: loc.x, y: bounds.height - loc.y)
        let layout = computeLayout()

        if isDraggingSplit {
            let w = max(1.0, layout.imageRectPoints.width)
            let frac = Double((topLeftLoc.x - layout.imageRectPoints.minX) / w)
            splitPosition = max(0.02, min(0.98, frac))
            onSplitChanged?(splitPosition)
            needsDisplay = true
            return
        }

        if isDraggingPan {
            let dx = topLeftLoc.x - dragStartPoint.x
            let dy = topLeftLoc.y - dragStartPoint.y
            panOffset = clampPan(
                CGSize(width: dragStartPan.width + dx, height: dragStartPan.height + dy),
                imgW: layout.imageRectPixels.width,
                imgH: layout.imageRectPixels.height,
                dw: layout.drawableSize.width,
                dh: layout.drawableSize.height
            )
            onZoomChanged?(zoomMode, zoomScale, panOffset)
            needsDisplay = true
        }
    }

    override func mouseUp(with event: NSEvent) {
        if isDraggingSplit || isDraggingPan {
            NSCursor.pop()
        }
        isDraggingSplit = false
        isDraggingPan = false
    }

    private func computeFitScale() -> Double {
        let scale = window?.backingScaleFactor ?? 2.0
        let dw = max(1.0, bounds.width * scale)
        let dh = max(1.0, bounds.height * scale)
        let nW = CGFloat(max(1, nativeWidth))
        let nH = CGFloat(max(1, nativeHeight))
        let padPx = 28.0 * scale
        return Double(min(max(0.01, (dw - padPx) / nW), max(0.01, (dh - padPx) / nH)))
    }
}

/// `NSViewRepresentable` bridge hosting `KomaCanvasNSView` inside SwiftUI `DevelopView`.
struct MetalPhotoCanvasRepresentable: NSViewRepresentable {
    let model: StudioModel
    @Binding var canvasLayout: CanvasImageLayout

    func makeNSView(context: Context) -> KomaCanvasNSView {
        let device = model.engine?.device ?? MTLCreateSystemDefaultDevice()!
        let queue = model.engine?.commandQueue ?? device.makeCommandQueue()!
        let view = KomaCanvasNSView(frame: .zero, device: device, commandQueue: queue)
        view.studioModel = model
        view.onLayoutChanged = { layout in
            if canvasLayout != layout {
                canvasLayout = layout
            }
        }
        view.onSplitChanged = { frac in
            model.splitPosition = frac
        }
        view.onZoomChanged = { mode, scale, pan in
            model.zoomMode = mode
            model.zoomScale = scale
            model.panOffset = pan
        }
        view.onRequestFullRes = {
            model.requestFullResolutionIfNeeded()
        }
        return view
    }

    func updateNSView(_ view: KomaCanvasNSView, context: Context) {
        let _ = model.renderVersion // establish @Observable dependency
        view.afterTexture = model.renderedAfterTexture
        view.beforeTexture = model.renderedBeforeTexture

        if let source = model.activeSourceDecoded {
            var geom = model.displayedRecipe.geometry
            if model.isCropMode {
                geom.crop = .full
            }
            let dims = MetalRenderEngine.outputDimensions(
                sourceWidth: source.nativeWidth,
                sourceHeight: source.nativeHeight,
                geometry: geom
            )
            view.nativeWidth = dims.width
            view.nativeHeight = dims.height
            view.proxyWidth = source.width
            view.proxyHeight = source.height
        } else {
            view.nativeWidth = 0
            view.nativeHeight = 0
            view.proxyWidth = 0
            view.proxyHeight = 0
        }

        view.inputIsLinear = model.renderedTexturesAreLinear
        view.inputIsSRGB = (!model.renderedTexturesAreLinear && model.outputColorSpace == .sRGB)
        view.showClipping = model.showClippingOverlay
        view.compareMode = model.beforeAfterMode
        view.splitPosition = model.splitPosition
        view.isCropMode = model.isCropMode || model.isColorPickerMode || model.isGuidedPerspectiveMode
        view.zoomMode = model.zoomMode
        view.zoomScale = model.zoomScale
        view.panOffset = model.panOffset
        view.needsDisplay = true
    }
}

/// Complete Develop photo canvas combining the zero-copy `MTKView`, draggable Before/After
/// split handle & labels, interactive Crop overlay, loading indicator, and telemetry HUD.
struct MetalPhotoCanvasView: View {
    @Bindable var model: StudioModel
    @UIState private var canvasLayout: CanvasImageLayout = .empty

    var body: some View {
        ZStack {
            KomaTheme.canvasBackground

            if model.activeEntry == nil {
                emptyState
            } else {
                MetalPhotoCanvasRepresentable(model: model, canvasLayout: $canvasLayout)

                // Interactive Before/After split overlay pills & grab handle
                if model.beforeAfterMode == .split && model.renderedBeforeTexture != nil
                    && !model.isCropMode && !model.isColorPickerMode && !model.isGuidedPerspectiveMode
                {
                    splitOverlay
                } else if model.beforeAfterMode == .toggleHold && model.renderedBeforeTexture != nil {
                    beforeHoldBadge
                }

                // Automatic crisp rectilinear alignment grid while adjusting perspective/straighten or in Guided mode
                if (model.isAdjustingPerspective || model.isGuidedPerspectiveMode)
                    && !model.isCropMode
                    && canvasLayout.imageRectPoints.width > 10
                {
                    PerspectiveGridOverlayView(imageRect: canvasLayout.imageRectPoints)
                }

                // Interactive non-destructive Crop & Straighten overlay
                if model.isCropMode && canvasLayout.imageRectPoints.width > 10 {
                    CropOverlayView(
                        model: model,
                        imageRect: canvasLayout.imageRectPoints
                    )
                }

                // Interactive Guided Upright Lines perspective overlay
                if model.isGuidedPerspectiveMode && canvasLayout.imageRectPoints.width > 10 {
                    GuidedLinesOverlayView(
                        model: model,
                        imageRect: canvasLayout.imageRectPoints
                    )
                }

                // Interactive Canvas Color Eyedropper (Targeted Adjustment Tool) overlay
                if model.isColorPickerMode && canvasLayout.imageRectPoints.width > 10 {
                    ColorEyedropperOverlayView(
                        model: model,
                        imageRect: canvasLayout.imageRectPoints
                    )
                }

                // Loading spinner while decoding initial proxy
                if model.isLoadingPhoto {
                    VStack(spacing: 8) {
                        ProgressView()
                            .controlSize(.regular)
                        Text("Decoding \(model.activeEntry?.filename ?? "photo")…")
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(KomaTheme.textSecondary)
                    }
                    .padding(.horizontal, 16)
                    .padding(.vertical, 12)
                    .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 8))
                }

                // Bottom-left telemetry HUD (zoom %, resolution, color space, GPU ms)
                VStack {
                    Spacer()
                    HStack {
                        canvasHUD
                        Spacer()
                    }
                    .padding(10)
                }
            }
        }
        .clipped()
    }

    private var emptyState: some View {
        VStack(spacing: 12) {
            Image(systemName: "photo.on.rectangle.angled")
                .font(.system(size: 38, weight: .light))
                .foregroundStyle(KomaTheme.textMuted)
            Text("No Photo Selected")
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(KomaTheme.textPrimary)
            Text("Open a folder (⌘O) or select a photo from Grid View (G).")
                .font(.system(size: 12))
                .foregroundStyle(KomaTheme.textSecondary)
            Button("Open Photo Folder…") {
                model.presentOpenFolderPanel()
            }
            .buttonStyle(.borderedProminent)
            .tint(KomaTheme.emerald)
        }
    }

    private var splitOverlay: some View {
        let rect = canvasLayout.imageRectPoints
        let splitX = rect.minX + rect.width * CGFloat(model.splitPosition)

        return ZStack(alignment: .topLeading) {
            // Left "Before" pill
            Text(beforeLabel)
                .font(KomaTheme.badgeFont)
                .foregroundStyle(KomaTheme.textPrimary)
                .padding(.horizontal, 8)
                .padding(.vertical, 4)
                .background(Color.black.opacity(0.68), in: Capsule())
                .position(x: rect.minX + 64, y: rect.minY + 22)

            // Right "After" pill
            Text(afterLabel)
                .font(KomaTheme.badgeFont)
                .foregroundStyle(Color.black)
                .padding(.horizontal, 8)
                .padding(.vertical, 4)
                .background(
                    (model.activeProposal != nil ? KomaTheme.amber : KomaTheme.emerald).opacity(0.92),
                    in: Capsule()
                )
                .position(x: rect.maxX - 68, y: rect.minY + 22)

            // Center draggable circular grab handle
            Circle()
                .fill(Color.white.opacity(0.95))
                .frame(width: 24, height: 24)
                .overlay(
                    Image(systemName: "arrow.left.and.right")
                        .font(.system(size: 10, weight: .bold))
                        .foregroundStyle(Color.black)
                )
                .shadow(color: .black.opacity(0.45), radius: 4, y: 1)
                .position(x: splitX, y: rect.midY)
                .gesture(
                    DragGesture(minimumDistance: 0)
                        .onChanged { value in
                            let w = max(1.0, rect.width)
                            let frac = Double((value.location.x - rect.minX) / w)
                            model.splitPosition = max(0.02, min(0.98, frac))
                            model.renderVersion &+= 1
                        }
                )
        }
        .allowsHitTesting(true)
    }

    private var beforeHoldBadge: some View {
        VStack {
            Text("BEFORE — \(beforeLabel)")
                .font(.system(size: 11, weight: .bold, design: .rounded))
                .foregroundStyle(Color.black)
                .padding(.horizontal, 10)
                .padding(.vertical, 5)
                .background(KomaTheme.amber, in: Capsule())
                .padding(.top, 14)
            Spacer()
        }
    }

    private var beforeLabel: String {
        switch model.beforeSource {
        case .neutral: return "BEFORE · Neutral"
        case .soocCompanion: return "BEFORE · SOOC JPEG"
        case .activeBeforeProposal: return "CURRENT EDIT"
        }
    }

    private var afterLabel: String {
        if let proposal = model.activeProposal {
            return "PROPOSAL · \(proposal.title.prefix(18))"
        }
        return "AFTER · Edited"
    }

    private var canvasHUD: some View {
        HStack(spacing: 8) {
            // Zoom %
            let pct = Int((canvasLayout.effectiveScale * 100.0).rounded())
            Button {
                if model.zoomMode == .fit {
                    model.setZoom100()
                } else {
                    model.setZoomFit()
                }
            } label: {
                Text(model.zoomMode == .fit ? "Fit (\(pct)%)" : "\(pct)%")
                    .font(KomaTheme.monoReadoutFont)
                    .foregroundStyle(KomaTheme.textPrimary)
            }
            .buttonStyle(.plain)
            .help("Click to toggle Fit / 100% Retina Loupe")

            if let source = model.activeSourceDecoded {
                Divider().frame(height: 10)
                Text("\(source.nativeWidth)×\(source.nativeHeight)")
                    .font(KomaTheme.monoReadoutFont)
                    .foregroundStyle(KomaTheme.textSecondary)

                if model.isLoadingFullRes {
                    Text("Loading Full Res…")
                        .font(KomaTheme.badgeFont)
                        .foregroundStyle(KomaTheme.amber)
                } else if model.fullResDecoded != nil && !source.isProxy {
                    Text("FULL")
                        .font(KomaTheme.badgeFont)
                        .foregroundStyle(KomaTheme.emerald)
                } else if source.isProxy {
                    Text("PROXY \(source.width)px")
                        .font(KomaTheme.badgeFont)
                        .foregroundStyle(KomaTheme.textMuted)
                }
            }

            Divider().frame(height: 10)

            let csLabel: String = {
                if model.edrEnabled && model.outputColorSpace == .displayP3 {
                    return "EDR P3"
                }
                return model.outputColorSpace == .sRGB ? "sRGB" : "Display P3"
            }()
            Text(csLabel)
                .font(KomaTheme.badgeFont)
                .foregroundStyle(model.edrEnabled && model.outputColorSpace == .displayP3 ? KomaTheme.emerald : KomaTheme.textSecondary)

            if model.lastRenderTimeMs > 0 {
                Divider().frame(height: 10)
                Text(String(format: "%.1f ms", model.lastRenderTimeMs))
                    .font(KomaTheme.monoReadoutFont)
                    .foregroundStyle(KomaTheme.textMuted)
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 5)
        .background(Color.black.opacity(0.68), in: RoundedRectangle(cornerRadius: 6, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 6, style: .continuous)
                .strokeBorder(KomaTheme.hairline, lineWidth: 1)
        )
    }
}
