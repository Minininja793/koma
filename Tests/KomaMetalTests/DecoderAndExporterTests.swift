import CoreGraphics
import Foundation
import ImageIO
import KomaCore
import KomaMetal
import Metal
import Testing

@Suite("CIRAWDecoder, RasterDecoder, TextureLRUCache & ImageExporter")
struct DecoderAndExporterTests {

    // MARK: - CIRAWDecoder & RasterDecoder

    @Test(
        "CIRAWDecoder decodes raw/DSCF0475.raf in proxy & full-res modes with right-side-up orientation matching JPG",
        .enabled(if: hasRawSample("DSCF0475.raf") && hasRawSample("DSCF0475.JPG"))
    )
    func testCIRAWDecoderProxyFullResOrientationAndLensToggle() throws {
        let rafURL = rawFileURL("DSCF0475.raf")
        let jpgURL = rawFileURL("DSCF0475.JPG")
        #expect(FileManager.default.fileExists(atPath: rafURL.path))
        #expect(FileManager.default.fileExists(atPath: jpgURL.path))

        let engine = try makeTestEngine()
        let rawDecoder = CIRAWDecoder(device: engine.device, commandQueue: engine.commandQueue)
        let rasterDecoder = RasterDecoder(device: engine.device, commandQueue: engine.commandQueue)

        // 1. Embedded JPEG preview extraction
        let preview = try #require(rawDecoder.extractEmbeddedPreview(url: rafURL))
        #expect(preview.count > 10_000)
        #expect(preview[preview.startIndex] == 0xFF && preview[preview.startIndex + 1] == 0xD8)

        // 2. Proxy decode (maxLongEdge = 1200)
        let rafProxy = try rawDecoder.decode(url: rafURL, maxLongEdge: 1200, lensCorrection: true)
        #expect(rafProxy.isProxy == true)
        #expect(rafProxy.texture.pixelFormat == .rgba16Float)
        #expect(max(rafProxy.width, rafProxy.height) <= 1202)
        #expect(max(rafProxy.width, rafProxy.height) >= 1000)
        // DSCF0475.raf is EXIF orientation 6 (portrait: height > width, aspect ~2:3)
        #expect(rafProxy.height > rafProxy.width, "Expected portrait orientation for DSCF0475.raf, got \(rafProxy.width)x\(rafProxy.height)")
        let rafAspect = Double(rafProxy.width) / Double(rafProxy.height)
        #expect(abs(rafAspect - (2.0 / 3.0)) < 0.03)

        // Decode companion JPG at same proxy size and verify right-side-up correlation
        // (catches upside-down Y-flip bugs between Core Image bottom-left and Metal top-left!)
        let jpgProxy = try rasterDecoder.decode(url: jpgURL, maxLongEdge: 1200, lensCorrection: false)
        #expect(jpgProxy.isProxy == true)
        #expect(jpgProxy.height > jpgProxy.width)
        let jpgAspect = Double(jpgProxy.width) / Double(jpgProxy.height)
        #expect(abs(rafAspect - jpgAspect) < 0.03)

        // Verify finite non-zero pixels on both decoded textures
        let rafSmall = try engine.downsampleToRGBA8(texture: rafProxy.texture, maxLongEdge: 64)
        let jpgSmall = try engine.downsampleToRGBA8(texture: jpgProxy.texture, maxLongEdge: 64)

        let rafFloats = try readTextureFloat32(rafProxy.texture)
        var nonZeroCount = 0
        var finiteAll = true
        for i in stride(from: 0, to: rafFloats.count, by: 64) {
            let v = rafFloats[i]
            if !v.isFinite {
                finiteAll = false
                break
            }
            if v > 1e-4 { nonZeroCount += 1 }
        }
        #expect(finiteAll)
        #expect(nonZeroCount > 100)

        // Compute normalized correlation between RAF and JPG luminance on a 32x48 grid:
        // upright correlation must strongly beat vertically-flipped correlation!
        func sampleLumaGrid(w: Int, h: Int, rgba8: [UInt8], flipY: Bool) -> [Double] {
            let gw = 24
            let gh = 36
            var grid = [Double](repeating: 0, count: gw * gh)
            for gy in 0..<gh {
                let sy = flipY
                    ? (h - 1 - min(h - 1, (gy * h) / gh))
                    : min(h - 1, (gy * h) / gh)
                for gx in 0..<gw {
                    let sx = min(w - 1, (gx * w) / gw)
                    let base = (sy * w + sx) * 4
                    grid[gy * gw + gx] = 0.2126 * Double(rgba8[base])
                        + 0.7152 * Double(rgba8[base + 1])
                        + 0.0722 * Double(rgba8[base + 2])
                }
            }
            return grid
        }

        func pearson(_ a: [Double], _ b: [Double]) -> Double {
            let n = Double(a.count)
            let ma = a.reduce(0, +) / n
            let mb = b.reduce(0, +) / n
            var num = 0.0, da = 0.0, db = 0.0
            for i in 0..<a.count {
                let xa = a[i] - ma
                let xb = b[i] - mb
                num += xa * xb
                da += xa * xa
                db += xb * xb
            }
            let denom = sqrt(da * db)
            return denom > 1e-9 ? num / denom : 0.0
        }

        let rafGrid = sampleLumaGrid(w: rafSmall.width, h: rafSmall.height, rgba8: rafSmall.rgba8, flipY: false)
        let jpgUpright = sampleLumaGrid(w: jpgSmall.width, h: jpgSmall.height, rgba8: jpgSmall.rgba8, flipY: false)
        let jpgFlipped = sampleLumaGrid(w: jpgSmall.width, h: jpgSmall.height, rgba8: jpgSmall.rgba8, flipY: true)

        let corrUpright = pearson(rafGrid, jpgUpright)
        let corrFlipped = pearson(rafGrid, jpgFlipped)
        #expect(corrUpright > 0.75, "Expected strong upright correlation between RAF and JPG, got \(corrUpright)")
        #expect(corrUpright > corrFlipped + 0.30, "Upright corr (\(corrUpright)) must beat flipped corr (\(corrFlipped))")

        // 3. Lens correction toggle (true vs false both succeed cleanly)
        let rafNoLens = try rawDecoder.decode(url: rafURL, maxLongEdge: 1200, lensCorrection: false)
        #expect(rafNoLens.lensCorrectionApplied == false)
        #expect(rafNoLens.width > 0 && rafNoLens.height > 0)

        // 4. Full-res decode (40MP Fujifilm X-E5: ~5152x7728 portrait)
        let rafFull = try rawDecoder.decode(url: rafURL, maxLongEdge: nil, lensCorrection: true)
        #expect(rafFull.isProxy == false)
        #expect(rafFull.height > rafFull.width)
        #expect(rafFull.width >= 5000 && rafFull.height >= 7500)
        #expect(rafFull.texture.pixelFormat == .rgba16Float)
    }

