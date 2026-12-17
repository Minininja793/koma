import KomaCore
import KomaMetal
import SwiftUI

/// Native macOS menu bar commands and standard Command-modifier shortcuts for Koma Studio.
/// Single-key Lightroom-style shortcuts (`G`, `D`, `\`, `1–5`, `P`, `X`, `U`, `C`, `J`, arrows)
/// are handled via the local `NSEvent` monitor in `MainStudioView` so text fields are never hijacked.
struct StudioCommands: Commands {
    let model: StudioModel

    var body: some Commands {
        // File Menu
        CommandGroup(replacing: .newItem) {
            Button("Open Folder or Photo…") {
                model.presentOpenFolderPanel()
            }
            .keyboardShortcut("o", modifiers: .command)

            Menu("Open Recent") {
                if model.recentFolders.isEmpty {
                    Text("No Recent Folders")
                } else {
                    ForEach(model.recentFolders, id: \.path) { folder in
                        Button(folder.lastPathComponent) {
                            model.openFolder(folder)
                        }
                    }
                }
            }

            Divider()

            Button("Refresh Folder") {
                model.refreshCurrentFolder()
            }
            .keyboardShortcut("r", modifiers: .command)
            .disabled(model.currentFolder == nil)

            Divider()

            Button("Export…") {
                model.showExportSheet = true
            }
            .keyboardShortcut("e", modifiers: .command)
            .disabled(model.activeEntry == nil && model.selectedPaths.isEmpty)
        }

        // Edit Menu (Undo / Redo / Copy / Paste / Sync)
        CommandGroup(replacing: .undoRedo) {
            Button(model.undoLabel.map { "Undo \($0)" } ?? "Undo") {
                model.undo()
            }
            .keyboardShortcut("z", modifiers: .command)
            .disabled(!model.canUndo || model.activeProposal != nil)

            Button(model.redoLabel.map { "Redo \($0)" } ?? "Redo") {
                model.redo()
            }
            .keyboardShortcut("z", modifiers: [.command, .shift])
            .disabled(!model.canRedo || model.activeProposal != nil)

            Divider()

            Button("Copy Edit Settings") {
                model.copyActiveRecipe()
            }
            .keyboardShortcut("c", modifiers: [.command, .shift])
            .disabled(model.activeEntry == nil)

            Button("Paste Edit Settings") {
                model.pasteCopiedRecipe()
            }
            .keyboardShortcut("v", modifiers: [.command, .shift])
            .disabled(model.copiedRecipe == nil || (model.activeEntry == nil && model.selectedPaths.isEmpty))

            Button("Copy / Sync Settings…") {
                model.showCopySyncSheet = true
            }
            .disabled(model.activeEntry == nil)
        }

        // View Menu
        CommandMenu("View") {
            Button("Grid View") {
                model.workspaceMode = .grid
            }
            .keyboardShortcut("g", modifiers: [.command])

            Button("Develop View") {
                model.workspaceMode = .develop
            }
            .keyboardShortcut("d", modifiers: [.command])

            Divider()

            Button("Fit to Screen") {
                model.setZoomFit()
            }
            .keyboardShortcut("0", modifiers: .command)
            .disabled(model.workspaceMode != .develop)

            Button("100% Retina Loupe") {
                model.setZoom100()
            }
            .keyboardShortcut("1", modifiers: .command)
            .disabled(model.workspaceMode != .develop)

            Divider()

            Button(model.beforeAfterMode == .split ? "Exit Split Compare" : "Before / After Split") {
                model.toggleBeforeAfterSplit()
            }
            .keyboardShortcut("\\", modifiers: .shift)
            .disabled(model.workspaceMode != .develop)

            Button(model.showClippingOverlay ? "Hide Clipping Overlay" : "Show Clipping Overlay") {
                model.toggleClippingOverlay()
            }
            .disabled(model.workspaceMode != .develop)

            Divider()

            Button("Display P3 Color Space") {
                model.outputColorSpace = .displayP3
                model.rerenderActivePhoto()
            }
            Button("sRGB Soft Proof") {
                model.outputColorSpace = .sRGB
                model.rerenderActivePhoto()
            }
            Button(model.edrEnabled ? "Disable EDR Headroom" : "Enable EDR Headroom") {
                model.edrEnabled.toggle()
                if model.edrEnabled {
                    model.outputColorSpace = .displayP3
                }
                model.rerenderActivePhoto()
            }
        }

        // Photo Menu
        CommandMenu("Photo") {
            Menu("Set Rating") {
                Button("Clear Rating (0)") { model.setRating(0) }
                ForEach(1...5, id: \.self) { star in
                    Button("\(star) Star\(star == 1 ? "" : "s")") {
                        model.setRating(star)
                    }
                }
            }
            .disabled(model.activeEntry == nil && model.selectedPaths.isEmpty)

            Menu("Set Flag") {
                Button("Pick (P)") { model.setFlag(.pick) }
                Button("Reject (X)") { model.setFlag(.reject) }
                Button("Unflagged (U)") { model.setFlag(.unflagged) }
            }
            .disabled(model.activeEntry == nil && model.selectedPaths.isEmpty)

            Divider()

            Button(model.isCropMode ? "Exit Crop & Straighten" : "Crop & Straighten (C)") {
                model.toggleCropMode()
            }
            .disabled(model.workspaceMode != .develop)

            Button("Apply Fujifilm Camera Baseline") {
                model.applyCameraBaseline()
            }
            .disabled(model.activeMetadata == nil)

            Button("Reset Recipe to Neutral") {
                model.resetActiveRecipe()
            }
            .disabled(model.activeEntry == nil)

            Divider()

            Button("Snapshots…") {
                model.showSnapshotSheet = true
            }
            .disabled(model.activeEntry == nil)

            Button("Save Recipe Preset…") {
                model.showSavePresetSheet = true
            }
            .keyboardShortcut("s", modifiers: [.command, .shift])
            .disabled(model.activeEntry == nil)

            Button("Review Agent Batches…") {
                model.showBatchReviewDrawer = true
            }
            .disabled(model.batchGroups.isEmpty)
        }
    }
}
