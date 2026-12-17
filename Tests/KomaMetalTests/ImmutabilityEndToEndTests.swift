import Foundation
import KomaCore
import KomaMetal
import Testing

@Suite("Non-Destructive SHA-256 Immutability")
struct ImmutabilityEndToEndTests {

    @Test(
        "Full decode, grade, analyze, and export pipeline leaves every file in raw/ and raw/.koma/ byte-identical",
        .enabled(if: hasRawSample("DSCF0475.raf") && hasRawSample("DSCF0475.JPG"))
    )
    func testRawDirectorySHA256Immutability() throws {
        let beforeHashes = try snapshotRawDirectoryHashes()
        #expect(beforeHashes["DSCF0475.raf"] != nil)
        #expect(beforeHashes["DSCF0475.JPG"] != nil)

        let engine = try makeTestEngine()
        let decoder = ImageDecoder(device: engine.device, commandQueue: engine.commandQueue)
        let analyzer = PhotoAnalyzer()
        let exporter = ImageExporter(engine: engine, decoder: decoder)

        let complexRecipe = EditRecipe(
            filmSim: FilmSimSettings(profileId: "classic_neg", strength: 0.9),
            whiteBalance: WhiteBalanceSettings(tempShift: 350, tint: 5, fujiWbR: 2, fujiWbB: -2),
            light: LightSettings(exposure: 0.25, contrast: 12, highlights: -20, shadows: 25, whites: 5, blacks: -5),
            color: ColorSettings(vibrance: 15, saturation: 5, colorChrome: .weak),
            toneCurve: ToneCurveSettings(master: [
                CurvePoint(x: 0.0, y: 0.0),
                CurvePoint(x: 0.25, y: 0.22),
                CurvePoint(x: 0.75, y: 0.78),
                CurvePoint(x: 1.0, y: 1.0),
            ]),
            hsl: ["red": HSLBandAdjustment(hue: 5, saturation: -10, luminance: -5)],
            detail: DetailSettings(clarity: 15, sharpening: 25, grainStrength: 20, grainSize: .fine, vignette: -15),
            geometry: GeometrySettings(straightenDeg: 1.5)
        )

        let rafURL = rawFileURL("DSCF0475.raf")
        let jpgURL = rawFileURL("DSCF0475.JPG")

        try withTempDirectory("koma-immutability-test") { tmpDir in
            // Decode, render, and analyze both RAF and JPG
            for sourceURL in [rafURL, jpgURL] {
                let decoded = try decoder.decode(url: sourceURL, maxLongEdge: 1200, lensCorrection: true)
                let rendered = try engine.render(
                    sourceTexture: decoded.texture,
                    recipe: complexRecipe,
                    options: RenderOptions(outputColorSpace: .displayP3, pixelFormat: .rgba8Unorm, computeHistogram: true)
                )
                let analysis = try analyzer.analyze(rendered: rendered, engine: engine)
                #expect(analysis.width == rendered.width)
                #expect(analysis.height == rendered.height)
                #expect(analysis.histogramLuma.reduce(0, +) == rendered.width * rendered.height)
                #expect(!analysis.dominantColors.isEmpty)
            }

            // Export RAF to JPEG + 16-bit TIFF and JPG to PNG inside temp dir
            _ = try exporter.export(
                sourceURL: rafURL,
                outputURL: tmpDir.appendingPathComponent("raf_export.jpg"),
                recipe: complexRecipe,
                options: ExportOptions(format: .jpeg, colorSpace: .displayP3, maxLongEdge: 800)
            )
            _ = try exporter.export(
                sourceURL: rafURL,
                outputURL: tmpDir.appendingPathComponent("raf_export.tiff"),
                recipe: complexRecipe,
                options: ExportOptions(format: .tiff16, colorSpace: .displayP3, maxLongEdge: 600)
            )
            _ = try exporter.export(
                sourceURL: jpgURL,
                outputURL: tmpDir.appendingPathComponent("jpg_export.png"),
                recipe: complexRecipe,
                options: ExportOptions(format: .png, colorSpace: .sRGB, maxLongEdge: 600)
            )
        }

        let afterHashes = try snapshotRawDirectoryHashes()
        #expect(afterHashes == beforeHashes, "raw/ or raw/.koma/ files changed during pipeline execution!")
    }
}
