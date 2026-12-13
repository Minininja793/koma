import Foundation
import simd
import Testing
@testable import KomaCore

private func projectRootURL() -> URL {
    // Tests/KomaCoreTests/FujiExifAndLutTests.swift -> repo root
    URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent()
        .deletingLastPathComponent()
        .deletingLastPathComponent()
}

private func rawFileURL(_ filename: String) -> URL {
    projectRootURL()
        .appendingPathComponent("raw", isDirectory: true)
        .appendingPathComponent(filename)
}

private func assetsLutsURL() -> URL {
    projectRootURL()
        .appendingPathComponent("assets/luts", isDirectory: true)
}

/// Deterministic PRNG (xorshift64*) for reproducible color-space sampling tests.
private struct SeededGenerator {
    private var state: UInt64

    init(seed: UInt64) {
        self.state = seed == 0 ? 0x9E3779B97F4A7C15 : seed
    }

    mutating func nextUInt64() -> UInt64 {
        state ^= state >> 12
        state ^= state << 25
        state ^= state >> 27
        return state &* 0x2545F4914F6CDD1D
    }

    mutating func nextFloat01() -> Float {
        Float(nextUInt64() >> 40) / Float(1 << 24)
    }

    mutating func nextRGB() -> SIMD3<Float> {
        SIMD3<Float>(nextFloat01(), nextFloat01(), nextFloat01())
    }
}

// MARK: - Fujifilm EXIF & MakerNotes Tests

@Suite("FujiExifReader")
struct FujiExifReaderTests {
    @Test("Extracts embedded JPEG and parses X-E5 MakerNotes from raw/DSCF0475.raf")
    func testRAFEmbeddedJPEGAndFujiMakerNotes() throws {
        let rafURL = rawFileURL("DSCF0475.raf")
        #expect(FileManager.default.fileExists(atPath: rafURL.path))

        let embedded = FujiExifReader.extractRAFEmbeddedJPEG(from: rafURL)
        #expect(embedded != nil)
        if let embedded {
            #expect(embedded.count > 10_000)
            #expect(embedded[embedded.startIndex] == 0xFF)
            #expect(embedded[embedded.startIndex + 1] == 0xD8)
        }

        let meta = try FujiExifReader.readPhotoMetadata(at: rafURL)
        #expect(meta.fileType == .raw)
        #expect(meta.fileExtension == ".raf")
        #expect(meta.filename == "DSCF0475.raf")
        #expect(meta.fileSizeBytes > 0)
        #expect(meta.cameraMake == "FUJIFILM")
        #expect(meta.cameraModel == "X-E5")
        #expect(meta.lensModel == "XF23mmF2.8 R WR")
        #expect(meta.iso == 500)
        #expect(meta.aperture == 11.0)
        #expect(meta.focalLengthMm == 23.0)
        #expect(meta.shutterSpeed == "1/450")
        #expect(meta.orientation == 6)
        // Orientation 6 swaps sensor 7728x5152 -> portrait 5152x7728
        #expect(meta.width == 5152)
        #expect(meta.height == 7728)

        let fuji = try #require(meta.fuji)
        #expect(fuji.filmMode == "Classic Neg")
        #expect(fuji.filmModeRaw == 0x0800)
        #expect(fuji.dynamicRange == "Standard")
        #expect(fuji.developmentDynamicRange == 400)
        #expect(fuji.colorChromeEffect == "Weak")
        #expect(fuji.colorChromeFxBlue == "Weak")
        #expect(fuji.grainRoughness == "Off")
        #expect(fuji.grainSize == "Off")
        #expect(fuji.wbShiftR == 0)
        #expect(fuji.wbShiftB == 0)
        #expect(fuji.whiteBalanceMode == "Auto (White Priority)")
        #expect(fuji.shadowTone == 0.0)
        #expect(fuji.highlightTone == 0.0)
        #expect(!fuji.rawTags.isEmpty)

        let baseline = recipeFromCameraMetadata(meta)
        #expect(baseline.filmSim.profileId == "classic_neg")
        #expect(baseline.color.colorChrome == .weak)
        #expect(baseline.whiteBalance.fujiWbR == 0)
        #expect(baseline.whiteBalance.fujiWbB == 0)
    }

