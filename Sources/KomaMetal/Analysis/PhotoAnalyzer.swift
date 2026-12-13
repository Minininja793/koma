import Foundation
import KomaCore
import Metal

/// Computes `KomaCore.PhotoAnalysis` (O(256) tonal statistics from GPU histograms + 96px deterministic k-means palette).
public final class PhotoAnalyzer: Sendable {
    public init() {}

    /// Analyze a rendered image using its GPU histogram (or computing one via `engine`) plus GPU-downsampled k-means.
    public func analyze(
        rendered: RenderedImage,
        engine: MetalRenderEngine,
        dominantColorCount: Int = 5
    ) throws -> PhotoAnalysis {
        let histogram: GPUHistogramResult
        if let existing = rendered.histogram {
            histogram = existing
        } else {
            histogram = try engine.computeHistogram(texture: rendered.texture)
        }
        let thumb = try engine.downsampleToRGBA8(texture: rendered.texture, maxLongEdge: 96)
        return buildAnalysis(
            histogram: histogram,
            thumbWidth: thumb.width,
            thumbHeight: thumb.height,
            thumbRGBA8: thumb.rgba8,
            dominantColorCount: dominantColorCount
        )
    }

    /// Analyze a texture given a precomputed `GPUHistogramResult`.
    ///
    /// If `engine` is provided, downsamples to 96px on the GPU; otherwise reads back from `texture`.
    public func analyze(
        texture: any MTLTexture,
        histogram: GPUHistogramResult,
        engine: MetalRenderEngine? = nil,
        dominantColorCount: Int = 5
    ) throws -> PhotoAnalysis {
        if let engine {
            let thumb = try engine.downsampleToRGBA8(texture: texture, maxLongEdge: 96)
            return buildAnalysis(
                histogram: histogram,
                thumbWidth: thumb.width,
                thumbHeight: thumb.height,
                thumbRGBA8: thumb.rgba8,
                dominantColorCount: dominantColorCount
            )
        }

        let rendered = RenderedImage(
            texture: texture,
            colorSpace: .displayP3,
            pixelFormat: texture.pixelFormat == .rgba16Unorm ? .rgba16Unorm : .rgba8Unorm,
            histogram: histogram
        )
        let rgba8: [UInt8]
        if texture.pixelFormat == .rgba8Unorm {
            rgba8 = try rendered.readRGBA8Bytes()
        } else {
            let floats = try rendered.readRGBAFloat32()
            rgba8 = floats.map { UInt8(min(max(($0 * 255.0).rounded(), 0.0), 255.0)) }
        }
        let thumb = downsampleRGBA8OnCPU(width: texture.width, height: texture.height, rgba8: rgba8, maxLongEdge: 96)
        return buildAnalysis(
            histogram: histogram,
            thumbWidth: thumb.width,
            thumbHeight: thumb.height,
            thumbRGBA8: thumb.rgba8,
            dominantColorCount: dominantColorCount
        )
    }

