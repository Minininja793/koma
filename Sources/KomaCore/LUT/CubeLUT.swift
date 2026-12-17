import Foundation
import simd

/// Errors thrown while parsing or looking up 3D `.cube` LUT files.
public enum CubeLUTError: Error, LocalizedError, Sendable, Equatable {
    case fileNotFound(URL)
    case unsupported1DLUT
    case missingSizeDirective
    case invalidSize(Int)
    case invalidEntryCount(expected: Int, actual: Int)
    case malformedLine(Int, String)
    case profileNotFound(String, available: [String])

    public var errorDescription: String? {
        switch self {
        case .fileNotFound(let url):
            return "LUT file not found: \(url.path)"
        case .unsupported1DLUT:
            return "1D .cube LUTs are not supported; expected LUT_3D_SIZE."
        case .missingSizeDirective:
            return "Missing LUT_3D_SIZE directive in .cube LUT."
        case .invalidSize(let size):
            return "Invalid LUT_3D_SIZE \(size); expected an integer >= 2."
        case .invalidEntryCount(let expected, let actual):
            return "Expected \(expected) RGB entries in 3D .cube LUT, found \(actual)."
        case .malformedLine(let lineNumber, let content):
            return "Malformed .cube line \(lineNumber): \(content)"
        case .profileNotFound(let profileId, let available):
            return "Unknown Film Simulation LUT profile '\(profileId)'. Available: \(available.joined(separator: ", "))"
        }
    }
}

/// Input color-space / log transfer curve expected by a 3D `.cube` LUT.
public enum LutInputSpace: String, Codable, Hashable, Sendable, CaseIterable {
    /// Standard display-referred sRGB / Rec.709 creative `.cube` LUT.
    case srgb
    /// Official Fujifilm F-Log (F-Gamut / BT.2020 primaries) → Rec.709 `.cube` LUT.
    case fLog = "f_log"
    /// Official Fujifilm F-Log2 (F-Gamut / BT.2020 primaries) → Rec.709 `.cube` LUT.
    case fLog2 = "f_log2"
    /// Official Fujifilm F-Log2C (F-Gamut C cinema primaries) → Rec.709 `.cube` LUT.
    case fLog2C = "f_log2c"

    /// Human-readable short badge label for studio UI & CLI display.
    public var badgeLabel: String {
        switch self {
        case .srgb: return "sRGB"
        case .fLog: return "F-Log"
        case .fLog2: return "F-Log2"
        case .fLog2C: return "F-Log2C"
        }
    }

    /// GPU uniform integer code matching `GradeUniforms.lutInputSpace` in `KomaCommon.metal`.
    public var gpuCode: UInt32 {
        switch self {
        case .srgb: return 0
        case .fLog: return 1
        case .fLog2: return 2
        case .fLog2C: return 3
        }
    }

    /// Auto-detect input color space from `.cube` filename/id and `TITLE` header.
    public static func detect(filenameOrId: String, title: String = "") -> LutInputSpace {
        let combined = "\(filenameOrId) \(title)"
            .lowercased()
            .replacingOccurrences(of: "-", with: "")
            .replacingOccurrences(of: "_", with: "")
            .replacingOccurrences(of: " ", with: "")

        if combined.contains("flog2c") || combined.contains("fgamutc") {
            return .fLog2C
        }
        if combined.contains("flog2") {
            return .fLog2
        }
        if combined.contains("flog") || combined.contains("fgamut") {
            return .fLog
        }
        return .srgb
    }
}

/// Parsed 3D `.cube` Look-Up Table ready for both Metal 3D texture upload and CPU tetrahedral interpolation.
///
/// The `table` array stores `size * size * size` entries in `.cube` R-fastest order
/// (`index = (b * size + g) * size + r`) with `w = 1.0`, matching Metal's `.type3D`
/// (`rgba32Float`) texel layout (`width = R, height = G, depth = B`).
public struct CubeLUT: Sendable, Equatable {
    public let id: String
    public let title: String
    public let size: Int
    public let domainMin: SIMD3<Float>
    public let domainMax: SIMD3<Float>
    public let table: [SIMD4<Float>]
    public let inputSpace: LutInputSpace
    public let sourceURL: URL?