    @Test("Parses X-E5 MakerNotes from raw/DSCF0475.JPG matching RAF companion")
    func testJPGFujiMakerNotesMatchesRAF() throws {
        let jpgURL = rawFileURL("DSCF0475.JPG")
        #expect(FileManager.default.fileExists(atPath: jpgURL.path))

        let meta = try FujiExifReader.readPhotoMetadata(at: jpgURL)
        #expect(meta.fileType == .raster)
        #expect(meta.fileExtension == ".jpg")
        #expect(meta.cameraMake == "FUJIFILM")
        #expect(meta.cameraModel == "X-E5")
        #expect(meta.lensModel == "XF23mmF2.8 R WR")
        #expect(meta.iso == 500)
        #expect(meta.width == 7728)
        #expect(meta.height == 5152)

        let fuji = try #require(meta.fuji)
        #expect(fuji.filmMode == "Classic Neg")
        #expect(fuji.developmentDynamicRange == 400)
        #expect(fuji.colorChromeEffect == "Weak")
        #expect(fuji.colorChromeFxBlue == "Weak")
    }

    @Test("Parses raw/IMG_0071.RAF including negative WB shift and signed tone tags")
    func testSecondRAFParsesCleanly() throws {
        let rafURL = rawFileURL("IMG_0071.RAF")
        #expect(FileManager.default.fileExists(atPath: rafURL.path))

        let meta = try FujiExifReader.readPhotoMetadata(at: rafURL)
        #expect(meta.fileType == .raw)
        #expect(meta.fileExtension == ".raf")
        #expect(meta.cameraMake == "FUJIFILM")
        #expect(meta.cameraModel == "X-E5")
        #expect(meta.iso == 500)
        #expect(meta.shutterSpeed == "1/100")
        #expect(meta.aperture == 5.6)
        #expect(meta.orientation == 8)
        #expect(meta.width == 5152)
        #expect(meta.height == 7728)

        let fuji = try #require(meta.fuji)
        #expect(fuji.filmMode == "Nostalgic Neg")
        #expect(fuji.filmModeRaw == 0x0A00)
        #expect(fuji.developmentDynamicRange == 100)
        #expect(fuji.whiteBalanceMode == "Kelvin")
        #expect(fuji.wbShiftR == 0)
        #expect(fuji.wbShiftB == -2)
        #expect(fuji.shadowTone == -0.5)
        #expect(fuji.highlightTone == -1.0)
        #expect(fuji.colorChromeEffect == "Weak")
        #expect(fuji.colorChromeFxBlue == "Weak")

        let baseline = recipeFromCameraMetadata(meta)
        #expect(baseline.filmSim.profileId == "classic_neg")
        #expect(baseline.color.colorChrome == .weak)
    }