    /// Pure CPU analysis on tightly packed RGBA8 bytes (`width * height * 4`).
    public func analyzeRGBA8(
        width: Int,
        height: Int,
        rgba8: [UInt8],
        dominantColorCount: Int = 5
    ) -> PhotoAnalysis {
        let total = width * height
        guard total > 0, rgba8.count >= total * 4 else {
            return PhotoAnalysis(
                width: width,
                height: height,
                histogramR: [Int](repeating: 0, count: 256),
                histogramG: [Int](repeating: 0, count: 256),
                histogramB: [Int](repeating: 0, count: 256),
                histogramLuma: [Int](repeating: 0, count: 256),
                meanLuminance: 0.0,
                medianLuminance: 0.0,
                stdLuminance: 0.0,
                shadowClipPct: 0.0,
                highlightClipPct: 0.0,
                dynamicRangeP01: 0.0,
                dynamicRangeP99: 0.0,
                dynamicRangeSpan: 0.0,
                meanSaturation: 0.0,
                dominantColors: []
            )
        }

        var histR = [Int](repeating: 0, count: 256)
        var histG = [Int](repeating: 0, count: 256)
        var histB = [Int](repeating: 0, count: 256)
        var histLuma = [Int](repeating: 0, count: 256)
        var shadowClips = 0
        var highlightClips = 0
        var satSum = 0.0

        for idx in 0..<total {
            let base = idx * 4
            let r = Int(rgba8[base])
            let g = Int(rgba8[base + 1])
            let b = Int(rgba8[base + 2])

            histR[r] += 1
            histG[g] += 1
            histB[b] += 1

            let lumaF = Double(r) * 0.2126 + Double(g) * 0.7152 + Double(b) * 0.0722
            let lumaBin = min(max(Int(lumaF.rounded()), 0), 255)
            histLuma[lumaBin] += 1

            if r <= 2 && g <= 2 && b <= 2 {
                shadowClips += 1
            }
            if r >= 253 || g >= 253 || b >= 253 {
                highlightClips += 1
            }

            let cMax = Double(max(r, max(g, b))) / 255.0
            let cMin = Double(min(r, min(g, b))) / 255.0
            if cMax > 1e-6 {
                satSum += (cMax - cMin) / cMax
            }
        }

        let gpuHist = GPUHistogramResult(
            width: width,
            height: height,
            histogramR: histR,
            histogramG: histG,
            histogramB: histB,
            histogramLuma: histLuma,
            shadowClipCount: shadowClips,
            highlightClipCount: highlightClips,
            meanSaturation: satSum / Double(total)
        )
        let thumb = downsampleRGBA8OnCPU(width: width, height: height, rgba8: rgba8, maxLongEdge: 96)
        return buildAnalysis(
            histogram: gpuHist,
            thumbWidth: thumb.width,
            thumbHeight: thumb.height,
            thumbRGBA8: thumb.rgba8,
            dominantColorCount: dominantColorCount
        )
    }

    // MARK: - O(256) Histogram Statistics & K-Means

    private func buildAnalysis(
        histogram: GPUHistogramResult,
        thumbWidth: Int,
        thumbHeight: Int,
        thumbRGBA8: [UInt8],
        dominantColorCount: Int
    ) -> PhotoAnalysis {
        let total = histogram.histogramLuma.reduce(0, +)
        let pixelCount = max(total, histogram.width * histogram.height)

        guard pixelCount > 0 else {
            return PhotoAnalysis(
                width: histogram.width,
                height: histogram.height,
                histogramR: histogram.histogramR,
                histogramG: histogram.histogramG,
                histogramB: histogram.histogramB,
                histogramLuma: histogram.histogramLuma,
                meanLuminance: 0.0,
                medianLuminance: 0.0,
                stdLuminance: 0.0,
                shadowClipPct: 0.0,
                highlightClipPct: 0.0,
                dynamicRangeP01: 0.0,
                dynamicRangeP99: 0.0,
                dynamicRangeSpan: 0.0,
                meanSaturation: 0.0,
                dominantColors: []
            )
        }

        let totalD = Double(pixelCount)
        var weightedSum = 0.0
        for bin in 0..<256 {
            let c = histogram.histogramLuma[bin]
            if c > 0 {
                weightedSum += (Double(bin) / 255.0) * Double(c)
            }
        }
        let meanLuma = weightedSum / totalD

        var varianceSum = 0.0
        for bin in 0..<256 {
            let c = histogram.histogramLuma[bin]
            if c > 0 {
                let diff = (Double(bin) / 255.0) - meanLuma
                varianceSum += diff * diff * Double(c)
            }
        }
        let stdLuma = sqrt(max(0.0, varianceSum / totalD))

        let p01 = histogramPercentile(histogram.histogramLuma, total: pixelCount, percentile: 1.0)
        let p50 = histogramPercentile(histogram.histogramLuma, total: pixelCount, percentile: 50.0)
        let p99 = histogramPercentile(histogram.histogramLuma, total: pixelCount, percentile: 99.0)
        let span = max(0.0, p99 - p01)

        let shadowClipPct = (Double(histogram.shadowClipCount) / totalD) * 100.0
        let highlightClipPct = (Double(histogram.highlightClipCount) / totalD) * 100.0

        let dominant = extractDominantColors(
            width: thumbWidth,
            height: thumbHeight,
            rgba8: thumbRGBA8,
            k: dominantColorCount
        )

        return PhotoAnalysis(
            width: histogram.width,
            height: histogram.height,
            histogramR: histogram.histogramR,
            histogramG: histogram.histogramG,
            histogramB: histogram.histogramB,
            histogramLuma: histogram.histogramLuma,
            meanLuminance: roundTo(meanLuma, decimals: 4),
            medianLuminance: roundTo(p50, decimals: 4),
            stdLuminance: roundTo(stdLuma, decimals: 4),
            shadowClipPct: roundTo(shadowClipPct, decimals: 3),
            highlightClipPct: roundTo(highlightClipPct, decimals: 3),
            dynamicRangeP01: roundTo(p01, decimals: 4),
            dynamicRangeP99: roundTo(p99, decimals: 4),
            dynamicRangeSpan: roundTo(span, decimals: 4),
            meanSaturation: roundTo(histogram.meanSaturation, decimals: 4),
            dominantColors: dominant
        )
    }

