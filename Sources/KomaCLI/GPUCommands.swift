import Foundation
import KomaCore
import KomaMetal

enum GPUCommands {
    private static let allRecipeAndColorFlags: Set<String> = RecipeOverrides.valueFlags.union([
        "--color-space",
        "--max-edge",
        "--proxy",
    ])

    static func runAnalyze(_ args: [String]) throws -> Int32 {
        let parsed = try ParsedArguments.parse(args, valueFlags: allRecipeAndColorFlags)
        if parsed.hasFlag("--help") {
            print(
                """
                Usage: koma-cli analyze <photo> [--json] [--recipe <path>] [--max-edge <px>] [--color-space <srgb|display_p3>] [recipe overrides...]

                Runs GPU render and PhotoAnalyzer to compute histogram, clipping metrics, and dominant colors.
                """
            )
            return 0
        }
        guard let photoArg = parsed.positionals.first else {
            throw CLIError.missingRequiredArgument("<photo>")
        }
        if parsed.positionals.count > 1 {
            throw CLIError.unexpectedArgument(parsed.positionals[1])
        }

        let photoURL = try resolveExistingFileURL(photoArg)
        let overrides = try RecipeOverrides.parse(from: parsed)
        let recipe = try overrides.resolveRecipe(for: photoURL)
        let maxEdge = try parsed.int("--max-edge") ?? parsed.int("--proxy") ?? 1600
        let colorSpace = try parseColorSpace(parsed.string("--color-space"), default: .sRGB)

        let engine = try MetalRenderEngine()
        let decoder = ImageDecoder(device: engine.device)
        let decoded = try decoder.decode(url: photoURL, maxLongEdge: maxEdge, lensCorrection: true)
        let rendered = try engine.render(
            sourceTexture: decoded.texture,
            recipe: recipe,
            options: RenderOptions(
                outputColorSpace: colorSpace,
                pixelFormat: .rgba8Unorm,
                applyHighlightRolloff: true,
                computeHistogram: true
            )
        )
        let analysis = try PhotoAnalyzer().analyze(rendered: rendered, engine: engine)

        if parsed.hasFlag("--json") {
            try printJSON(analysis)
            return 0
        }

        print("Analyzed \(photoURL.lastPathComponent) (\(analysis.width)x\(analysis.height))")
        print(
            String(
                format: "Luminance: mean=%.3f median=%.3f std=%.3f",
                analysis.meanLuminance,
                analysis.medianLuminance,
                analysis.stdLuminance
            )
        )
        print(
            String(
                format: "Clipping: shadows=%.2f%% | highlights=%.2f%% | DR span (p01..p99)=%.3f..%.3f (%.3f)",
                analysis.shadowClipPct,
                analysis.highlightClipPct,
                analysis.dynamicRangeP01,
                analysis.dynamicRangeP99,
                analysis.dynamicRangeSpan
            )
        )
        print(String(format: "Mean saturation: %.3f", analysis.meanSaturation))
        let palette = analysis.dominantColors
            .map { String(format: "%@ (%.1f%%)", $0.hex, $0.proportion * 100.0) }
            .joined(separator: ", ")
        print("Dominant colors: \(palette)")
        return 0
    }

