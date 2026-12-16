import AppKit
import KomaCore
import KomaMetal
import SwiftUI

/// Native Export Sheet supporting single-photo or batch export (JPEG, PNG, 16-bit TIFF, HEIC),
/// Display P3 / sRGB ICC profile selection, quality, max long edge resize, EXIF preservation,
/// non-destructive destination validation, live progress bar, and "Reveal in Finder".
struct ExportSheet: View {
    @Bindable var model: StudioModel
    @Environment(\.dismiss) private var dismiss

    enum ExportScope: String, CaseIterable, Identifiable {
        case active = "Active Photo"
        case selected = "Selected Photos"
        var id: String { rawValue }
    }

    @UIState private var scope: ExportScope = .active
    @UIState private var format: ExportFormat = .jpeg
    @UIState private var quality: Double = 92
    @UIState private var colorSpace: OutputColorSpace = .displayP3
    @UIState private var resizeEnabled: Bool = false
    @UIState private var maxLongEdgeText: String = "2048"
    @UIState private var preserveExif: Bool = true
    @UIState private var overwriteExisting: Bool = false
    @UIState private var lensCorrection: Bool = true
    @UIState private var filenameSuffix: String = "_koma"
    @UIState private var destinationFolder: URL = ExportSheet.defaultDestinationFolder(for: nil)

    @UIState private var isExporting: Bool = false
    @UIState private var completedCount: Int = 0
    @UIState private var totalCount: Int = 0
    @UIState private var currentFilename: String = ""
    @UIState private var exportedURLs: [URL] = []
    @UIState private var exportErrors: [String] = []
    @UIState private var exportTask: Task<Void, Never>?