    @Test("Handles big-endian TIFF wrapper and Acros B&W saturation override")
    func testBigEndianTIFFAndAcrosOverride() throws {
        // Construct a minimal synthetic Fujifilm MakerNote payload (little-endian IFD):
        // Header: "FUJIFILM" + offset 12 (0x0000000C)
        // 5 tags:
        //   0x1003 Saturation = 0x501 ("Acros + R Filter") -> overrides FilmMode
        //   0x100A WhiteBalanceFineTune = [+40, -60] -> R=+2, B=-3
        //   0x1040 ShadowTone = -32 -> +2.0
        //   0x1041 HighlightTone = +16 -> -1.0
        //   0x1047 GrainRoughness = 64 ("Strong"), 0x104C GrainSize = 32 ("Large")
        var mn = Data("FUJIFILM".utf8)
        appendUInt32LE(&mn, 12) // IFD starts right at offset 12
        let entryCount: UInt16 = 6
        appendUInt16LE(&mn, entryCount)

        let wbDataOffset = UInt32(12 + 2 + Int(entryCount) * 12 + 4)

        // 0x1003: SHORT, count 1, inline 0x0501 (Acros + R Filter)
        appendIFDEntryLE(&mn, tag: 0x1003, type: 3, count: 1, valueOrOffset: 0x0501)
        // 0x100A: SLONG, count 2, offset -> wbDataOffset
        appendIFDEntryLE(&mn, tag: 0x100A, type: 9, count: 2, valueOrOffset: wbDataOffset)
        // 0x1040: SLONG, count 1, inline -32
        appendIFDEntryLE(&mn, tag: 0x1040, type: 9, count: 1, valueOrOffset: UInt32(bitPattern: Int32(-32)))
        // 0x1041: SLONG, count 1, inline +16
        appendIFDEntryLE(&mn, tag: 0x1041, type: 9, count: 1, valueOrOffset: UInt32(bitPattern: Int32(16)))
        // 0x1047: SLONG, count 1, inline 64 (Strong)
        appendIFDEntryLE(&mn, tag: 0x1047, type: 9, count: 1, valueOrOffset: 64)
        // 0x104C: SHORT, count 1, inline 32 (Large)
        appendIFDEntryLE(&mn, tag: 0x104C, type: 3, count: 1, valueOrOffset: 32)
        appendUInt32LE(&mn, 0) // next IFD = 0

        // WB FineTune payload at wbDataOffset: [+40, -60]
        appendUInt32LE(&mn, UInt32(bitPattern: Int32(40)))
        appendUInt32LE(&mn, UInt32(bitPattern: Int32(-60)))

        // Wrap in a big-endian ("MM") TIFF -> IFD0 (tag 0x8769) -> ExifIFD (tag 0x927C) -> mn
        var tiff = Data([0x4D, 0x4D, 0x00, 0x2A]) // "MM", 42
        appendUInt32BE(&tiff, 8) // IFD0 at offset 8

        let exifIFDOffset: UInt32 = 8 + 2 + 12 + 4 // 26
        // IFD0: 1 entry (0x8769 ExifIFD)
        appendUInt16BE(&tiff, 1)
        appendIFDEntryBE(&tiff, tag: 0x8769, type: 4, count: 1, valueOrOffset: exifIFDOffset)
        appendUInt32BE(&tiff, 0)

        let mnOffset: UInt32 = exifIFDOffset + 2 + 12 + 4 // 44
        // ExifIFD: 1 entry (0x927C MakerNote)
        appendUInt16BE(&tiff, 1)
        appendIFDEntryBE(&tiff, tag: 0x927C, type: 7, count: UInt32(mn.count), valueOrOffset: mnOffset)
        appendUInt32BE(&tiff, 0)
        tiff.append(mn)

        let parsed = try #require(FujiExifReader.parseFujiMakerNotes(fromTIFFData: tiff))
        #expect(parsed.filmMode == "Acros + R Filter")
        #expect(parsed.wbShiftR == 2)
        #expect(parsed.wbShiftB == -3)
        #expect(parsed.shadowTone == 2.0)
        #expect(parsed.highlightTone == -1.0)
        #expect(parsed.grainRoughness == "Strong")
        #expect(parsed.grainSize == "Large")
    }

    @Test("Formats exposure durations into photography shutter speed strings")
    func testExposureTimeFormatting() {
        #expect(FujiExifReader.formatExposureTime(1.0 / 250.0) == "1/250")
        #expect(FujiExifReader.formatExposureTime(0.002222222222222222) == "1/450")
        #expect(FujiExifReader.formatExposureTime(0.01) == "1/100")
        #expect(FujiExifReader.formatExposureTime(0.5) == "1/2")
        #expect(FujiExifReader.formatExposureTime(2.0) == "2")
        #expect(FujiExifReader.formatExposureTime(1.5) == "1.5")
        #expect(FujiExifReader.formatExposureTime(0.0) == nil)
    }

    @Test("Throws fileNotFound for missing photo path")
    func testMissingFileThrows() {
        let missing = projectRootURL().appendingPathComponent("raw/DOES_NOT_EXIST_9999.RAF")
        #expect(throws: FujiExifError.self) {
            _ = try FujiExifReader.readPhotoMetadata(at: missing)
        }
    }
}

// MARK: - CubeLUT & LutRegistry Tests