    public init(
        id: String,
        title: String,
        size: Int,
        domainMin: SIMD3<Float> = SIMD3<Float>(0, 0, 0),
        domainMax: SIMD3<Float> = SIMD3<Float>(1, 1, 1),
        table: [SIMD4<Float>],
        inputSpace: LutInputSpace? = nil,
        sourceURL: URL? = nil
    ) throws {
        guard size >= 2 else {
            throw CubeLUTError.invalidSize(size)
        }
        let expectedCount = size * size * size
        guard table.count == expectedCount else {
            throw CubeLUTError.invalidEntryCount(expected: expectedCount, actual: table.count)
        }
        self.id = id
        self.title = title
        self.size = size
        self.domainMin = domainMin
        self.domainMax = domainMax
        self.table = table
        let stem = sourceURL?.deletingPathExtension().lastPathComponent ?? id
        self.inputSpace = inputSpace ?? LutInputSpace.detect(filenameOrId: "\(id) \(stem)", title: title)
        self.sourceURL = sourceURL
    }

    /// Construct an identity 3D LUT of the given grid size (default 17³).
    public static func identity(
        size: Int = 17,
        id: String = "identity",
        title: String = "Identity",
        inputSpace: LutInputSpace? = nil
    ) throws -> CubeLUT {
        guard size >= 2 else {
            throw CubeLUTError.invalidSize(size)
        }
        let denom = Float(size - 1)
        var table: [SIMD4<Float>] = []
        table.reserveCapacity(size * size * size)
        for b in 0..<size {
            let bf = Float(b) / denom
            for g in 0..<size {
                let gf = Float(g) / denom
                for r in 0..<size {
                    let rf = Float(r) / denom
                    table.append(SIMD4<Float>(rf, gf, bf, 1.0))
                }
            }
        }
        return try CubeLUT(id: id, title: title, size: size, table: table, inputSpace: inputSpace)
    }

    /// Parse a standard Adobe/Resolve `.cube` 3D LUT file from disk.
    public static func parse(contentsOf url: URL, id: String? = nil) throws -> CubeLUT {
        let resolvedURL = url.standardizedFileURL
        guard FileManager.default.fileExists(atPath: resolvedURL.path) else {
            throw CubeLUTError.fileNotFound(resolvedURL)
        }
        let data = try Data(contentsOf: resolvedURL)
        let content = String(decoding: data, as: UTF8.self)
        let stem = resolvedURL.deletingPathExtension().lastPathComponent
        let resolvedId = id ?? stem.lowercased()
        return try parse(
            string: content,
            id: resolvedId,
            defaultTitle: stem,
            sourceURL: resolvedURL
        )
    }

    /// Parse a standard Adobe/Resolve `.cube` 3D LUT from an in-memory string.
    public static func parse(
        string: String,
        id: String = "custom",
        sourceURL: URL? = nil
    ) throws -> CubeLUT {
        try parse(string: string, id: id, defaultTitle: id, sourceURL: sourceURL)
    }

