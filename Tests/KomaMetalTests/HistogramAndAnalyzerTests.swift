import Foundation
import KomaCore
import KomaMetal
import Metal
import Testing

@Suite("Pass 4 GPU Histogram & PhotoAnalyzer")
struct HistogramAndAnalyzerTests {

    @Test("GPU 256-bin histogram sums equal pixel count and clip counts match known synthetic image")
    func testGPUHistogramCountsAndClipping() throws {
        let engine = try makeTestEngine()
        let analyzer = PhotoAnalyzer()

        // 100x100 image split into 4 exact 25% quadrants:
        // - Q1 (25%): pure black (0, 0, 0) -> shadow clipped
        // - Q2 (25%): pure white (2.0, 2.0, 2.0) with rolloff off -> highlight clipped
        // - Q3 (25%): vivid red (0.5, 0.0, 0.0) -> midtone, high saturation
        // - Q4 (25%): neutral mid-gray (0.18, 0.18, 0.18) -> midtone, zero saturation
        let w = 100
        let h = 100
        var data = [Float](repeating: 0, count: w * h * 4)
        for y in 0..<h {
            for x in 0..<w {
                let base = (y * w + x) * 4
                let top = y < h / 2
                let left = x < w / 2
                if top && left {
                    data[base] = 0.0; data[base + 1] = 0.0; data[base + 2] = 0.0
                } else if top && !left {
                    data[base] = 1.5; data[base + 1] = 1.5; data[base + 2] = 1.5
                } else if !top && left {
                    data[base] = 0.5; data[base + 1] = 0.0; data[base + 2] = 0.0
                } else {
                    data[base] = 0.18; data[base + 1] = 0.18; data[base + 2] = 0.18
                }
                data[base + 3] = 1.0
            }
        }

        let srcTex = try engine.makeLinearTexture(width: w, height: h, rgbaFloat32: data)
        let rendered = try engine.render(
            sourceTexture: srcTex,
            recipe: EditRecipe(),
            options: RenderOptions(
                outputColorSpace: .displayP3,
                pixelFormat: .rgba8Unorm,
                applyHighlightRolloff: false,
                computeHistogram: true
            )
        )

        let gpuHist = try #require(rendered.histogram)
        let expectedPixels = w * h

        #expect(gpuHist.width == w)
        #expect(gpuHist.height == h)
        #expect(gpuHist.histogramR.count == 256)
        #expect(gpuHist.histogramG.count == 256)
        #expect(gpuHist.histogramB.count == 256)
        #expect(gpuHist.histogramLuma.count == 256)

        #expect(gpuHist.histogramR.reduce(0, +) == expectedPixels)
        #expect(gpuHist.histogramG.reduce(0, +) == expectedPixels)
        #expect(gpuHist.histogramB.reduce(0, +) == expectedPixels)
        #expect(gpuHist.histogramLuma.reduce(0, +) == expectedPixels)

        // Exactly 2500 shadow-clipped pixels (pure black quadrant) and 2500 highlight-clipped pixels (white quadrant)
        #expect(gpuHist.shadowClipCount == 2500)
        #expect(gpuHist.highlightClipCount == 2500)

        // Compare GPU PhotoAnalysis against CPU analyzeRGBA8 on the exact same rendered bytes
        let gpuAnalysis = try analyzer.analyze(rendered: rendered, engine: engine, dominantColorCount: 4)
        let rgba8 = try rendered.readRGBA8Bytes()
        let cpuAnalysis = analyzer.analyzeRGBA8(width: w, height: h, rgba8: rgba8, dominantColorCount: 4)

        #expect(gpuAnalysis.histogramR == cpuAnalysis.histogramR)
        #expect(gpuAnalysis.histogramG == cpuAnalysis.histogramG)
        #expect(gpuAnalysis.histogramB == cpuAnalysis.histogramB)
        #expect(gpuAnalysis.histogramLuma == cpuAnalysis.histogramLuma)
        #expect(abs(gpuAnalysis.shadowClipPct - 25.0) < 0.01)
        #expect(abs(gpuAnalysis.highlightClipPct - 25.0) < 0.01)
        #expect(abs(gpuAnalysis.meanLuminance - cpuAnalysis.meanLuminance) < 1e-3)
        #expect(abs(gpuAnalysis.medianLuminance - cpuAnalysis.medianLuminance) < 1e-3)
        #expect(abs(gpuAnalysis.stdLuminance - cpuAnalysis.stdLuminance) < 1e-3)
        #expect(abs(gpuAnalysis.dynamicRangeP01 - cpuAnalysis.dynamicRangeP01) < 1e-3)
        #expect(abs(gpuAnalysis.dynamicRangeP99 - cpuAnalysis.dynamicRangeP99) < 1e-3)
        #expect(abs(gpuAnalysis.dynamicRangeSpan - cpuAnalysis.dynamicRangeSpan) < 1e-3)
        #expect(abs(gpuAnalysis.meanSaturation - cpuAnalysis.meanSaturation) < 5e-3)

        // Dominant colors: 4 clusters each roughly ~0.25 proportion, sorted descending, valid hex strings
        #expect(gpuAnalysis.dominantColors.count == 4)
        let totalProp = gpuAnalysis.dominantColors.reduce(0.0) { $0 + $1.proportion }
        #expect(abs(totalProp - 1.0) < 0.02)
        for dc in gpuAnalysis.dominantColors {
            #expect(dc.hex.hasPrefix("#") && dc.hex.count == 7)
            #expect(dc.rgb.count == 3)
            #expect(dc.proportion > 0.15 && dc.proportion < 0.35)
        }
    }

    @Test("Standalone computeHistogram matches inline Pass 4 histogram")
    func testStandaloneHistogramParity() throws {
        let engine = try makeTestEngine()
        let chartTex = try engine.makeLinearTexture(
            width: 192,
            height: 128,
            rgbaFloat32: makeSyntheticChartRGBA32(width: 192, height: 128)
        )
        let rendered = try engine.render(
            sourceTexture: chartTex,
            recipe: EditRecipe(filmSim: FilmSimSettings(profileId: "classic_neg", strength: 0.85)),
            options: RenderOptions(computeHistogram: true)
        )
        let inlineHist = try #require(rendered.histogram)
        let standaloneHist = try engine.computeHistogram(texture: rendered.texture)
        #expect(inlineHist == standaloneHist)
    }
}