    @Test("TextureLRUCache caches hits, distinguishes keys, and evicts LRU entries")
    func testTextureLRUCacheBehavior() throws {
        let engine = try makeTestEngine()
        let cache = TextureLRUCache(maxEntries: 2, maxMemoryBytes: 64 * 1024 * 1024)
        let decoder = ImageDecoder(device: engine.device, commandQueue: engine.commandQueue, cache: cache)

        try withTempDirectory("koma-lru-test") { tmpDir in
            let jpgURL: URL
            if hasRawSample("DSCF0475.JPG") {
                jpgURL = rawFileURL("DSCF0475.JPG")
            } else {
                // Self-contained 800x600 synthetic JPEG when local raw/ samples are absent
                let synthURL = tmpDir.appendingPathComponent("synthetic.jpg")
                let w = 800, h = 600
                var pixels = [UInt8](repeating: 128, count: w * h * 4)
                for y in 0..<h {
                    for x in 0..<w {
                        let i = (y * w + x) * 4
                        pixels[i] = UInt8((x * 255) / w)
                        pixels[i + 1] = UInt8((y * 255) / h)
                        pixels[i + 2] = 160
                        pixels[i + 3] = 255
                    }
                }
                let cs = CGColorSpaceCreateDeviceRGB()
                let ctx = try #require(CGContext(
                    data: &pixels,
                    width: w,
                    height: h,
                    bitsPerComponent: 8,
                    bytesPerRow: w * 4,
                    space: cs,
                    bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
                ))
                let cgImg = try #require(ctx.makeImage())
                let dest = try #require(CGImageDestinationCreateWithURL(synthURL as CFURL, "public.jpeg" as CFString, 1, nil))
                CGImageDestinationAddImage(dest, cgImg, nil)
                #expect(CGImageDestinationFinalize(dest))
                jpgURL = synthURL
            }