    private func histogramPercentile(_ bins: [Int], total: Int, percentile: Double) -> Double {
        guard total > 0 else { return 0.0 }
        let rank = (percentile / 100.0) * Double(total - 1)
        let loIdx = Int(floor(rank))
        let hiIdx = Int(ceil(rank))
        let frac = rank - Double(loIdx)

        var cumulative = 0
        var loVal = 0.0
        var hiVal = 0.0
        var foundLo = false
        var foundHi = false

        for bin in 0..<256 {
            cumulative += bins[bin]
            if !foundLo && cumulative > loIdx {
                loVal = Double(bin) / 255.0
                foundLo = true
            }
            if !foundHi && cumulative > hiIdx {
                hiVal = Double(bin) / 255.0
                foundHi = true
                break
            }
        }
        return loVal * (1.0 - frac) + hiVal * frac
    }

    /// Deterministic k-means dominant color extraction matching `python-prototype/analysis.py`.
    private func extractDominantColors(
        width: Int,
        height: Int,
        rgba8: [UInt8],
        k: Int
    ) -> [DominantColor] {
        let nSamples = width * height
        guard nSamples > 0, k > 0, rgba8.count >= nSamples * 4 else {
            return []
        }

        var samples = [(r: Float, g: Float, b: Float)](repeating: (0, 0, 0), count: nSamples)
        var lumas = [(luma: Float, index: Int)]()
        lumas.reserveCapacity(nSamples)

        for i in 0..<nSamples {
            let base = i * 4
            let r = Float(rgba8[base])
            let g = Float(rgba8[base + 1])
            let b = Float(rgba8[base + 2])
            samples[i] = (r, g, b)
            let luma = r * 0.2126 + g * 0.7152 + b * 0.0722
            lumas.append((luma, i))
        }

        // Deterministic initialization using evenly spaced sorted luminance samples
        lumas.sort { a, b in
            if a.luma != b.luma { return a.luma < b.luma }
            return a.index < b.index
        }

        let kEff = min(k, nSamples)
        var centers = [(r: Float, g: Float, b: Float)](repeating: (0, 0, 0), count: kEff)
        if kEff == 1 {
            centers[0] = samples[lumas[0].index]
        } else {
            for ci in 0..<kEff {
                let pos = Int(floor(Double(ci) * Double(nSamples - 1) / Double(kEff - 1)))
                centers[ci] = samples[lumas[pos].index]
            }
        }

        var labels = [Int](repeating: -1, count: nSamples)
        for _ in 0..<10 {
            var changed = false
            for i in 0..<nSamples {
                let s = samples[i]
                var bestIdx = 0
                var bestDist = Float.greatestFiniteMagnitude
                for ci in 0..<kEff {
                    let c = centers[ci]
                    let dr = s.r - c.r
                    let dg = s.g - c.g
                    let db = s.b - c.b
                    let d = dr * dr + dg * dg + db * db
                    if d < bestDist {
                        bestDist = d
                        bestIdx = ci
                    }
                }
                if labels[i] != bestIdx {
                    labels[i] = bestIdx
                    changed = true
                }
            }
            if !changed {
                break
            }

            var sumR = [Double](repeating: 0, count: kEff)
            var sumG = [Double](repeating: 0, count: kEff)
            var sumB = [Double](repeating: 0, count: kEff)
            var counts = [Int](repeating: 0, count: kEff)
            for i in 0..<nSamples {
                let ci = labels[i]
                sumR[ci] += Double(samples[i].r)
                sumG[ci] += Double(samples[i].g)
                sumB[ci] += Double(samples[i].b)
                counts[ci] += 1
            }
            for ci in 0..<kEff where counts[ci] > 0 {
                let cnt = Double(counts[ci])
                centers[ci] = (Float(sumR[ci] / cnt), Float(sumG[ci] / cnt), Float(sumB[ci] / cnt))
            }
        }

        var finalCounts = [Int](repeating: 0, count: kEff)
        for label in labels where label >= 0 && label < kEff {
            finalCounts[label] += 1
        }

        let sortedClusters = (0..<kEff).sorted { a, b in
            if finalCounts[a] != finalCounts[b] {
                return finalCounts[a] > finalCounts[b]
            }
            return a < b
        }

        var palette: [DominantColor] = []
        palette.reserveCapacity(kEff)
        for ci in sortedClusters {
            let cnt = finalCounts[ci]
            guard cnt > 0 else { continue }
            let r = min(max(Int(centers[ci].r.rounded()), 0), 255)
            let g = min(max(Int(centers[ci].g.rounded()), 0), 255)
            let b = min(max(Int(centers[ci].b.rounded()), 0), 255)
            let hex = String(format: "#%02X%02X%02X", r, g, b)
            palette.append(
                DominantColor(
                    hex: hex,
                    r: r,
                    g: g,
                    b: b,
                    proportion: roundTo(Double(cnt) / Double(nSamples), decimals: 4)
                )
            )
        }
        return palette
    }