    private static func parse(
        string: String,
        id: String,
        defaultTitle: String,
        sourceURL: URL?
    ) throws -> CubeLUT {
        var title = defaultTitle
        var size: Int?
        var domainMin = SIMD3<Float>(0, 0, 0)
        var domainMax = SIMD3<Float>(1, 1, 1)
        var table: [SIMD4<Float>] = []

        var lineNumber = 0
        for rawLine in string.split(omittingEmptySubsequences: false, whereSeparator: { $0 == "\n" || $0 == "\r" }) {
            lineNumber += 1
            let line = trimASCIIWhitespace(rawLine)
            if line.isEmpty || line.first == "#" {
                continue
            }

            // Directive lines start with an ASCII letter (data lines start with digit, '-', '+', or '.')
            if let first = line.first, first.isASCII, first.isLetter {
                let firstTokenEnd = line.firstIndex(where: isASCIIWhitespace) ?? line.endIndex
                let keyword = line[..<firstTokenEnd].uppercased()
                let remainder = trimASCIIWhitespace(line[firstTokenEnd...])

                switch keyword {
                case "TITLE":
                    if !remainder.isEmpty {
                        title = unquoteTitle(remainder)
                    }
                    continue
                case "LUT_3D_SIZE":
                    guard let parsedSize = Int(firstToken(in: remainder)), parsedSize >= 2 else {
                        throw CubeLUTError.invalidSize(Int(firstToken(in: remainder)) ?? 0)
                    }
                    size = parsedSize
                    table.reserveCapacity(parsedSize * parsedSize * parsedSize)
                    continue
                case "LUT_1D_SIZE":
                    throw CubeLUTError.unsupported1DLUT
                case "DOMAIN_MIN":
                    guard let vec = parseFloatTriple(remainder) else {
                        throw CubeLUTError.malformedLine(lineNumber, String(line))
                    }
                    domainMin = vec
                    continue
                case "DOMAIN_MAX":
                    guard let vec = parseFloatTriple(remainder) else {
                        throw CubeLUTError.malformedLine(lineNumber, String(line))
                    }
                    domainMax = vec
                    continue
                default:
                    // Ignore unrecognized non-numeric metadata keywords (e.g. LUT_3D_INPUT_RANGE)
                    continue
                }
            }

            guard let rgb = parseFloatTriple(line) else {
                throw CubeLUTError.malformedLine(lineNumber, String(line))
            }
            table.append(SIMD4<Float>(rgb.x, rgb.y, rgb.z, 1.0))
        }

        guard let resolvedSize = size else {
            throw CubeLUTError.missingSizeDirective
        }

        return try CubeLUT(
            id: id,
            title: title,
            size: resolvedSize,
            domainMin: domainMin,
            domainMax: domainMax,
            table: table,
            sourceURL: sourceURL
        )
    }

    /// Serialize this 3D LUT in standard `.cube` format (R varies fastest, then G, then B).
    public func toCubeString() -> String {
        var lines: [String] = []
        lines.reserveCapacity(table.count + 6)
        lines.append("TITLE \"\(title)\"")
        lines.append("LUT_3D_SIZE \(size)")
        lines.append(String(format: "DOMAIN_MIN %.6f %.6f %.6f", domainMin.x, domainMin.y, domainMin.z))
        lines.append(String(format: "DOMAIN_MAX %.6f %.6f %.6f", domainMax.x, domainMax.y, domainMax.z))
        lines.append("")
        for entry in table {
            lines.append(String(format: "%.6f %.6f %.6f", entry.x, entry.y, entry.z))
        }
        return lines.joined(separator: "\n") + "\n"
    }