            let d1 = try decoder.decode(url: jpgURL, maxLongEdge: 400, lensCorrection: false)
            #expect(cache.count == 1)

            // Cache hit returns identical texture object
            let d1Hit = try decoder.decode(url: jpgURL, maxLongEdge: 400, lensCorrection: false)
            #expect(d1Hit.texture === d1.texture)
            #expect(cache.count == 1)

            // Distinct maxLongEdge inserts second entry
            _ = try decoder.decode(url: jpgURL, maxLongEdge: 600, lensCorrection: false)
            #expect(cache.count == 2)

            // Third distinct entry evicts LRU (maxEntries = 2)
            _ = try decoder.decode(url: jpgURL, maxLongEdge: 800, lensCorrection: false)
            #expect(cache.count == 2)

            cache.removeAll()
            #expect(cache.count == 0)
            #expect(cache.currentMemoryBytes == 0)
        }
    }

    // MARK: - ImageExporter

    @Test(
        "ImageExporter writes JPEG, PNG, 16-bit TIFF, and HEIC with ICC profiles, sanitized EXIF, and overwrite guards",
        .enabled(if: hasRawSample("DSCF0475.raf"))
    )
    func testImageExporterFormatsICCExifAndGuards() throws {
        let engine = try makeTestEngine()
        let exporter = ImageExporter(engine: engine)
        let rafURL = rawFileURL("DSCF0475.raf")
        let recipe = EditRecipe(
            filmSim: FilmSimSettings(profileId: "classic_neg", strength: 0.9),
            light: LightSettings(highlights: -10, shadows: 15)
        )

        try withTempDirectory("koma-export-test") { tmpDir in
            // 1. JPEG (Display P3, EXIF preserved)
            let jpgOut = tmpDir.appendingPathComponent("out_p3.jpg")
            let jpgRes = try exporter.export(
                sourceURL: rafURL,
                outputURL: jpgOut,
                recipe: recipe,
                options: ExportOptions(
                    format: .jpeg,
                    quality: 92,
                    colorSpace: .displayP3,
                    maxLongEdge: 800,
                    preserveExif: true,
                    overwrite: false
                )
            )
            #expect(jpgRes.format == .jpeg)
            #expect(jpgRes.bitDepth == 8)
            #expect(jpgRes.colorSpace == .displayP3)
            #expect(max(jpgRes.width, jpgRes.height) == 800)
            #expect(jpgRes.height > jpgRes.width)
            #expect(jpgRes.fileSizeBytes > 5_000)
            #expect(jpgRes.exifPreserved == true)
            #expect(jpgRes.iccEmbedded == true)

            let jpgSource = try #require(CGImageSourceCreateWithURL(jpgOut as CFURL, nil))
            let jpgCG = try #require(CGImageSourceCreateImageAtIndex(jpgSource, 0, nil))
            #expect(jpgCG.bitsPerComponent == 8)
            #expect(jpgCG.width == jpgRes.width && jpgCG.height == jpgRes.height)
            let jpgCSName = jpgCG.colorSpace?.name as String?
            #expect(jpgCSName == (CGColorSpace.displayP3 as String))

            let jpgProps = try #require(CGImageSourceCopyPropertiesAtIndex(jpgSource, 0, nil) as? [CFString: Any])
            let jpgOrientation = jpgProps[kCGImagePropertyOrientation] as? Int
            #expect(jpgOrientation == nil || jpgOrientation == 1)
            let jpgTIFF = try #require(jpgProps[kCGImagePropertyTIFFDictionary] as? [CFString: Any])
            #expect((jpgTIFF[kCGImagePropertyTIFFSoftware] as? String) == "Koma")
            #expect((jpgTIFF[kCGImagePropertyTIFFMake] as? String)?.uppercased().contains("FUJI") == true)

            // 2. PNG (sRGB, EXIF stripped)
            let pngOut = tmpDir.appendingPathComponent("out_srgb.png")
            let pngRes = try exporter.export(
                sourceURL: rafURL,
                outputURL: pngOut,
                recipe: recipe,
                options: ExportOptions(
                    format: .png,
                    colorSpace: .sRGB,
                    maxLongEdge: 600,
                    preserveExif: false,
                    overwrite: false
                )
            )
            #expect(pngRes.format == .png)
            #expect(pngRes.bitDepth == 8)
            #expect(pngRes.colorSpace == .sRGB)
            #expect(pngRes.exifPreserved == false)
            let pngSource = try #require(CGImageSourceCreateWithURL(pngOut as CFURL, nil))
            let pngCG = try #require(CGImageSourceCreateImageAtIndex(pngSource, 0, nil))
            #expect(pngCG.colorSpace?.name == CGColorSpace.sRGB)

            // 3. 16-bit TIFF (Display P3, bitsPerComponent == 16!)
            let tiffOut = tmpDir.appendingPathComponent("out_16bit.tiff")
            let tiffRes = try exporter.export(
                sourceURL: rafURL,
                outputURL: tiffOut,
                recipe: recipe,
                options: ExportOptions(
                    format: .tiff16,
                    colorSpace: .displayP3,
                    maxLongEdge: 600,
                    preserveExif: true,
                    overwrite: false
                )
            )
            #expect(tiffRes.format == .tiff16)
            #expect(tiffRes.bitDepth == 16)
            let tiffSource = try #require(CGImageSourceCreateWithURL(tiffOut as CFURL, nil))
            let tiffCG = try #require(CGImageSourceCreateImageAtIndex(tiffSource, 0, nil))
            #expect(tiffCG.bitsPerComponent == 16, "16-bit TIFF must decode with bitsPerComponent == 16, got \(tiffCG.bitsPerComponent)")
            #expect(tiffCG.colorSpace?.name == CGColorSpace.displayP3)
            let tiffProps = try #require(CGImageSourceCopyPropertiesAtIndex(tiffSource, 0, nil) as? [CFString: Any])
            let tiffDict = try #require(tiffProps[kCGImagePropertyTIFFDictionary] as? [CFString: Any])
            #expect((tiffDict[kCGImagePropertyTIFFSoftware] as? String) == "Koma")

            // 4. HEIC (Display P3)
            let heicOut = tmpDir.appendingPathComponent("out.heic")
            let heicRes = try exporter.export(
                sourceURL: rafURL,
                outputURL: heicOut,
                recipe: recipe,
                options: ExportOptions(
                    format: .heic,
                    quality: 90,
                    colorSpace: .displayP3,
                    maxLongEdge: 600,
                    preserveExif: true,
                    overwrite: false
                )
            )
            #expect(heicRes.format == .heic)
            #expect(heicRes.fileSizeBytes > 3_000)
            let heicSource = try #require(CGImageSourceCreateWithURL(heicOut as CFURL, nil))
            let heicCG = try #require(CGImageSourceCreateImageAtIndex(heicSource, 0, nil))
            #expect(heicCG.width == heicRes.width && heicCG.height == heicRes.height)
            #expect(heicCG.colorSpace?.name == CGColorSpace.displayP3)

            // 5. Strict non-destructive guards:
            // (a) Refuses overwriting original source file EVEN when overwrite == true
            #expect(throws: KomaMetalError.self) {
                _ = try exporter.export(
                    sourceURL: rafURL,
                    outputURL: rafURL,
                    recipe: recipe,
                    options: ExportOptions(format: .jpeg, maxLongEdge: 400, overwrite: true)
                )
            }

            // (b) Refuses overwriting an existing destination file when overwrite == false
            #expect(throws: KomaMetalError.self) {
                _ = try exporter.export(
                    sourceURL: rafURL,
                    outputURL: jpgOut,
                    recipe: recipe,
                    options: ExportOptions(format: .jpeg, maxLongEdge: 400, overwrite: false)
                )
            }

            // (c) Succeeds replacing non-source destination when overwrite == true
            let replaced = try exporter.export(
                sourceURL: rafURL,
                outputURL: jpgOut,
                recipe: recipe,
                options: ExportOptions(format: .jpeg, maxLongEdge: 400, overwrite: true)
            )
            #expect(max(replaced.width, replaced.height) == 400)
        }
    }
}
