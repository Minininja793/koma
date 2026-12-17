import AppKit
import KomaCore
import KomaMetal
import SwiftUI

/// Develop workspace (`D`) combining the top studio toolbar, optional Agent Proposal & Culling
/// Review Banners, center Metal `MTKView` canvas, bottom Filmstrip, and unified right sidebar.
struct DevelopView: View {
    @Bindable var model: StudioModel

    var body: some View {
        HStack(spacing: 0) {
            // Left + Center column (toolbar, banners, Metal canvas, filmstrip)
            VStack(spacing: 0) {
                developToolbar

                // Milestone 5: Non-blocking Proposal Review & Culling Banners above the canvas
                if !model.pendingProposals.isEmpty {
                    ProposalReviewBanner(model: model)
                }

                if let cull = model.activeCullSuggestion, let path = model.activePath {
                    CullingSuggestionBanner(
                        suggestion: cull,
                        onApply: { model.applyCullSuggestion(for: path) },
                        onDismiss: { model.dismissCullSuggestion(for: path) }
                    )
                }

                MetalPhotoCanvasView(model: model)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)

                FilmstripView(model: model)
            }

            // Right unified 8-card Develop sidebar
            DevelopSidebarView(model: model)
        }
    }

    private var developToolbar: some View {
        HStack(spacing: 8) {
            // Before/After split toggle + Before source picker
            StudioPillButton(
                title: "Split Compare",
                systemImage: "rectangle.split.2x1",
                isActive: model.beforeAfterMode == .split,
                activeColor: KomaTheme.emerald
            ) {
                model.toggleBeforeAfterSplit()
            }
            .help("Toggle draggable Before / After split divider (⇧\\). Hold \\ for instant Before peek.")

            if model.beforeAfterMode != .off {
                Picker("Before", selection: Binding(
                    get: { model.beforeSource },
                    set: { src in
                        model.beforeSource = src
                        model.rerenderActivePhoto()
                    }
                )) {
                    Text("Neutral RAW").tag(BeforeSource.neutral)
                    if model.hasCompanionJPEG {
                        Text("SOOC JPEG").tag(BeforeSource.soocCompanion)
                    }
                    if model.activeProposal != nil {
                        Text("Current Edit").tag(BeforeSource.activeBeforeProposal)
                    }
                }
                .labelsHidden()
                .pickerStyle(.menu)
                .frame(width: 118)
                .help("Choose reference image for the Before side")
            }

            // Clipping overlay (`J`)
            StudioPillButton(
                title: "Clip",
                systemImage: "exclamationmark.triangle",
                isActive: model.showClippingOverlay,
                activeColor: KomaTheme.crimson
            ) {
                model.toggleClippingOverlay()
            }
            .help("Toggle GPU Highlight (red) & Shadow (blue) Clipping Overlay (J)")

            // Crop mode (`C`)
            StudioPillButton(
                title: "Crop",
                systemImage: "crop",
                isActive: model.isCropMode,
                activeColor: KomaTheme.emerald
            ) {
                model.toggleCropMode()
            }
            .help("Toggle non-destructive Crop & Straighten overlay (C)")

            // Guided Upright Perspective Lines
            StudioPillButton(
                title: "Upright",
                systemImage: "trapezoid.and.line.vertical",
                isActive: model.isGuidedPerspectiveMode,
                activeColor: KomaTheme.emerald
            ) {
                model.toggleGuidedPerspectiveMode()
            }
            .help("Draw 2–4 Guided Upright lines on the photo to automatically straighten converging edges")

            // Canvas Color Eyedropper (TAT)
            StudioPillButton(
                title: "Eyedropper",
                systemImage: "eyedropper",
                isActive: model.isColorPickerMode,
                activeColor: KomaTheme.emerald
            ) {
                model.toggleColorPickerMode()
            }
            .help("Canvas Color Eyedropper: click and drag up/down directly on a color in the photo")

            Divider().frame(height: 14)

            // Fit / 100% Retina Loupe
            StudioPillButton(
                title: "Fit",
                isActive: model.zoomMode == .fit
            ) {
                model.setZoomFit()
            }
            .help("Fit image to viewport (⌘0)")

            StudioPillButton(
                title: "100%",
                isActive: model.zoomMode == .actualPixels
            ) {
                model.setZoom100()
            }
            .help("1:1 physical Retina pixel loupe (⌘1) — loads full 40MP RAW seamlessly")

            Spacer()

            // Output Color Space / EDR Proofing
            Picker("Proof", selection: Binding(
                get: { model.outputColorSpace },
                set: { cs in
                    model.outputColorSpace = cs
                    model.rerenderActivePhoto()
                }
            )) {
                Text("Display P3").tag(OutputColorSpace.displayP3)
                Text("sRGB Proof").tag(OutputColorSpace.sRGB)
            }
            .labelsHidden()
            .pickerStyle(.menu)
            .frame(width: 102)
            .help("Select display color space or sRGB soft-proofing")

            StudioPillButton(
                title: "EDR",
                systemImage: "sun.max.fill",
                isActive: model.edrEnabled && model.outputColorSpace == .displayP3,
                activeColor: KomaTheme.emerald
            ) {
                model.edrEnabled.toggle()
                if model.edrEnabled {
                    model.outputColorSpace = .displayP3
                }
                model.rerenderActivePhoto()
            }
            .help("Enable Extended Dynamic Range (> 1.0 linear highlight headroom on XDR/ProMotion displays)")

            // Native macOS Share Sheet button
            ShareSheetTriggerButton(model: model)
                .disabled(model.activeEntry == nil)

            // Batch Review button if folder has batch proposals
            if !model.batchGroups.isEmpty {
                StudioPillButton(
                    title: "Batches (\(model.batchGroups.count))",
                    systemImage: "sparkles",
                    isActive: model.showBatchReviewDrawer,
                    activeColor: KomaTheme.amber
                ) {
                    model.showBatchReviewDrawer.toggle()
                }
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 7)
        .background(KomaTheme.panelBackground)
        .overlay(
            Rectangle().frame(height: 1).foregroundStyle(KomaTheme.hairline),
            alignment: .bottom
        )
    }
}

/// Anchors AppKit `NSSharingServicePicker` to a SwiftUI toolbar button.
private struct ShareSheetTriggerButton: NSViewRepresentable {
    let model: StudioModel

    func makeNSView(context: Context) -> NSButton {
        let button = NSButton(
            image: NSImage(systemSymbolName: "square.and.arrow.up", accessibilityDescription: "Share")!,
            target: context.coordinator,
            action: #selector(Coordinator.didClick(_:))
        )
        button.bezelStyle = .accessoryBarAction
        button.toolTip = "Share edited photo via macOS Share Sheet"
        return button
    }

    func updateNSView(_ nsView: NSButton, context: Context) {
        context.coordinator.model = model
    }

    func makeCoordinator() -> Coordinator {
        Coordinator(model: model)
    }

    @MainActor
    final class Coordinator: NSObject {
        var model: StudioModel
        init(model: StudioModel) { self.model = model }

        @objc func didClick(_ sender: NSButton) {
            model.shareActivePhoto(from: sender)
        }
    }
}