    static func runRender(_ args: [String]) throws -> Int32 {
        let valueFlags = allRecipeAndColorFlags.union(["--output", "--format"])
        let parsed = try ParsedArguments.parse(args, valueFlags: valueFlags)
        if parsed.hasFlag("--help") {
            print(
                """
                Usage: koma-cli render <photo> -o <output> [--max-edge <px>] [--format <jpg|png|tiff|heic>] [--color-space <p3|srgb>] [--overwrite] [--recipe <path>] [recipe overrides...]

                Renders a fast preview image applying active sidecar and CLI overrides.
                """
            )
            return 0
        }
        guard let photoArg = parsed.positionals.first else {
            throw CLIError.missingRequiredArgument("<photo>")
        }
        if parsed.positionals.count > 1 {
            throw CLIError.unexpectedArgument(parsed.positionals[1])
        }
        guard let outputArg = parsed.string("--output") else {
            throw CLIError.missingRequiredArgument("-o / --output")
        }

        let photoURL = try resolveExistingFileURL(photoArg)
        let outputURL = URL(fileURLWithPath: outputArg).standardizedFileURL
        if photoURL == outputURL {
            throw CLIError.refuseOverwriteSource(photoURL.path)
        }
        let overwrite = parsed.hasFlag("--overwrite")
        if FileManager.default.fileExists(atPath: outputURL.path), !overwrite {
            throw CLIError.outputExists(outputURL.path)
        }

        let overrides = try RecipeOverrides.parse(from: parsed)
        let recipe = try overrides.resolveRecipe(for: photoURL)
        let maxEdge = try parsed.int("--max-edge") ?? parsed.int("--proxy") ?? 1600
        let colorSpace = try parseColorSpace(parsed.string("--color-space"), default: .displayP3)
        let format = try parseExportFormat(parsed.string("--format"), outputURL: outputURL)

        let engine = try MetalRenderEngine()
        let decoder = ImageDecoder(device: engine.device)
        let decoded = try decoder.decode(url: photoURL, maxLongEdge: maxEdge, lensCorrection: true)
        let pixelFormat: OutputPixelFormat = format == .tiff16 ? .rgba16Unorm : .rgba8Unorm
        let rendered = try engine.render(
            sourceTexture: decoded.texture,
            recipe: recipe,
            options: RenderOptions(
                outputColorSpace: colorSpace,
                pixelFormat: pixelFormat,
                applyHighlightRolloff: true,
                computeHistogram: false
            )
        )

        let exporter = ImageExporter(engine: engine, decoder: decoder)
        let exportOptions = ExportOptions(
            format: format,
            quality: 90,
            colorSpace: colorSpace,
            maxLongEdge: maxEdge,
            preserveExif: false,
            overwrite: overwrite,
            lensCorrection: true
        )
        let result = try exporter.writeRenderedTexture(
            rendered.texture,
            sourceURL: photoURL,
            outputURL: outputURL,
            options: exportOptions
        )

        if parsed.hasFlag("--json") {
            try printJSON(result)
        } else {
            print(
                "Rendered \(photoURL.lastPathComponent) -> \(result.outputPath) "
                    + "(\(result.width)x\(result.height), \(result.colorSpace.rawValue))"
            )
        }
        return 0
    }

    static func runExport(_ args: [String]) throws -> Int32 {
        let valueFlags = allRecipeAndColorFlags.union([
            "--output",
            "--format",
            "--quality",
            "--max-long-edge",
        ])
        let parsed = try ParsedArguments.parse(args, valueFlags: valueFlags)
        if parsed.hasFlag("--help") {
            print(
                """
                Usage: koma-cli export <photo> -o <output> [--format <jpeg|png|tiff16|heic>] [--quality <1-100>] [--color-space <display_p3|srgb>] [--max-long-edge <px>] [--no-exif] [--overwrite] [--json] [--recipe <path>] [recipe overrides...]

                Non-destructive full-resolution export via ImageExporter.
                """
            )
            return 0
        }
        guard let photoArg = parsed.positionals.first else {
            throw CLIError.missingRequiredArgument("<photo>")
        }
        if parsed.positionals.count > 1 {
            throw CLIError.unexpectedArgument(parsed.positionals[1])
        }
        guard let outputArg = parsed.string("--output") else {
            throw CLIError.missingRequiredArgument("-o / --output")
        }

        let photoURL = try resolveExistingFileURL(photoArg)
        let outputURL = URL(fileURLWithPath: outputArg).standardizedFileURL
        let overrides = try RecipeOverrides.parse(from: parsed)
        let recipe = try overrides.resolveRecipe(for: photoURL)

        let format = try parseExportFormat(parsed.string("--format"), outputURL: outputURL)
        let quality = try parsed.int("--quality") ?? 92
        guard (1...100).contains(quality) else {
            throw CLIError.invalidValue(flag: "--quality", value: String(quality), expected: "1..100")
        }
        let colorSpace = try parseColorSpace(parsed.string("--color-space"), default: .displayP3)
        let maxLongEdge = try parsed.int("--max-long-edge") ?? parsed.int("--max-edge")
        let preserveExif = !parsed.hasFlag("--no-exif")
        let overwrite = parsed.hasFlag("--overwrite")

        let engine = try MetalRenderEngine()
        let decoder = ImageDecoder(device: engine.device)
        let exporter = ImageExporter(engine: engine, decoder: decoder)
        let options = ExportOptions(
            format: format,
            quality: quality,
            colorSpace: colorSpace,
            maxLongEdge: maxLongEdge,
            preserveExif: preserveExif,
            overwrite: overwrite,
            lensCorrection: true
        )
        let result = try exporter.export(
            sourceURL: photoURL,
            outputURL: outputURL,
            recipe: recipe,
            options: options
        )

        if parsed.hasFlag("--json") {
            try printJSON(result)
        } else {
            print(
                "Exported \(photoURL.lastPathComponent) -> \(result.outputPath) "
                    + "(\(result.width)x\(result.height), \(result.format.rawValue.uppercased()) \(result.bitDepth)-bit, "
                    + "\(result.colorSpace.rawValue), \(CoreCommands.formatBytes(result.fileSizeBytes)) bytes, "
                    + "icc=\(result.iccEmbedded), exif=\(result.exifPreserved))"
            )
        }
        return 0
    }