@Suite("CubeLUT and LutRegistry")
struct CubeLUTAndRegistryTests {
    @Test("Identity LUT preserves colors across all 6 tetrahedra and round-trips through .cube file")
    func testIdentityLUTExactnessAndRoundTrip() throws {
        let lut = try CubeLUT.identity(size: 17, id: "identity", title: "Identity")
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("koma-lut-test-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let cubeFile = tempDir.appendingPathComponent("identity.cube")
        try lut.write(to: cubeFile)

        let loaded = try CubeLUT.parse(contentsOf: cubeFile)
        #expect(loaded.size == 17)
        #expect(loaded.title == "Identity")
        #expect(loaded.id == "identity")
        #expect(loaded.table.count == 17 * 17 * 17)
        #expect(loaded.sourceURL == cubeFile.standardizedFileURL)

        var rng = SeededGenerator(seed: 7)
        for _ in 0..<4096 {
            let color = rng.nextRGB()
            let out = loaded.applyTetrahedral(color, strength: 1.0)
            let diff = simd_abs(color - out)
            #expect(diff.x < 1e-5 && diff.y < 1e-5 && diff.z < 1e-5)
        }
    }

    @Test("Tetrahedral interpolation reproduces any affine RGB transform exactly")
    func testTetrahedralExactOnAffineTransform() throws {
        let size = 9
        let denom = Float(size - 1)
        let row0 = SIMD3<Float>(0.7, 0.2, 0.1)
        let row1 = SIMD3<Float>(0.1, 0.8, 0.1)
        let row2 = SIMD3<Float>(0.05, 0.15, 0.8)

        func applyAffine(_ rgb: SIMD3<Float>) -> SIMD3<Float> {
            SIMD3<Float>(
                simd_dot(row0, rgb),
                simd_dot(row1, rgb),
                simd_dot(row2, rgb)
            )
        }

        // Build R-fastest table matching .cube layout
        var table: [SIMD4<Float>] = []
        table.reserveCapacity(size * size * size)
        for b in 0..<size {
            let bf = Float(b) / denom
            for g in 0..<size {
                let gf = Float(g) / denom
                for r in 0..<size {
                    let rf = Float(r) / denom
                    let mapped = applyAffine(SIMD3<Float>(rf, gf, bf))
                    table.append(SIMD4<Float>(mapped.x, mapped.y, mapped.z, 1.0))
                }
            }
        }

        let lut = try CubeLUT(id: "affine", title: "Affine", size: size, table: table)

        var rng = SeededGenerator(seed: 99)
        for _ in 0..<2048 {
            let color = rng.nextRGB()
            let expected = applyAffine(color)

            let actual = lut.applyTetrahedral(color, strength: 1.0)
            let err1 = simd_abs(actual - expected)
            #expect(err1.x < 1e-5 && err1.y < 1e-5 && err1.z < 1e-5)

            let half = lut.applyTetrahedral(color, strength: 0.5)
            let expectedHalf = 0.5 * color + 0.5 * expected
            let errHalf = simd_abs(half - expectedHalf)
            #expect(errHalf.x < 1e-5 && errHalf.y < 1e-5 && errHalf.z < 1e-5)

            let zero = lut.applyTetrahedral(color, strength: 0.0)
            let errZero = simd_abs(zero - color)
            #expect(errZero.x < 1e-6 && errZero.y < 1e-6 && errZero.z < 1e-6)
        }
    }

    @Test("Parses all 7 starter Fujifilm .cube LUTs in assets/luts/")
    func testParseAllSevenStarterCubeFiles() throws {
        let expectedIDs = [
            "acros",
            "astia",
            "classic_chrome",
            "classic_neg",
            "eterna",
            "provia",
            "velvia",
        ]

        let lutsDir = assetsLutsURL()
        for id in expectedIDs {
            let url = lutsDir.appendingPathComponent("\(id).cube")
            #expect(FileManager.default.fileExists(atPath: url.path))
            let lut = try CubeLUT.parse(contentsOf: url)
            #expect(lut.id == id)
            #expect(lut.size == 33)
            #expect(lut.table.count == 33 * 33 * 33)
            #expect(!lut.title.isEmpty)
            #expect(lut.domainMin == SIMD3<Float>(0, 0, 0))
            #expect(lut.domainMax == SIMD3<Float>(1, 1, 1))
            #expect(lut.table.first?.w == 1.0)
            #expect(lut.table.last?.w == 1.0)
        }
    }

    @Test("LutRegistry discovers all 7 starter profiles and caches loaded LUTs")
    func testLutRegistryDiscoversStarterProfiles() throws {
        let registry = LutRegistry()
        let profiles = registry.listProfiles()
        let ids = Set(profiles.map(\.profileId))

        let expected: Set<String> = [
            "acros",
            "astia",
            "classic_chrome",
            "classic_neg",
            "eterna",
            "provia",
            "velvia",
        ]
        #expect(expected.isSubset(of: ids))
        for profile in profiles where expected.contains(profile.profileId) {
            #expect(profile.size == 33)
            #expect(!profile.name.isEmpty)
        }

        // Verify Acros produces clean monochrome output (R == G == B)
        let acros = try registry.lut(for: "ACROS")
        #expect(acros.id == "acros")
        let samples: [SIMD3<Float>] = [
            SIMD3<Float>(0.8, 0.2, 0.1),
            SIMD3<Float>(0.1, 0.7, 0.3),
            SIMD3<Float>(0.2, 0.3, 0.9),
        ]
        for s in samples {
            let mono = acros.applyTetrahedral(s)
            #expect(abs(mono.x - mono.y) < 1e-5)
            #expect(abs(mono.y - mono.z) < 1e-5)
        }

        // Reload and re-fetch works cleanly
        registry.reload()
        let classicNeg = try registry.lut(for: "classic_neg")
        #expect(classicNeg.size == 33)

        // Unknown profile throws profileNotFound
        #expect(throws: CubeLUTError.self) {
            _ = try registry.lut(for: "nonexistent_film_sim_xyz")
        }
    }