    private func downsampleRGBA8OnCPU(
        width: Int,
        height: Int,
        rgba8: [UInt8],
        maxLongEdge: Int
    ) -> (width: Int, height: Int, rgba8: [UInt8]) {
        let longEdge = max(width, height)
        if longEdge <= maxLongEdge {
            return (width, height, rgba8)
        }
        let scale = Double(maxLongEdge) / Double(longEdge)
        let dstW = max(1, Int((Double(width) * scale).rounded()))
        let dstH = max(1, Int((Double(height) * scale).rounded()))
        let scaleX = Double(width) / Double(dstW)
        let scaleY = Double(height) / Double(dstH)

        var out = [UInt8](repeating: 255, count: dstW * dstH * 4)
        for dy in 0..<dstH {
            let y0 = min(Int(floor(Double(dy) * scaleY)), height - 1)
            let y1 = min(max(y0 + 1, Int(ceil(Double(dy + 1) * scaleY))), height)
            let stepY = max(1, (y1 - y0) / 8)
            for dx in 0..<dstW {
                let x0 = min(Int(floor(Double(dx) * scaleX)), width - 1)
                let x1 = min(max(x0 + 1, Int(ceil(Double(dx + 1) * scaleX))), width)
                let stepX = max(1, (x1 - x0) / 8)

                var sr = 0
                var sg = 0
                var sb = 0
                var cnt = 0
                var y = y0
                while y < y1 {
                    var x = x0
                    while x < x1 {
                        let base = (y * width + x) * 4
                        sr += Int(rgba8[base])
                        sg += Int(rgba8[base + 1])
                        sb += Int(rgba8[base + 2])
                        cnt += 1
                        x += stepX
                    }
                    y += stepY
                }
                let outBase = (dy * dstW + dx) * 4
                let denom = max(1, cnt)
                out[outBase] = UInt8(sr / denom)
                out[outBase + 1] = UInt8(sg / denom)
                out[outBase + 2] = UInt8(sb / denom)
            }
        }
        return (dstW, dstH, out)
    }

    private func roundTo(_ value: Double, decimals: Int) -> Double {
        let factor = pow(10.0, Double(decimals))
        return (value * factor).rounded() / factor
    }
}