    static func runBench(_ args: [String]) throws -> Int32 {
        let valueFlags: Set<String> = [
            "--iterations",
            "--proxy-edge",
            "--profile",
        ]
        let parsed = try ParsedArguments.parse(args, valueFlags: valueFlags)
        if parsed.hasFlag("--help") {
            print(
                """
                Usage: koma-cli bench <photo> [--iterations <n>] [--proxy-edge <px>] [--profile <id>] [--json]

                Runs the Milestone 2 performance benchmark on a photo (embedded preview, proxy/full decode, GPU grade+histogram, and temp export).
                """
            )
            return 0
        }
        guard let photoArg = parsed.positionals.first else {
            throw CLIError.missingRequiredArgument("<photo>")
        }
        if parsed.positionals.count > 1 {
            throw CLIError.unexpectedArgument(parsed.positionals[1])
        }

        let photoURL = try resolveExistingFileURL(photoArg)
        let iterations = try parsed.int("--iterations") ?? 20
        guard iterations >= 1 else {
            throw CLIError.invalidValue(flag: "--iterations", value: String(iterations), expected: ">= 1")
        }
        let proxyEdge = try parsed.int("--proxy-edge") ?? 1600
        guard proxyEdge >= 64 else {
            throw CLIError.invalidValue(flag: "--proxy-edge", value: String(proxyEdge), expected: ">= 64")
        }

        let registry = LutRegistry()
        var recipe = try SidecarStore().loadSidecar(for: photoURL).activeRecipe
        if let profile = parsed.string("--profile") {
            recipe.filmSim.profileId = profile
            recipe.filmSim.strength = 1.0
        } else if recipe.filmSim.profileId == nil, let firstProfile = registry.listProfiles().first {
            // Exercise LUT + full pipeline in bench when an imported LUT profile is available
            recipe.filmSim.profileId = firstProfile.profileId
            recipe.filmSim.strength = 1.0
        }
        try recipe.validate()

        let engine = try MetalRenderEngine(lutRegistry: registry)
        let decoder = ImageDecoder(device: engine.device)
        let exporter = ImageExporter(engine: engine, decoder: decoder)
        let clock = ContinuousClock()

        // 1. Embedded JPEG preview extraction
        let previewStart = clock.now
        let previewData = decoder.extractEmbeddedPreview(url: photoURL)
        let previewMs = durationMs(from: previewStart, to: clock.now)

        // 2. Proxy decode
        let proxyStart = clock.now
        let proxyDecoded = try decoder.decode(url: photoURL, maxLongEdge: proxyEdge, lensCorrection: true)
        let proxyDecodeMs = durationMs(from: proxyStart, to: clock.now)

        // 3. Full-res decode
        let fullStart = clock.now
        let fullDecoded = try decoder.decode(url: photoURL, maxLongEdge: nil, lensCorrection: true)
        let fullDecodeMs = durationMs(from: fullStart, to: clock.now)

        // 4. Interactive GPU grade + histogram pass (warmup + N iterations on proxy)
        let renderOptions = RenderOptions(
            outputColorSpace: .displayP3,
            pixelFormat: .rgba8Unorm,
            applyHighlightRolloff: true,
            computeHistogram: true
        )
        for _ in 0..<3 {
            _ = try engine.render(sourceTexture: proxyDecoded.texture, recipe: recipe, options: renderOptions)
        }
        var iterTimingsMs: [Double] = []
        iterTimingsMs.reserveCapacity(iterations)
        for _ in 0..<iterations {
            let t0 = clock.now
            _ = try engine.render(sourceTexture: proxyDecoded.texture, recipe: recipe, options: renderOptions)
            iterTimingsMs.append(durationMs(from: t0, to: clock.now))
        }
        let sortedTimings = iterTimingsMs.sorted()
        let avgMs = iterTimingsMs.reduce(0.0, +) / Double(iterTimingsMs.count)
        let minMs = sortedTimings.first ?? 0.0
        let maxMs = sortedTimings.last ?? 0.0
        let p95Index = min(sortedTimings.count - 1, Int(ceil(Double(sortedTimings.count) * 0.95)) - 1)
        let p95Ms = sortedTimings[max(0, p95Index)]
        let impliedFPS = avgMs > 0 ? 1000.0 / avgMs : 0.0

        // 5. Full export to a temp file (cleaned up afterward)
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent(
            "koma-bench-\(UUID().uuidString)",
            isDirectory: true
        )
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let tempOutput = tempDir.appendingPathComponent("bench_export.jpg")

        let exportStart = clock.now
        let exportResult = try exporter.export(
            sourceURL: photoURL,
            outputURL: tempOutput,
            recipe: recipe,
            options: ExportOptions(
                format: .jpeg,
                quality: 92,
                colorSpace: .displayP3,
                maxLongEdge: nil,
                preserveExif: true,
                overwrite: true,
                lensCorrection: true
            )
        )
        let fullExportMs = durationMs(from: exportStart, to: clock.now)

        struct BenchReport: Encodable {
            let photo: String
            let deviceName: String
            let profileId: String?
            let nativeWidth: Int
            let nativeHeight: Int
            let proxyWidth: Int
            let proxyHeight: Int
            let iterations: Int
            let embeddedPreviewBytes: Int
            let embeddedPreviewMs: Double
            let proxyDecodeMs: Double
            let fullDecodeMs: Double
            let gpuGradeHistogramAvgMs: Double
            let gpuGradeHistogramMinMs: Double
            let gpuGradeHistogramP95Ms: Double
            let gpuGradeHistogramMaxMs: Double
            let impliedFps: Double
            let fullExportMs: Double
            let fullExportBytes: Int

            enum CodingKeys: String, CodingKey {
                case photo
                case deviceName = "device_name"
                case profileId = "profile_id"
                case nativeWidth = "native_width"
                case nativeHeight = "native_height"
                case proxyWidth = "proxy_width"
                case proxyHeight = "proxy_height"
                case iterations
                case embeddedPreviewBytes = "embedded_preview_bytes"
                case embeddedPreviewMs = "embedded_preview_ms"
                case proxyDecodeMs = "proxy_decode_ms"
                case fullDecodeMs = "full_decode_ms"
                case gpuGradeHistogramAvgMs = "gpu_grade_histogram_avg_ms"
                case gpuGradeHistogramMinMs = "gpu_grade_histogram_min_ms"
                case gpuGradeHistogramP95Ms = "gpu_grade_histogram_p95_ms"
                case gpuGradeHistogramMaxMs = "gpu_grade_histogram_max_ms"
                case impliedFps = "implied_fps"
                case fullExportMs = "full_export_ms"
                case fullExportBytes = "full_export_bytes"
            }
        }

        let report = BenchReport(
            photo: photoURL.lastPathComponent,
            deviceName: engine.device.name,
            profileId: recipe.filmSim.profileId,
            nativeWidth: fullDecoded.width,
            nativeHeight: fullDecoded.height,
            proxyWidth: proxyDecoded.width,
            proxyHeight: proxyDecoded.height,
            iterations: iterations,
            embeddedPreviewBytes: previewData?.count ?? 0,
            embeddedPreviewMs: previewMs,
            proxyDecodeMs: proxyDecodeMs,
            fullDecodeMs: fullDecodeMs,
            gpuGradeHistogramAvgMs: avgMs,
            gpuGradeHistogramMinMs: minMs,
            gpuGradeHistogramP95Ms: p95Ms,
            gpuGradeHistogramMaxMs: maxMs,
            impliedFps: impliedFPS,
            fullExportMs: fullExportMs,
            fullExportBytes: exportResult.fileSizeBytes
        )

        if parsed.hasFlag("--json") {
            try printJSON(report)
            return 0
        }

        print("Koma M2 Benchmark: \(report.photo) on \(report.deviceName)")
        print("  Native: \(report.nativeWidth)x\(report.nativeHeight) | Proxy: \(report.proxyWidth)x\(report.proxyHeight) | Profile: \(report.profileId ?? "none")")
        print(String(format: "  Embedded JPEG preview:    %7.2f ms (%@ bytes)", report.embeddedPreviewMs, CoreCommands.formatBytes(report.embeddedPreviewBytes)))
        print(String(format: "  Proxy decode (%4dpx):     %7.2f ms", proxyEdge, report.proxyDecodeMs))
        print(String(format: "  Full-res decode:          %7.2f ms", report.fullDecodeMs))
        print(
            String(
                format: "  GPU grade + histogram:    %7.2f ms avg | %6.2f ms min | %6.2f ms p95 (%.1f FPS, n=%d)",
                report.gpuGradeHistogramAvgMs,
                report.gpuGradeHistogramMinMs,
                report.gpuGradeHistogramP95Ms,
                report.impliedFps,
                report.iterations
            )
        )
        print(String(format: "  Full JPEG export:         %7.2f ms (%@ bytes)", report.fullExportMs, CoreCommands.formatBytes(report.fullExportBytes)))
        return 0
    }

