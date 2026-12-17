import CryptoKit
import Foundation
import KomaCore
import KomaMetal
import Metal
import simd
import Testing

// MARK: - Workspace & Path Helpers

func projectRootURL() -> URL {
    // Tests/KomaMetalTests/TestHelpers.swift -> repo root
    URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent()
        .deletingLastPathComponent()
        .deletingLastPathComponent()
}

func rawDirectoryURL() -> URL {
    projectRootURL().appendingPathComponent("raw", isDirectory: true)
}

func rawFileURL(_ filename: String) -> URL {
    rawDirectoryURL().appendingPathComponent(filename, isDirectory: false)
}

func hasRawSample(_ filename: String) -> Bool {
    FileManager.default.fileExists(atPath: rawFileURL(filename).path)
}

func assetsLutsURL() -> URL {
    projectRootURL().appendingPathComponent("assets/luts", isDirectory: true)
}

/// Create a fresh temporary directory under `FileManager.default.temporaryDirectory`,
/// run `body`, and always clean up afterward.
func withTempDirectory<T>(_ prefix: String = "koma-metal-test", _ body: (URL) throws -> T) throws -> T {
    let dir = FileManager.default.temporaryDirectory
        .appendingPathComponent("\(prefix)-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    defer {
        try? FileManager.default.removeItem(at: dir)
    }
    return try body(dir)
}

// MARK: - SHA-256 Checksum Utilities

func sha256Hex(of fileURL: URL) throws -> String {
    let handle = try FileHandle(forReadingFrom: fileURL)
    defer { try? handle.close() }
    var hasher = SHA256()
    while true {
        let chunk = try handle.read(upToCount: 1024 * 1024) ?? Data()
        if chunk.isEmpty { break }
        hasher.update(data: chunk)
    }
    return hasher.finalize().map { String(format: "%02x", $0) }.joined()
}

/// Snapshot SHA-256 hashes of every regular file under `raw/` (including hidden `raw/.koma/*`).
func snapshotRawDirectoryHashes() throws -> [String: String] {
    let root = rawDirectoryURL().standardizedFileURL.resolvingSymlinksInPath()
    let fm = FileManager.default
    guard let enumerator = fm.enumerator(
        at: root,
        includingPropertiesForKeys: [.isRegularFileKey],
        options: []
    ) else {
        throw KomaMetalError.decodingFailed("Unable to enumerate \(root.path)")
    }

    var hashes: [String: String] = [:]
    let rootPrefix = root.path.hasSuffix("/") ? root.path : root.path + "/"
    for case let itemURL as URL in enumerator {
        let resolved = itemURL.standardizedFileURL.resolvingSymlinksInPath()
        let values = try resolved.resourceValues(forKeys: [.isRegularFileKey])
        guard values.isRegularFile == true else { continue }
        let relativePath: String
        if resolved.path.hasPrefix(rootPrefix) {
            relativePath = String(resolved.path.dropFirst(rootPrefix.count))
        } else {
            relativePath = resolved.lastPathComponent
        }
        hashes[relativePath] = try sha256Hex(of: resolved)
    }
    return hashes
}

// MARK: - Shared Engine Factory & Self-Contained Temp LUT Fixtures