    private var targetPaths: [String] {
        switch scope {
        case .active:
            if let path = model.activePath { return [path] }
            if let first = model.selectedPaths.sorted().first { return [first] }
            return []
        case .selected:
            let sorted = model.selectedPaths.sorted()
            if !sorted.isEmpty { return sorted }
            return model.activePath.map { [$0] } ?? []
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            // Header
            HStack {
                Image(systemName: "square.and.arrow.up")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(KomaTheme.emerald)
                Text("Export Photos")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(KomaTheme.textPrimary)
                Spacer()
                Text("\(targetPaths.count) photo\(targetPaths.count == 1 ? "" : "s")")
                    .font(.system(size: 11, weight: .medium, design: .monospaced))
                    .foregroundStyle(KomaTheme.textSecondary)
            }
            .padding(.horizontal, 18)
            .padding(.vertical, 13)
            .background(KomaTheme.panelBackground)
            .overlay(Rectangle().frame(height: 1).foregroundStyle(KomaTheme.hairline), alignment: .bottom)

            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    // Scope
                    if model.selectedPaths.count > 1 {
                        labeledRow("Scope") {
                            Picker("Scope", selection: $scope) {
                                Text("Active Photo").tag(ExportScope.active)
                                Text("Selected (\(model.selectedPaths.count))").tag(ExportScope.selected)
                            }
                            .labelsHidden()
                            .pickerStyle(.segmented)
                        }
                    }

                    // Destination Folder
                    labeledRow("Destination") {
                        HStack(spacing: 8) {
                            Text(abbreviatePath(destinationFolder.path))
                                .font(.system(size: 11, design: .monospaced))
                                .foregroundStyle(KomaTheme.textPrimary)
                                .lineLimit(1)
                                .truncationMode(.middle)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .padding(.horizontal, 8)
                                .padding(.vertical, 5)
                                .background(KomaTheme.canvasBackground)
                                .clipShape(RoundedRectangle(cornerRadius: 5, style: .continuous))
                                .overlay(
                                    RoundedRectangle(cornerRadius: 5, style: .continuous)
                                        .stroke(KomaTheme.hairline, lineWidth: 1)
                                )

                            Button("Choose…") {
                                pickDestinationFolder()
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                        }
                    }

                    // Filename Suffix
                    labeledRow("Filename Suffix") {
                        HStack(spacing: 8) {
                            TextField("_koma", text: $filenameSuffix)
                                .textFieldStyle(.roundedBorder)
                                .font(.system(size: 11, design: .monospaced))
                                .frame(width: 140)
                            if let first = targetPaths.first {
                                let stem = URL(fileURLWithPath: first).deletingPathExtension().lastPathComponent
                                Text("e.g. \(stem)\(filenameSuffix).\(format.fileExtension)")
                                    .font(.system(size: 10, design: .monospaced))
                                    .foregroundStyle(KomaTheme.textTertiary)
                                    .lineLimit(1)
                                    .truncationMode(.middle)
                            }
                        }
                    }

                    Divider().background(KomaTheme.hairline)

                    // Format
                    labeledRow("Format") {
                        Picker("Format", selection: $format) {
                            Text("JPEG (8-bit)").tag(ExportFormat.jpeg)
                            Text("PNG (8-bit Lossless)").tag(ExportFormat.png)
                            Text("TIFF (16-bit Lossless)").tag(ExportFormat.tiff16)
                            Text("HEIC (8-bit)").tag(ExportFormat.heic)
                        }
                        .labelsHidden()
                        .pickerStyle(.menu)
                        .frame(width: 190, alignment: .leading)
                    }

                    // Quality (JPEG / HEIC)
                    if format == .jpeg || format == .heic {
                        labeledRow("Quality") {
                            HStack(spacing: 10) {
                                Slider(value: $quality, in: 1...100, step: 1)
                                    .tint(KomaTheme.emerald)
                                Text("\(Int(quality.rounded()))")
                                    .font(.system(size: 11, weight: .medium, design: .monospaced))
                                    .foregroundStyle(KomaTheme.textPrimary)
                                    .frame(width: 30, alignment: .trailing)
                            }
                        }
                    }

                    // Color Space
                    labeledRow("Color Space") {
                        Picker("Color Space", selection: $colorSpace) {
                            Text("Display P3 (ICC Embedded)").tag(OutputColorSpace.displayP3)
                            Text("sRGB (Web / Universal)").tag(OutputColorSpace.sRGB)
                        }
                        .labelsHidden()
                        .pickerStyle(.segmented)
                    }

                    // Resize
                    labeledRow("Resolution") {
                        HStack(spacing: 10) {
                            Toggle("Limit Long Edge", isOn: $resizeEnabled)
                                .toggleStyle(.checkbox)
                                .font(.system(size: 11))
                            if resizeEnabled {
                                TextField("2048", text: $maxLongEdgeText)
                                    .textFieldStyle(.roundedBorder)
                                    .font(.system(size: 11, design: .monospaced))
                                    .frame(width: 78)
                                Text("px")
                                    .font(.system(size: 11))
                                    .foregroundStyle(KomaTheme.textSecondary)
                            } else {
                                Text("Full Native Resolution")
                                    .font(.system(size: 11))
                                    .foregroundStyle(KomaTheme.textTertiary)
                            }
                        }
                    }

                    Divider().background(KomaTheme.hairline)

                    // Metadata & Safety
                    VStack(alignment: .leading, spacing: 7) {
                        Toggle("Preserve EXIF & Camera Metadata (sanitized Orientation = 1)", isOn: $preserveExif)
                            .toggleStyle(.checkbox)
                            .font(.system(size: 11))
                        Toggle("Apply Embedded RAW Lens Correction (CIRAWFilter)", isOn: $lensCorrection)
                            .toggleStyle(.checkbox)
                            .font(.system(size: 11))
                        Toggle("Overwrite existing exported files (originals are always protected)", isOn: $overwriteExisting)
                            .toggleStyle(.checkbox)
                            .font(.system(size: 11))
                    }
                    .foregroundStyle(KomaTheme.textPrimary)

                    // Progress & Results
                    if isExporting || !exportedURLs.isEmpty || !exportErrors.isEmpty {
                        VStack(alignment: .leading, spacing: 8) {
                            if isExporting {
                                HStack {
                                    Text("Exporting \(currentFilename)…")
                                        .font(.system(size: 11, weight: .medium))
                                        .foregroundStyle(KomaTheme.textPrimary)
                                    Spacer()
                                    Text("\(completedCount) / \(totalCount)")
                                        .font(.system(size: 11, design: .monospaced))
                                        .foregroundStyle(KomaTheme.textSecondary)
                                }
                                ProgressView(value: Double(completedCount), total: Double(max(1, totalCount)))
                                    .tint(KomaTheme.emerald)
                            } else if !exportedURLs.isEmpty {
                                HStack(spacing: 8) {
                                    Image(systemName: "checkmark.circle.fill")
                                        .foregroundStyle(KomaTheme.emerald)
                                    Text("Exported \(exportedURLs.count) photo\(exportedURLs.count == 1 ? "" : "s") to \(destinationFolder.lastPathComponent)/")
                                        .font(.system(size: 11, weight: .medium))
                                        .foregroundStyle(KomaTheme.textPrimary)
                                    Spacer()
                                    Button("Reveal in Finder") {
                                        NSWorkspace.shared.activateFileViewerSelecting(exportedURLs)
                                    }
                                    .buttonStyle(.bordered)
                                    .controlSize(.small)
                                }
                            }

                            if !exportErrors.isEmpty {
                                VStack(alignment: .leading, spacing: 4) {
                                    ForEach(exportErrors, id: \.self) { err in
                                        Text(err)
                                            .font(.system(size: 10))
                                            .foregroundStyle(KomaTheme.crimson)
                                    }
                                }
                            }
                        }
                        .padding(10)
                        .background(KomaTheme.canvasBackground)
                        .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                        .overlay(
                            RoundedRectangle(cornerRadius: 6, style: .continuous)
                                .stroke(KomaTheme.hairline, lineWidth: 1)
                        )
                    }
                }
                .padding(18)
            }

            // Footer Buttons
            HStack(spacing: 10) {
                if isExporting {
                    Button("Cancel Export") {
                        exportTask?.cancel()
                        isExporting = false
                    }
                    .buttonStyle(.bordered)
                } else {
                    Button("Close") {
                        dismiss()
                    }
                    .buttonStyle(.bordered)
                    .keyboardShortcut(.cancelAction)
                }

                Spacer()

                Button {
                    startExport()
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: "arrow.down.doc.fill")
                        Text(isExporting ? "Exporting…" : "Export \(targetPaths.count) Photo\(targetPaths.count == 1 ? "" : "s")")
                    }
                }
                .buttonStyle(.borderedProminent)
                .tint(KomaTheme.emerald)
                .disabled(isExporting || targetPaths.isEmpty || model.exporter == nil)
                .keyboardShortcut(.defaultAction)
            }
            .padding(.horizontal, 18)
            .padding(.vertical, 12)
            .background(KomaTheme.panelBackground)
            .overlay(Rectangle().frame(height: 1).foregroundStyle(KomaTheme.hairline), alignment: .top)
        }
        .frame(width: 520, height: 500)
        .background(KomaTheme.panelBackground)
        .onAppear {
            colorSpace = model.outputColorSpace == .sRGB ? .sRGB : .displayP3
            lensCorrection = model.lensCorrectionEnabled
            scope = model.selectedPaths.count > 1 && model.workspaceMode == .grid ? .selected : .active
            destinationFolder = ExportSheet.defaultDestinationFolder(for: model.currentFolder)
        }
        .onDisappear {
            exportTask?.cancel()
        }
    }

    private func labeledRow<Content: View>(_ label: String, @ViewBuilder content: () -> Content) -> some View {
        HStack(alignment: .center, spacing: 12) {
            Text(label)
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(KomaTheme.textSecondary)
                .frame(width: 110, alignment: .trailing)
            content()
                .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private func pickDestinationFolder() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.prompt = "Select Export Folder"
        panel.directoryURL = destinationFolder
        if panel.runModal() == .OK, let url = panel.url {
            destinationFolder = url
        }
    }

    private func startExport() {
        guard let exporter = model.exporter else { return }
        let paths = targetPaths
        guard !paths.isEmpty else { return }

        let parsedEdge: Int? = resizeEnabled ? Int(maxLongEdgeText.trimmingCharacters(in: .whitespacesAndNewlines)) : nil
        if resizeEnabled && (parsedEdge == nil || (parsedEdge ?? 0) < 64) {
            exportErrors = ["Max long edge must be an integer ≥ 64 pixels."]
            return
        }

        let options = ExportOptions(
            format: format,
            quality: Int(quality.rounded()),
            colorSpace: colorSpace,
            maxLongEdge: parsedEdge,
            preserveExif: preserveExif,
            overwrite: overwriteExisting,
            lensCorrection: lensCorrection
        )

        // Snapshot recipes on @MainActor so active photo uses displayedRecipe (including any live preview/tweaks)
        var jobs: [(sourceURL: URL, outputURL: URL, recipe: EditRecipe)] = []
        let activePath = model.activePath
        let activeDisplayed = model.displayedRecipe
        let suffix = filenameSuffix
        let ext = format.fileExtension
        let destDir = destinationFolder

        for path in paths {
            let srcURL = URL(fileURLWithPath: path)
            let stem = srcURL.deletingPathExtension().lastPathComponent
            let outURL = destDir.appendingPathComponent("\(stem)\(suffix).\(ext)")
            let recipe: EditRecipe
            if path == activePath {
                recipe = activeDisplayed
            } else {
                recipe = (try? model.sidecarStore.loadSidecar(for: srcURL).activeRecipe) ?? EditRecipe()
            }
            jobs.append((srcURL, outURL, recipe))
        }

        isExporting = true
        completedCount = 0
        totalCount = jobs.count
        exportedURLs = []
        exportErrors = []

        exportTask = Task {
            try? FileManager.default.createDirectory(at: destDir, withIntermediateDirectories: true)

            var successes: [URL] = []
            var failures: [String] = []

            for job in jobs {
                if Task.isCancelled { break }
                currentFilename = job.sourceURL.lastPathComponent

                let outcome: Result<ExportResult, Error> = await Task.detached(priority: .userInitiated) {
                    Result {
                        try exporter.export(
                            sourceURL: job.sourceURL,
                            outputURL: job.outputURL,
                            recipe: job.recipe,
                            options: options
                        )
                    }
                }.value

                switch outcome {
                case .success(let res):
                    successes.append(URL(fileURLWithPath: res.outputPath))
                case .failure(let err):
                    failures.append("\(job.sourceURL.lastPathComponent): \(err.localizedDescription)")
                }
                completedCount += 1
            }

            exportedURLs = successes
            exportErrors = failures
            isExporting = false
            if !successes.isEmpty {
                model.showToast("Exported \(successes.count) photo\(successes.count == 1 ? "" : "s")")
            }
        }
    }

    private func abbreviatePath(_ path: String) -> String {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        if path.hasPrefix(home) {
            return "~" + path.dropFirst(home.count)
        }
        return path
    }

    static func defaultDestinationFolder(for currentFolder: URL? = nil) -> URL {
        // 1. Prefer sibling `exports/` next to the currently open photo folder (works when launched from /Applications/Koma.app)
        if let currentFolder {
            let siblingExports = currentFolder
                .standardizedFileURL
                .deletingLastPathComponent()
                .appendingPathComponent("exports", isDirectory: true)
            var isDir: ObjCBool = false
            if FileManager.default.fileExists(atPath: siblingExports.path, isDirectory: &isDir), isDir.boolValue {
                return siblingExports
            }
        }
        // 2. Fall back to `./exports` in the current working directory if present
        let cwdExports = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
            .appendingPathComponent("exports", isDirectory: true)
        var cwdIsDir: ObjCBool = false
        if FileManager.default.fileExists(atPath: cwdExports.path, isDirectory: &cwdIsDir), cwdIsDir.boolValue {
            return cwdExports
        }
        // 3. Default macOS user export folder
        let pictures = FileManager.default.urls(for: .picturesDirectory, in: .userDomainMask).first
            ?? FileManager.default.homeDirectoryForCurrentUser
        return pictures.appendingPathComponent("Koma Exports", isDirectory: true)
    }
}