    // MARK: - Helpers

    private static func durationMs(from start: ContinuousClock.Instant, to end: ContinuousClock.Instant) -> Double {
        let elapsed = start.duration(to: end)
        let components = elapsed.components
        return Double(components.seconds) * 1000.0 + Double(components.attoseconds) / 1e15
    }

    private static func parseColorSpace(
        _ raw: String?,
        default defaultValue: OutputColorSpace
    ) throws -> OutputColorSpace {
        guard let raw else { return defaultValue }
        switch raw.lowercased() {
        case "p3", "display_p3", "displayp3":
            return .displayP3
        case "srgb":
            return .sRGB
        case "edr":
            return .edr
        default:
            throw CLIError.invalidValue(
                flag: "--color-space",
                value: raw,
                expected: "display_p3 | p3 | srgb | edr"
            )
        }
    }

    private static func parseExportFormat(_ raw: String?, outputURL: URL) throws -> ExportFormat {
        let token = raw?.lowercased() ?? outputURL.pathExtension.lowercased()
        switch token {
        case "jpg", "jpeg":
            return .jpeg
        case "png":
            return .png
        case "tif", "tiff", "tiff16":
            return .tiff16
        case "heic", "heif":
            return .heic
        default:
            if let raw {
                throw CLIError.invalidValue(
                    flag: "--format",
                    value: raw,
                    expected: "jpeg | png | tiff16 | heic"
                )
            }
            return .jpeg
        }
    }
}