private enum TestLutFixtureStore {
    static let directory: URL = {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("koma-metal-test-luts-\(ProcessInfo.processInfo.processIdentifier)", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)

        // 1. Deterministic non-linear sRGB test LUT ("classic_neg", 33³) for tetrahedral parity tests
        let size = 33
        let denom = Float(size - 1)
        var cnTable: [SIMD4<Float>] = []
        var acrosTable: [SIMD4<Float>] = []
        cnTable.reserveCapacity(size * size * size)
        acrosTable.reserveCapacity(size * size * size)
        for b in 0..<size {
            let bf = Float(b) / denom
            for g in 0..<size {
                let gf = Float(g) / denom
                for r in 0..<size {
                    let rf = Float(r) / denom
                    // Smooth non-linear S-curve + warm highlight / cool shadow split
                    let nr = min(max(rf + 0.06 * sin(rf * Float.pi) - 0.03 * bf * (1.0 - rf), 0.0), 1.0)
                    let ng = min(max(gf + 0.03 * sin(gf * Float.pi) - 0.02 * rf * (1.0 - gf), 0.0), 1.0)
                    let nb = min(max(bf - 0.04 * sin(bf * Float.pi) + 0.04 * (1.0 - bf) * bf, 0.0), 1.0)
                    cnTable.append(SIMD4<Float>(nr, ng, nb, 1.0))

                    let luma = min(max(0.2126 * rf + 0.7152 * gf + 0.0722 * bf, 0.0), 1.0)
                    acrosTable.append(SIMD4<Float>(luma, luma, luma, 1.0))
                }
            }
        }
        if let cn = try? CubeLUT(id: "classic_neg", title: "Test Classic Neg", size: size, table: cnTable, inputSpace: .srgb) {
            try? cn.write(to: dir.appendingPathComponent("classic_neg.cube"))
        }
        if let ac = try? CubeLUT(id: "acros", title: "Test Acros", size: size, table: acrosTable, inputSpace: .srgb) {
            try? ac.write(to: dir.appendingPathComponent("acros.cube"))
        }

        // 2. Identity F-Log, F-Log2, and F-Log2C test LUTs for Stage 3 Fujifilm official curve verification
        if let flog = try? CubeLUT.identity(size: 17, id: "flog_identity", title: "FLog_FGamut_Identity", inputSpace: .fLog) {
            try? flog.write(to: dir.appendingPathComponent("FLog_FGamut_Identity.cube"))
        }
        if let flog2 = try? CubeLUT.identity(size: 17, id: "flog2_identity", title: "FLog2_FGamut_Identity", inputSpace: .fLog2) {
            try? flog2.write(to: dir.appendingPathComponent("FLog2_FGamut_Identity.cube"))
        }
        if let flog2c = try? CubeLUT.identity(size: 17, id: "flog2c_identity", title: "FLog2C_FGamutC_Identity", inputSpace: .fLog2C) {
            try? flog2c.write(to: dir.appendingPathComponent("FLog2C_FGamutC_Identity.cube"))
        }

        return dir
    }()
}

func testLutsDirectoryURL() -> URL {
    TestLutFixtureStore.directory
}

func makeTestEngine() throws -> MetalRenderEngine {
    let registry = LutRegistry(extraDirs: [testLutsDirectoryURL()], includeDefaultSearchPaths: false)
    return try MetalRenderEngine(lutRegistry: registry)
}

// MARK: - Independent CPU Reference Math (python-prototype oracle)

enum ReferenceMath {
    static let p3LumaWeights = SIMD3<Double>(0.2289745640697488, 0.6917385218365064, 0.079286914093745)

    /// Exact D65 Linear Display P3 -> Linear sRGB 3x3 matrix (matching `python-prototype/color_space.py`).
    static let p3ToSRGB: simd_double3x3 = {
        let srgbToXYZ = rgbToXYZ(rx: 0.64, ry: 0.33, gx: 0.30, gy: 0.60, bx: 0.15, by: 0.06)
        let p3ToXYZ = rgbToXYZ(rx: 0.68, ry: 0.32, gx: 0.265, gy: 0.69, bx: 0.15, by: 0.06)
        return srgbToXYZ.inverse * p3ToXYZ
    }()

    /// Exact D65 Linear sRGB -> Linear Display P3 3x3 matrix.
    static let srgbToP3: simd_double3x3 = p3ToSRGB.inverse

    private static func rgbToXYZ(
        rx: Double, ry: Double,
        gx: Double, gy: Double,
        bx: Double, by: Double,
        wx: Double = 0.3127, wy: Double = 0.3290
    ) -> simd_double3x3 {
        let col0 = SIMD3<Double>(rx / ry, 1.0, (1.0 - rx - ry) / ry)
        let col1 = SIMD3<Double>(gx / gy, 1.0, (1.0 - gx - gy) / gy)
        let col2 = SIMD3<Double>(bx / by, 1.0, (1.0 - bx - by) / by)
        let primaries = simd_double3x3(columns: (col0, col1, col2))
        let whiteXYZ = SIMD3<Double>(wx / wy, 1.0, (1.0 - wx - wy) / wy)
        let scales = primaries.inverse * whiteXYZ
        return simd_double3x3(columns: (col0 * scales.x, col1 * scales.y, col2 * scales.z))
    }