    @Test("LutRegistry custom extra directory overrides builtin profile by ID")
    func testLutRegistryCustomOverride() throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("koma-lut-override-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let customProvia = try CubeLUT.identity(size: 17, id: "provia", title: "Custom Provia Override")
        try customProvia.write(to: tempDir.appendingPathComponent("provia.cube"))

        let registry = LutRegistry(extraDirs: [tempDir])
        let profiles = registry.listProfiles()
        let proviaInfo = try #require(profiles.first(where: { $0.profileId == "provia" }))
        #expect(proviaInfo.source == .custom)
        #expect(proviaInfo.name == "Custom Provia Override")
        #expect(proviaInfo.size == 17)

        let loaded = try registry.lut(for: "provia")
        #expect(loaded.size == 17)
        #expect(loaded.title == "Custom Provia Override")
    }

    @Test("Rejects 1D LUTs, missing size directive, and mismatched entry counts")
    func testCubeLUTValidationErrors() {
        let lut1D = """
        TITLE "Unsupported 1D"
        LUT_1D_SIZE 2
        0.0 0.0 0.0
        1.0 1.0 1.0
        """
        #expect(throws: CubeLUTError.unsupported1DLUT) {
            _ = try CubeLUT.parse(string: lut1D)
        }

        let missingSize = """
        # Comment only
        0.0 0.0 0.0
        """
        #expect(throws: CubeLUTError.missingSizeDirective) {
            _ = try CubeLUT.parse(string: missingSize)
        }

        let badCount = """
        LUT_3D_SIZE 2
        0.0 0.0 0.0
        1.0 1.0 1.0
        """
        #expect(throws: CubeLUTError.invalidEntryCount(expected: 8, actual: 2)) {
            _ = try CubeLUT.parse(string: badCount)
        }
    }
}

// MARK: - Synthetic TIFF Binary Helpers (for Big-Endian & Acros MakerNote Tests)

private func appendUInt16LE(_ data: inout Data, _ v: UInt16) {
    data.append(UInt8(v & 0xFF))
    data.append(UInt8((v >> 8) & 0xFF))
}

private func appendUInt32LE(_ data: inout Data, _ v: UInt32) {
    data.append(UInt8(v & 0xFF))
    data.append(UInt8((v >> 8) & 0xFF))
    data.append(UInt8((v >> 16) & 0xFF))
    data.append(UInt8((v >> 24) & 0xFF))
}

private func appendIFDEntryLE(
    _ data: inout Data,
    tag: UInt16,
    type: UInt16,
    count: UInt32,
    valueOrOffset: UInt32
) {
    appendUInt16LE(&data, tag)
    appendUInt16LE(&data, type)
    appendUInt32LE(&data, count)
    appendUInt32LE(&data, valueOrOffset)
}

private func appendUInt16BE(_ data: inout Data, _ v: UInt16) {
    data.append(UInt8((v >> 8) & 0xFF))
    data.append(UInt8(v & 0xFF))
}

private func appendUInt32BE(_ data: inout Data, _ v: UInt32) {
    data.append(UInt8((v >> 24) & 0xFF))
    data.append(UInt8((v >> 16) & 0xFF))
    data.append(UInt8((v >> 8) & 0xFF))
    data.append(UInt8(v & 0xFF))
}

private func appendIFDEntryBE(
    _ data: inout Data,
    tag: UInt16,
    type: UInt16,
    count: UInt32,
    valueOrOffset: UInt32
) {
    appendUInt16BE(&data, tag)
    appendUInt16BE(&data, type)
    appendUInt32BE(&data, count)
    appendUInt32BE(&data, valueOrOffset)
}