    /// Write this 3D LUT to disk in standard `.cube` format.
    public func write(to url: URL) throws {
        let parent = url.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)
        try toCubeString().write(to: url, atomically: true, encoding: .utf8)
    }

    // MARK: - Exact 6-Tetrahedra CPU Interpolation

    @inline(__always)
    private func lookup(r: Int, g: Int, b: Int) -> SIMD3<Float> {
        let v = table[(b * size + g) * size + r]
        return SIMD3<Float>(v.x, v.y, v.z)
    }

    /// Sample this 3D LUT at a single RGB color using exact 6-tetrahedra interpolation
    /// matching the Python reference (`lut.py`) and Metal shader parity.
    public func sampleTetrahedral(_ rgb: SIMD3<Float>) -> SIMD3<Float> {
        let denom = simd_max(domainMax - domainMin, SIMD3<Float>(repeating: 1e-7))
        let norm = simd_clamp(
            (rgb - domainMin) / denom,
            SIMD3<Float>(repeating: 0.0),
            SIMD3<Float>(repeating: 1.0)
        )

        let maxIdx = size - 1
        let coords = norm * Float(maxIdx)

        let r0 = min(max(Int(floor(coords.x)), 0), maxIdx)
        let g0 = min(max(Int(floor(coords.y)), 0), maxIdx)
        let b0 = min(max(Int(floor(coords.z)), 0), maxIdx)

        let r1 = min(r0 + 1, maxIdx)
        let g1 = min(g0 + 1, maxIdx)
        let b1 = min(b0 + 1, maxIdx)

        let fr = coords.x - Float(r0)
        let fg = coords.y - Float(g0)
        let fb = coords.z - Float(b0)

        let c000 = lookup(r: r0, g: g0, b: b0)
        let c111 = lookup(r: r1, g: g1, b: b1)

        // Partition the unit cube into 6 mutually exclusive tetrahedra
        if fr >= fg && fg >= fb {
            let c100 = lookup(r: r1, g: g0, b: b0)
            let c110 = lookup(r: r1, g: g1, b: b0)
            return c000
                + (c100 - c000) * fr
                + (c110 - c100) * fg
                + (c111 - c110) * fb
        } else if fr >= fb && fb > fg {
            let c100 = lookup(r: r1, g: g0, b: b0)
            let c101 = lookup(r: r1, g: g0, b: b1)
            return c000
                + (c100 - c000) * fr
                + (c111 - c101) * fg
                + (c101 - c100) * fb
        } else if fb > fr && fr >= fg {
            let c001 = lookup(r: r0, g: g0, b: b1)
            let c101 = lookup(r: r1, g: g0, b: b1)
            return c000
                + (c101 - c001) * fr
                + (c111 - c101) * fg
                + (c001 - c000) * fb
        } else if fg > fr && fr >= fb {
            let c010 = lookup(r: r0, g: g1, b: b0)
            let c110 = lookup(r: r1, g: g1, b: b0)
            return c000
                + (c110 - c010) * fr
                + (c010 - c000) * fg
                + (c111 - c110) * fb
        } else if fg >= fb && fb > fr {
            let c010 = lookup(r: r0, g: g1, b: b0)
            let c011 = lookup(r: r0, g: g1, b: b1)
            return c000
                + (c111 - c011) * fr
                + (c010 - c000) * fg
                + (c011 - c010) * fb
        } else {
            let c001 = lookup(r: r0, g: g0, b: b1)
            let c011 = lookup(r: r0, g: g1, b: b1)
            return c000
                + (c111 - c011) * fr
                + (c011 - c001) * fg
                + (c001 - c000) * fb
        }
    }

    /// Apply this 3D LUT via tetrahedral interpolation with linear strength blending (`0.0...1.0`).
    public func applyTetrahedral(_ rgb: SIMD3<Float>, strength: Float = 1.0) -> SIMD3<Float> {
        if strength <= 0.0 {
            return rgb
        }
        let graded = sampleTetrahedral(rgb)
        if strength >= 1.0 {
            return graded
        }
        let alpha = min(max(strength, 0.0), 1.0)
        return rgb * (1.0 - alpha) + graded * alpha
    }

    // MARK: - Fast ASCII Parsing Helpers

    @inline(__always)
    private static func isASCIIWhitespace(_ ch: Character) -> Bool {
        ch == " " || ch == "\t"
    }

    @inline(__always)
    private static func trimASCIIWhitespace(_ s: Substring) -> Substring {
        var start = s.startIndex
        var end = s.endIndex
        while start < end && isASCIIWhitespace(s[start]) {
            start = s.index(after: start)
        }
        while end > start {
            let prev = s.index(before: end)
            if isASCIIWhitespace(s[prev]) {
                end = prev
            } else {
                break
            }
        }
        return s[start..<end]
    }

    @inline(__always)
    private static func firstToken(in s: Substring) -> Substring {
        let trimmed = trimASCIIWhitespace(s)
        let end = trimmed.firstIndex(where: isASCIIWhitespace) ?? trimmed.endIndex
        return trimmed[..<end]
    }

    private static func unquoteTitle(_ s: Substring) -> String {
        var text = trimASCIIWhitespace(s)
        if text.count >= 2 {
            let first = text.first
            let last = text.last
            if (first == "\"" && last == "\"") || (first == "'" && last == "'") {
                text = text.dropFirst().dropLast()
            }
        }
        return String(text)
    }

    @inline(__always)
    private static func parseFloatTriple(_ line: Substring) -> SIMD3<Float>? {
        var idx = line.startIndex
        let end = line.endIndex

        func nextFloat() -> Float? {
            while idx < end && isASCIIWhitespace(line[idx]) {
                idx = line.index(after: idx)
            }
            guard idx < end else { return nil }
            let tokenStart = idx
            while idx < end && !isASCIIWhitespace(line[idx]) {
                idx = line.index(after: idx)
            }
            return Float(line[tokenStart..<idx])
        }

        guard let r = nextFloat(), let g = nextFloat(), let b = nextFloat() else {
            return nil
        }
        return SIMD3<Float>(r, g, b)
    }
}