    static func linearP3ToLinearSRGB(_ rgb: SIMD3<Double>) -> SIMD3<Double> {
        p3ToSRGB * rgb
    }

    static func linearSRGBToLinearP3(_ rgb: SIMD3<Double>) -> SIMD3<Double> {
        srgbToP3 * rgb
    }

    static func lumaP3(_ rgb: SIMD3<Double>) -> Double {
        rgb.x * 0.22897 + rgb.y * 0.69174 + rgb.z * 0.07929
    }

    static func linearToSRGB(_ x: Double) -> Double {
        let ax = abs(x)
        let enc = ax <= 0.0031308 ? (ax * 12.92) : (1.055 * pow(max(ax, 1e-12), 1.0 / 2.4) - 0.055)
        return x < 0 ? -enc : enc
    }

    static func linearToSRGB(_ v: SIMD3<Double>) -> SIMD3<Double> {
        SIMD3<Double>(linearToSRGB(v.x), linearToSRGB(v.y), linearToSRGB(v.z))
    }

    static func srgbToLinear(_ x: Double) -> Double {
        let ax = abs(x)
        let lin = ax <= 0.04045 ? (ax / 12.92) : pow((ax + 0.055) / 1.055, 2.4)
        return x < 0 ? -lin : lin
    }

    static func srgbToLinear(_ v: SIMD3<Double>) -> SIMD3<Double> {
        SIMD3<Double>(srgbToLinear(v.x), srgbToLinear(v.y), srgbToLinear(v.z))
    }

    static func softHighlightRolloff(_ v: Double, knee: Double = 0.88) -> Double {
        let x = max(v, 0.0)
        guard x > knee else { return x }
        let headroom = 1.0 - knee
        let over = x - knee
        return knee + headroom * (over / (over + headroom))
    }

    static func whiteBalanceGains(_ wb: WhiteBalanceSettings) -> SIMD3<Double> {
        if abs(wb.tempShift) < 1e-6 && abs(wb.tint) < 1e-6 && wb.fujiWbR == 0 && wb.fujiWbB == 0 {
            return SIMD3<Double>(1, 1, 1)
        }
        let tempNorm = wb.tempShift / 4000.0
        let tintNorm = wb.tint / 100.0
        let fujiR = Double(wb.fujiWbR) * 0.022
        let fujiB = Double(wb.fujiWbB) * 0.022

        let gainR = exp(tempNorm * 0.42 + tintNorm * 0.12 + fujiR - fujiB * 0.35)
        let gainG = exp(-tintNorm * 0.24 - fujiR * 0.18 - fujiB * 0.12)
        let gainB = exp(-tempNorm * 0.48 + tintNorm * 0.12 + fujiB - fujiR * 0.35)

        let lumaScale = 0.22897 * gainR + 0.69174 * gainG + 0.07929 * gainB
        return SIMD3<Double>(gainR / lumaScale, gainG / lumaScale, gainB / lumaScale)
    }

    /// Independent CPU 6-tetrahedra 3D LUT interpolation matching `python-prototype/src/koma/engine/lut.py`.
    static func tetrahedralSample(lut: CubeLUT, rgb: SIMD3<Double>) -> SIMD3<Double> {
        let dMin = SIMD3<Double>(Double(lut.domainMin.x), Double(lut.domainMin.y), Double(lut.domainMin.z))
        let dMax = SIMD3<Double>(Double(lut.domainMax.x), Double(lut.domainMax.y), Double(lut.domainMax.z))
        let denom = SIMD3<Double>(
            max(dMax.x - dMin.x, 1e-7),
            max(dMax.y - dMin.y, 1e-7),
            max(dMax.z - dMin.z, 1e-7)
        )
        let norm = SIMD3<Double>(
            min(max((rgb.x - dMin.x) / denom.x, 0.0), 1.0),
            min(max((rgb.y - dMin.y) / denom.y, 0.0), 1.0),
            min(max((rgb.z - dMin.z) / denom.z, 0.0), 1.0)
        )

        let size = lut.size
        let maxIdx = size - 1
        let cx = norm.x * Double(maxIdx)
        let cy = norm.y * Double(maxIdx)
        let cz = norm.z * Double(maxIdx)

        let r0 = min(max(Int(floor(cx)), 0), maxIdx)
        let g0 = min(max(Int(floor(cy)), 0), maxIdx)
        let b0 = min(max(Int(floor(cz)), 0), maxIdx)
        let r1 = min(r0 + 1, maxIdx)
        let g1 = min(g0 + 1, maxIdx)
        let b1 = min(b0 + 1, maxIdx)

        let fr = cx - Double(r0)
        let fg = cy - Double(g0)
        let fb = cz - Double(b0)

        func at(_ r: Int, _ g: Int, _ b: Int) -> SIMD3<Double> {
            let v = lut.table[(b * size + g) * size + r]
            return SIMD3<Double>(Double(v.x), Double(v.y), Double(v.z))
        }

        let c000 = at(r0, g0, b0)
        let c111 = at(r1, g1, b1)

        if fr >= fg && fg >= fb {
            let c100 = at(r1, g0, b0)
            let c110 = at(r1, g1, b0)
            return c000 + (c100 - c000) * fr + (c110 - c100) * fg + (c111 - c110) * fb
        } else if fr >= fb && fb > fg {
            let c100 = at(r1, g0, b0)
            let c101 = at(r1, g0, b1)
            return c000 + (c100 - c000) * fr + (c111 - c101) * fg + (c101 - c100) * fb
        } else if fb > fr && fr >= fg {
            let c001 = at(r0, g0, b1)
            let c101 = at(r1, g0, b1)
            return c000 + (c101 - c001) * fr + (c111 - c101) * fg + (c001 - c000) * fb
        } else if fg > fr && fr >= fb {
            let c010 = at(r0, g1, b0)
            let c110 = at(r1, g1, b0)
            return c000 + (c110 - c010) * fr + (c010 - c000) * fg + (c111 - c110) * fb
        } else if fg >= fb && fb > fr {
            let c010 = at(r0, g1, b0)
            let c011 = at(r0, g1, b1)
            return c000 + (c111 - c011) * fr + (c010 - c000) * fg + (c011 - c010) * fb
        } else {
            let c001 = at(r0, g0, b1)
            let c011 = at(r0, g1, b1)
            return c000 + (c111 - c011) * fr + (c011 - c001) * fg + (c001 - c000) * fb
        }
    }

    /// Reference Stage 3 Film Sim LUT application in Linear Display P3 (matching `cpu_backend.py`).
    static func applyFilmSimStage(
        linearP3: SIMD3<Double>,
        lut: CubeLUT,
        strength: Double
    ) -> SIMD3<Double> {
        let linSRGB = linearP3ToLinearSRGB(linearP3)
        let excess = SIMD3<Double>(max(linSRGB.x - 1.0, 0.0), max(linSRGB.y - 1.0, 0.0), max(linSRGB.z - 1.0, 0.0))
        let baseLin = SIMD3<Double>(
            min(max(linSRGB.x, 0.0), 1.0),
            min(max(linSRGB.y, 0.0), 1.0),
            min(max(linSRGB.z, 0.0), 1.0)
        )
        let encSRGB = linearToSRGB(baseLin)
        let sampled = tetrahedralSample(lut: lut, rgb: encSRGB)
        let alpha = min(max(strength, 0.0), 1.0)
        let gradedEnc = encSRGB * (1.0 - alpha) + sampled * alpha
        let clampedEnc = SIMD3<Double>(
            min(max(gradedEnc.x, 0.0), 1.0),
            min(max(gradedEnc.y, 0.0), 1.0),
            min(max(gradedEnc.z, 0.0), 1.0)
        )
        let gradedLinSRGB = srgbToLinear(clampedEnc) + excess
        let outP3 = linearSRGBToLinearP3(gradedLinSRGB)
        return SIMD3<Double>(max(outP3.x, 0.0), max(outP3.y, 0.0), max(outP3.z, 0.0))
    }

    /// Largest axis-aligned inscribed rectangle after rotating WxH by `angleRad` (`cpu_backend.py`).
    static func largestRotatedRect(width w: Int, height h: Int, angleRad: Double) -> (Int, Int) {
        let sinA = abs(sin(angleRad))
        let cosA = abs(cos(angleRad))
        if sinA < 1e-6 {
            return (w, h)
        }
        let widthIsLonger = w >= h
        let sideLong = Double(widthIsLonger ? w : h)
        let sideShort = Double(widthIsLonger ? h : w)
        let wr: Double
        let hr: Double
        if sideShort <= 2.0 * sinA * cosA * sideLong || abs(sinA - cosA) < 1e-6 {
            let x = 0.5 * sideShort
            if widthIsLonger {
                wr = x / sinA
                hr = x / cosA
            } else {
                wr = x / cosA
                hr = x / sinA
            }
        } else {
            let cos2a = cosA * cosA - sinA * sinA
            wr = (Double(w) * cosA - Double(h) * sinA) / cos2a
            hr = (Double(h) * cosA - Double(w) * sinA) / cos2a
        }
        return (max(1, Int(floor(wr))), max(1, Int(floor(hr))))
    }
}

// MARK: - Synthetic Texture Builders & Pixel Readers

func makeFlatRGBA32(width: Int, height: Int, r: Float, g: Float, b: Float, a: Float = 1.0) -> [Float] {
    var data = [Float](repeating: 0, count: width * height * 4)
    for i in 0..<(width * height) {
        let base = i * 4
        data[base] = r
        data[base + 1] = g
        data[base + 2] = b
        data[base + 3] = a
    }
    return data
}

/// Build a Linear Display P3 synthetic test chart:
/// - Top half: horizontal luminance ramp from 0.02 to 0.75
/// - Bottom half: 3 vivid color patches (Red, Green, Blue)
func makeSyntheticChartRGBA32(width: Int = 192, height: Int = 128) -> [Float] {
    var data = [Float](repeating: 0, count: width * height * 4)
    let halfH = height / 2
    let thirdW = width / 3
    for y in 0..<height {
        for x in 0..<width {
            let base = (y * width + x) * 4
            if y < halfH {
                let t = width > 1 ? Float(x) / Float(width - 1) : 0
                let v: Float = 0.02 + t * (0.75 - 0.02)
                data[base] = v
                data[base + 1] = v
                data[base + 2] = v
                data[base + 3] = 1.0
            } else if x < thirdW {
                data[base] = 0.55
                data[base + 1] = 0.04
                data[base + 2] = 0.04
                data[base + 3] = 1.0
            } else if x < 2 * thirdW {
                data[base] = 0.04
                data[base + 1] = 0.45
                data[base + 2] = 0.06
                data[base + 3] = 1.0
            } else {
                data[base] = 0.04
                data[base + 1] = 0.08
                data[base + 2] = 0.55
                data[base + 3] = 1.0
            }
        }
    }
    return data
}

func pixelRGBFloat(_ data: [Float], width: Int, x: Int, y: Int) -> SIMD3<Float> {
    let base = (y * width + x) * 4
    return SIMD3<Float>(data[base], data[base + 1], data[base + 2])
}

func regionMeanRGBA8(_ bytes: [UInt8], width: Int, xRange: Range<Int>, yRange: Range<Int>) -> SIMD3<Double> {
    var r = 0.0
    var g = 0.0
    var b = 0.0
    var count = 0
    for y in yRange {
        for x in xRange {
            let base = (y * width + x) * 4
            r += Double(bytes[base])
            g += Double(bytes[base + 1])
            b += Double(bytes[base + 2])
            count += 1
        }
    }
    let denom = Double(max(count, 1))
    return SIMD3<Double>(r / denom, g / denom, b / denom)
}

func regionMeanFloat(_ floats: [Float], width: Int, xRange: Range<Int>, yRange: Range<Int>) -> SIMD3<Double> {
    var r = 0.0
    var g = 0.0
    var b = 0.0
    var count = 0
    for y in yRange {
        for x in xRange {
            let base = (y * width + x) * 4
            r += Double(floats[base])
            g += Double(floats[base + 1])
            b += Double(floats[base + 2])
            count += 1
        }
    }
    let denom = Double(max(count, 1))
    return SIMD3<Double>(r / denom, g / denom, b / denom)
}

func readTextureFloat32(_ texture: MTLTexture) throws -> [Float] {
    let rendered = RenderedImage(
        texture: texture,
        colorSpace: .edr,
        pixelFormat: .rgba16Float,
        histogram: nil
    )
    return try rendered.readRGBAFloat32()
}
