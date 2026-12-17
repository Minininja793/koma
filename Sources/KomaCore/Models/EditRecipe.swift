import CryptoKit
import Foundation

// MARK: - Decoding Mode (Strict Input Validation vs. Forward-Compatible Persistence)

public enum KomaDecodingMode: Sendable, Equatable {
    /// Reject unknown JSON keys (default; protects untrusted agent inputs such as MCP `recipe` / `recipe_patch`).
    case strict
    /// Ignore unknown JSON keys (forward-compatible reads of on-disk `.koma/*.json`, `folder.json`, and presets).
    case tolerant
}

public extension CodingUserInfoKey {
    /// Controls whether `KomaCore` `Codable` initializers reject unknown JSON keys (default `.strict`)
    /// or ignore unknown future keys for forward-compatible persistence reads (`.tolerant`).
    static let komaDecodingMode = CodingUserInfoKey(rawValue: "com.koma.decodingMode")!
}

public extension JSONDecoder {
    /// Returns a `JSONDecoder` configured for forward-compatible persistence reads:
    /// ignores unknown future keys while still enforcing all value bounds and invariants on known fields.
    static func komaTolerant() -> JSONDecoder {
        let decoder = JSONDecoder()
        decoder.userInfo[.komaDecodingMode] = KomaDecodingMode.tolerant
        return decoder
    }
}

func isTolerantDecoding(_ decoder: Decoder) -> Bool {
    (decoder.userInfo[.komaDecodingMode] as? KomaDecodingMode) == .tolerant
}

// MARK: - Validation Errors & Internal Decoding Helpers

public enum KomaValidationError: Error, Equatable, Sendable, LocalizedError {
    case unknownKeys(type: String, keys: [String])
    case outOfRange(field: String, value: String, expected: String)
    case invalidCurve(field: String, reason: String)
    case invalidCrop(reason: String)
    case invalidHSLBand(band: String)
    case invalidValue(field: String, reason: String)

    public var errorDescription: String? {
        switch self {
        case .unknownKeys(let type, let keys):
            return "Unknown key(s) for \(type): \(keys.joined(separator: ", "))"
        case .outOfRange(let field, let value, let expected):
            return "Field '\(field)' value \(value) is out of range (expected \(expected))."
        case .invalidCurve(let field, let reason):
            return "Invalid tone curve '\(field)': \(reason)"
        case .invalidCrop(let reason):
            return "Invalid crop rectangle: \(reason)"
        case .invalidHSLBand(let band):
            let valid = HSLBand.allCases.map(\.rawValue).joined(separator: ", ")
            return "Unknown HSL band '\(band)'; expected one of: \(valid)."
        case .invalidValue(let field, let reason):
            return "Invalid value for '\(field)': \(reason)"
        }
    }
}

struct AnyCodingKey: CodingKey, Hashable {
    var stringValue: String
    var intValue: Int?

    init?(stringValue: String) {
        self.stringValue = stringValue
        self.intValue = nil
    }

    init?(intValue: Int) {
        self.stringValue = String(intValue)
        self.intValue = intValue
    }
}

func validateNoUnknownKeys(
    in decoder: Decoder,
    allowed: Set<String>,
    typeName: String
) throws {
    if isTolerantDecoding(decoder) {
        return
    }
    let rawContainer = try decoder.container(keyedBy: AnyCodingKey.self)
    let unknown = rawContainer.allKeys
        .map(\.stringValue)
        .filter { !allowed.contains($0) }
        .sorted()
    if !unknown.isEmpty {
        throw KomaValidationError.unknownKeys(type: typeName, keys: unknown)
    }
}

func decodeOrDefault<T: Decodable, K: CodingKey>(
    _ type: T.Type,
    forKey key: K,
    in container: KeyedDecodingContainer<K>,
    default defaultValue: @autoclosure () -> T
) throws -> T {
    if container.contains(key) {
        return try container.decode(T.self, forKey: key)
    }
    return defaultValue()
}

func validateRange(
    _ value: Double,
    field: String,
    min: Double,
    max: Double
) throws {
    guard value.isFinite, value >= min, value <= max else {
        throw KomaValidationError.outOfRange(
            field: field,
            value: String(value),
            expected: "[\(min), \(max)]"
        )
    }
}

func validateRange(
    _ value: Int,
    field: String,
    min: Int,
    max: Int
) throws {
    guard value >= min, value <= max else {
        throw KomaValidationError.outOfRange(
            field: field,
            value: String(value),
            expected: "[\(min), \(max)]"
        )
    }
}

// MARK: - Enums & Value Types

public enum HSLBand: String, CaseIterable, Codable, Hashable, Sendable {
    case red
    case orange
    case yellow
    case green
    case aqua
    case blue
    case purple
    case magenta
}

public enum ColorChromeLevel: String, CaseIterable, Codable, Hashable, Sendable {
    case off
    case weak
    case strong
}

public enum GrainSize: String, CaseIterable, Codable, Hashable, Sendable {
    case fine
    case coarse
}

/// A single control point `(x, y)` on a tone curve, encoded as a 2-element JSON array `[x, y]`.
public struct CurvePoint: Codable, Equatable, Hashable, Sendable {
    public var x: Double
    public var y: Double

    public init(x: Double, y: Double) {
        self.x = x
        self.y = y
    }

    public init(from decoder: Decoder) throws {
        var container = try decoder.unkeyedContainer()
        guard !container.isAtEnd else {
            throw KomaValidationError.invalidCurve(
                field: "point",
                reason: "Curve point must be a 2-element array [x, y]."
            )
        }
        let x = try container.decode(Double.self)
        guard !container.isAtEnd else {
            throw KomaValidationError.invalidCurve(
                field: "point",
                reason: "Curve point must be a 2-element array [x, y]."
            )
        }
        let y = try container.decode(Double.self)
        guard container.isAtEnd else {
            throw KomaValidationError.invalidCurve(
                field: "point",
                reason: "Curve point must contain exactly 2 elements [x, y]."
            )
        }
        self.x = x
        self.y = y
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.unkeyedContainer()
        try container.encode(x)
        try container.encode(y)
    }
}

/// Normalized crop rectangle `(x, y, width, height)` in `[0, 1]`, encoded as a 4-element JSON array.
public struct CropRect: Codable, Equatable, Hashable, Sendable {
    public static let full = CropRect(x: 0.0, y: 0.0, width: 1.0, height: 1.0)

    public var x: Double
    public var y: Double
    public var width: Double
    public var height: Double

    public init(x: Double = 0.0, y: Double = 0.0, width: Double = 1.0, height: Double = 1.0) {
        self.x = x
        self.y = y
        self.width = width
        self.height = height
    }

    public init(from decoder: Decoder) throws {
        var container = try decoder.unkeyedContainer()
        var values: [Double] = []
        values.reserveCapacity(4)
        while !container.isAtEnd {
            values.append(try container.decode(Double.self))
            if values.count > 4 {
                throw KomaValidationError.invalidCrop(
                    reason: "Crop rectangle must contain exactly 4 elements [x, y, width, height]."
                )
            }
        }
        guard values.count == 4 else {
            throw KomaValidationError.invalidCrop(
                reason: "Crop rectangle must contain exactly 4 elements [x, y, width, height]."
            )
        }
        self.x = values[0]
        self.y = values[1]
        self.width = values[2]
        self.height = values[3]
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.unkeyedContainer()
        try container.encode(x)
        try container.encode(y)
        try container.encode(width)
        try container.encode(height)
    }

    public func validate() throws {
        guard x.isFinite, y.isFinite, width.isFinite, height.isFinite else {
            throw KomaValidationError.invalidCrop(
                reason: "Crop coordinates must be finite numbers."
            )
        }
        guard x >= 0.0, x < 1.0, y >= 0.0, y < 1.0 else {
            throw KomaValidationError.invalidCrop(
                reason: "Crop origin (\(x), \(y)) must be in [0.0, 1.0)."
            )
        }
        guard width > 0.0, width <= 1.0, height > 0.0, height <= 1.0 else {
            throw KomaValidationError.invalidCrop(
                reason: "Crop size (\(width), \(height)) must be in (0.0, 1.0]."
            )
        }
        guard x + width <= 1.0 + 1e-6, y + height <= 1.0 + 1e-6 else {
            throw KomaValidationError.invalidCrop(
                reason: "Crop rectangle (\(x), \(y), \(width), \(height)) exceeds normalized bounds [0, 1]."
            )
        }
    }
}

// MARK: - Recipe Section Structs

public struct FilmSimSettings: Codable, Equatable, Hashable, Sendable {
    public var profileId: String?
    public var strength: Double

    enum CodingKeys: String, CodingKey, CaseIterable {
        case profileId = "profile_id"
        case strength
    }

    private static let allowedKeys = Set(CodingKeys.allCases.map(\.rawValue))

    public init(profileId: String? = nil, strength: Double = 1.0) {
        self.profileId = profileId
        self.strength = strength
    }

    public init(from decoder: Decoder) throws {
        try validateNoUnknownKeys(in: decoder, allowed: Self.allowedKeys, typeName: "FilmSimSettings")
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.profileId = try container.decodeIfPresent(String.self, forKey: .profileId)
        self.strength = try decodeOrDefault(Double.self, forKey: .strength, in: container, default: 1.0)
        try validate()
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(profileId, forKey: .profileId)
        try container.encode(strength, forKey: .strength)
    }

    public func validate() throws {
        try validateRange(strength, field: "film_sim.strength", min: 0.0, max: 1.0)
    }
}

public struct WhiteBalanceSettings: Codable, Equatable, Hashable, Sendable {
    public var tempShift: Double
    public var tint: Double
    public var fujiWbR: Int
    public var fujiWbB: Int

    enum CodingKeys: String, CodingKey, CaseIterable {
        case tempShift = "temp_shift"
        case tint
        case fujiWbR = "fuji_wb_r"
        case fujiWbB = "fuji_wb_b"
    }

    private static let allowedKeys = Set(CodingKeys.allCases.map(\.rawValue))

    public init(
        tempShift: Double = 0.0,
        tint: Double = 0.0,
        fujiWbR: Int = 0,
        fujiWbB: Int = 0
    ) {
        self.tempShift = tempShift
        self.tint = tint
        self.fujiWbR = fujiWbR
        self.fujiWbB = fujiWbB
    }

    public init(from decoder: Decoder) throws {
        try validateNoUnknownKeys(in: decoder, allowed: Self.allowedKeys, typeName: "WhiteBalanceSettings")
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.tempShift = try decodeOrDefault(Double.self, forKey: .tempShift, in: container, default: 0.0)
        self.tint = try decodeOrDefault(Double.self, forKey: .tint, in: container, default: 0.0)
        self.fujiWbR = try decodeOrDefault(Int.self, forKey: .fujiWbR, in: container, default: 0)
        self.fujiWbB = try decodeOrDefault(Int.self, forKey: .fujiWbB, in: container, default: 0)
        try validate()
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(tempShift, forKey: .tempShift)
        try container.encode(tint, forKey: .tint)
        try container.encode(fujiWbR, forKey: .fujiWbR)
        try container.encode(fujiWbB, forKey: .fujiWbB)
    }

    public func validate() throws {
        try validateRange(tempShift, field: "white_balance.temp_shift", min: -4000.0, max: 4000.0)
        try validateRange(tint, field: "white_balance.tint", min: -100.0, max: 100.0)
        try validateRange(fujiWbR, field: "white_balance.fuji_wb_r", min: -9, max: 9)
        try validateRange(fujiWbB, field: "white_balance.fuji_wb_b", min: -9, max: 9)
    }
}

public struct LightSettings: Codable, Equatable, Hashable, Sendable {
    public var exposure: Double
    public var contrast: Double
    public var highlights: Double
    public var shadows: Double
    public var whites: Double
    public var blacks: Double

    enum CodingKeys: String, CodingKey, CaseIterable {
        case exposure
        case contrast
        case highlights
        case shadows
        case whites
        case blacks
    }

    private static let allowedKeys = Set(CodingKeys.allCases.map(\.rawValue))

    public init(
        exposure: Double = 0.0,
        contrast: Double = 0.0,
        highlights: Double = 0.0,
        shadows: Double = 0.0,
        whites: Double = 0.0,
        blacks: Double = 0.0
    ) {
        self.exposure = exposure
        self.contrast = contrast
        self.highlights = highlights
        self.shadows = shadows
        self.whites = whites
        self.blacks = blacks
    }

    public init(from decoder: Decoder) throws {
        try validateNoUnknownKeys(in: decoder, allowed: Self.allowedKeys, typeName: "LightSettings")
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.exposure = try decodeOrDefault(Double.self, forKey: .exposure, in: container, default: 0.0)
        self.contrast = try decodeOrDefault(Double.self, forKey: .contrast, in: container, default: 0.0)
        self.highlights = try decodeOrDefault(Double.self, forKey: .highlights, in: container, default: 0.0)
        self.shadows = try decodeOrDefault(Double.self, forKey: .shadows, in: container, default: 0.0)
        self.whites = try decodeOrDefault(Double.self, forKey: .whites, in: container, default: 0.0)
        self.blacks = try decodeOrDefault(Double.self, forKey: .blacks, in: container, default: 0.0)
        try validate()
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(exposure, forKey: .exposure)
        try container.encode(contrast, forKey: .contrast)
        try container.encode(highlights, forKey: .highlights)
        try container.encode(shadows, forKey: .shadows)
        try container.encode(whites, forKey: .whites)
        try container.encode(blacks, forKey: .blacks)
    }

    public func validate() throws {
        try validateRange(exposure, field: "light.exposure", min: -5.0, max: 5.0)
        try validateRange(contrast, field: "light.contrast", min: -100.0, max: 100.0)
        try validateRange(highlights, field: "light.highlights", min: -100.0, max: 100.0)
        try validateRange(shadows, field: "light.shadows", min: -100.0, max: 100.0)
        try validateRange(whites, field: "light.whites", min: -100.0, max: 100.0)
        try validateRange(blacks, field: "light.blacks", min: -100.0, max: 100.0)
    }
}

public struct ColorSettings: Codable, Equatable, Hashable, Sendable {
    public var vibrance: Double
    public var saturation: Double
    public var colorChrome: ColorChromeLevel

    enum CodingKeys: String, CodingKey, CaseIterable {
        case vibrance
        case saturation
        case colorChrome = "color_chrome"
    }

    private static let allowedKeys = Set(CodingKeys.allCases.map(\.rawValue))

    public init(
        vibrance: Double = 0.0,
        saturation: Double = 0.0,
        colorChrome: ColorChromeLevel = .off
    ) {
        self.vibrance = vibrance
        self.saturation = saturation
        self.colorChrome = colorChrome
    }

    public init(from decoder: Decoder) throws {
        try validateNoUnknownKeys(in: decoder, allowed: Self.allowedKeys, typeName: "ColorSettings")
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.vibrance = try decodeOrDefault(Double.self, forKey: .vibrance, in: container, default: 0.0)
        self.saturation = try decodeOrDefault(Double.self, forKey: .saturation, in: container, default: 0.0)
        self.colorChrome = try decodeOrDefault(ColorChromeLevel.self, forKey: .colorChrome, in: container, default: .off)
        try validate()
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(vibrance, forKey: .vibrance)
        try container.encode(saturation, forKey: .saturation)
        try container.encode(colorChrome, forKey: .colorChrome)
    }

    public func validate() throws {
        try validateRange(vibrance, field: "color.vibrance", min: -100.0, max: 100.0)
        try validateRange(saturation, field: "color.saturation", min: -100.0, max: 100.0)
    }
}

public struct ToneCurveSettings: Codable, Equatable, Hashable, Sendable {
    public static let defaultLinearCurve: [CurvePoint] = [
        CurvePoint(x: 0.0, y: 0.0),
        CurvePoint(x: 1.0, y: 1.0),
    ]

    public var master: [CurvePoint]
    public var r: [CurvePoint]?
    public var g: [CurvePoint]?
    public var b: [CurvePoint]?

    enum CodingKeys: String, CodingKey, CaseIterable {
        case master
        case r
        case g
        case b
    }

    private static let allowedKeys = Set(CodingKeys.allCases.map(\.rawValue))

    public init(
        master: [CurvePoint] = ToneCurveSettings.defaultLinearCurve,
        r: [CurvePoint]? = nil,
        g: [CurvePoint]? = nil,
        b: [CurvePoint]? = nil
    ) {
        self.master = master.sorted { $0.x < $1.x }
        self.r = r?.sorted { $0.x < $1.x }
        self.g = g?.sorted { $0.x < $1.x }
        self.b = b?.sorted { $0.x < $1.x }
    }

    public init(from decoder: Decoder) throws {
        try validateNoUnknownKeys(in: decoder, allowed: Self.allowedKeys, typeName: "ToneCurveSettings")
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let rawMaster = try decodeOrDefault(
            [CurvePoint].self,
            forKey: .master,
            in: container,
            default: Self.defaultLinearCurve
        )
        let rawR = try container.decodeIfPresent([CurvePoint].self, forKey: .r)
        let rawG = try container.decodeIfPresent([CurvePoint].self, forKey: .g)
        let rawB = try container.decodeIfPresent([CurvePoint].self, forKey: .b)

        self.master = try Self.validateAndSort(rawMaster, field: "tone_curve.master")
        self.r = try rawR.map { try Self.validateAndSort($0, field: "tone_curve.r") }
        self.g = try rawG.map { try Self.validateAndSort($0, field: "tone_curve.g") }
        self.b = try rawB.map { try Self.validateAndSort($0, field: "tone_curve.b") }
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(master, forKey: .master)
        try container.encode(r, forKey: .r)
        try container.encode(g, forKey: .g)
        try container.encode(b, forKey: .b)
    }

    public var isIdentity: Bool {
        func isLinear(_ points: [CurvePoint]?) -> Bool {
            guard let points else { return true }
            return points.allSatisfy { abs($0.x - $0.y) < 1e-6 }
        }
        return isLinear(master) && isLinear(r) && isLinear(g) && isLinear(b)
    }

    public func validate() throws {
        _ = try Self.validateAndSort(master, field: "tone_curve.master")
        if let r { _ = try Self.validateAndSort(r, field: "tone_curve.r") }
        if let g { _ = try Self.validateAndSort(g, field: "tone_curve.g") }
        if let b { _ = try Self.validateAndSort(b, field: "tone_curve.b") }
    }

    private static func validateAndSort(_ points: [CurvePoint], field: String) throws -> [CurvePoint] {
        guard points.count >= 2 else {
            throw KomaValidationError.invalidCurve(
                field: field,
                reason: "Tone curve must contain at least 2 control points."
            )
        }
        for pt in points {
            guard pt.x.isFinite, pt.y.isFinite,
                  pt.x >= 0.0, pt.x <= 1.0,
                  pt.y >= 0.0, pt.y <= 1.0
            else {
                throw KomaValidationError.invalidCurve(
                    field: field,
                    reason: "Curve point (\(pt.x), \(pt.y)) must lie within [0.0, 1.0]."
                )
            }
        }
        let sorted = points.sorted { $0.x < $1.x }
        for i in 1..<sorted.count {
            if sorted[i].x <= sorted[i - 1].x {
                throw KomaValidationError.invalidCurve(
                    field: field,
                    reason: "Tone curve control points must have distinct x coordinates."
                )
            }
        }
        return sorted
    }
}

public struct HSLBandAdjustment: Codable, Equatable, Hashable, Sendable {
    public var hue: Double
    public var saturation: Double
    public var luminance: Double

    enum CodingKeys: String, CodingKey, CaseIterable {
        case hue
        case saturation
        case luminance
    }

    private static let allowedKeys = Set(CodingKeys.allCases.map(\.rawValue))

    public init(hue: Double = 0.0, saturation: Double = 0.0, luminance: Double = 0.0) {
        self.hue = hue
        self.saturation = saturation
        self.luminance = luminance
    }

    public init(from decoder: Decoder) throws {
        try validateNoUnknownKeys(in: decoder, allowed: Self.allowedKeys, typeName: "HSLBandAdjustment")
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.hue = try decodeOrDefault(Double.self, forKey: .hue, in: container, default: 0.0)
        self.saturation = try decodeOrDefault(Double.self, forKey: .saturation, in: container, default: 0.0)
        self.luminance = try decodeOrDefault(Double.self, forKey: .luminance, in: container, default: 0.0)
        try validate()
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(hue, forKey: .hue)
        try container.encode(saturation, forKey: .saturation)
        try container.encode(luminance, forKey: .luminance)
    }

    public var isNeutral: Bool {
        abs(hue) < 1e-6 && abs(saturation) < 1e-6 && abs(luminance) < 1e-6
    }

    public func validate(band: String? = nil) throws {
        let prefix = band.map { "hsl.\($0)" } ?? "hsl"
        try validateRange(hue, field: "\(prefix).hue", min: -100.0, max: 100.0)
        try validateRange(saturation, field: "\(prefix).saturation", min: -100.0, max: 100.0)
        try validateRange(luminance, field: "\(prefix).luminance", min: -100.0, max: 100.0)
    }
}

public struct DetailSettings: Codable, Equatable, Hashable, Sendable {
    public var clarity: Double
    public var sharpening: Double
    public var grainStrength: Double
    public var grainSize: GrainSize
    public var vignette: Double

    enum CodingKeys: String, CodingKey, CaseIterable {
        case clarity
        case sharpening
        case grainStrength = "grain_strength"
        case grainSize = "grain_size"
        case vignette
    }

    private static let allowedKeys = Set(CodingKeys.allCases.map(\.rawValue))

    public init(
        clarity: Double = 0.0,
        sharpening: Double = 0.0,
        grainStrength: Double = 0.0,
        grainSize: GrainSize = .fine,
        vignette: Double = 0.0
    ) {
        self.clarity = clarity
        self.sharpening = sharpening
        self.grainStrength = grainStrength
        self.grainSize = grainSize
        self.vignette = vignette
    }

    public init(from decoder: Decoder) throws {
        try validateNoUnknownKeys(in: decoder, allowed: Self.allowedKeys, typeName: "DetailSettings")
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.clarity = try decodeOrDefault(Double.self, forKey: .clarity, in: container, default: 0.0)
        self.sharpening = try decodeOrDefault(Double.self, forKey: .sharpening, in: container, default: 0.0)
        self.grainStrength = try decodeOrDefault(Double.self, forKey: .grainStrength, in: container, default: 0.0)
        self.grainSize = try decodeOrDefault(GrainSize.self, forKey: .grainSize, in: container, default: .fine)
        self.vignette = try decodeOrDefault(Double.self, forKey: .vignette, in: container, default: 0.0)
        try validate()
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(clarity, forKey: .clarity)
        try container.encode(sharpening, forKey: .sharpening)
        try container.encode(grainStrength, forKey: .grainStrength)
        try container.encode(grainSize, forKey: .grainSize)
        try container.encode(vignette, forKey: .vignette)
    }

    public func validate() throws {
        try validateRange(clarity, field: "detail.clarity", min: -100.0, max: 100.0)
        try validateRange(sharpening, field: "detail.sharpening", min: 0.0, max: 100.0)
        try validateRange(grainStrength, field: "detail.grain_strength", min: 0.0, max: 100.0)
        try validateRange(vignette, field: "detail.vignette", min: -100.0, max: 100.0)
    }
}

public struct GeometrySettings: Codable, Equatable, Hashable, Sendable {
    public static let validRotations: Set<Int> = [0, 90, 180, 270]

    public var crop: CropRect
    public var straightenDeg: Double
    public var rotate90: Int
    public var flipH: Bool
    public var flipV: Bool
    public var perspectiveVertical: Double
    public var perspectiveHorizontal: Double
    public var perspectiveAspect: Double
    public var perspectiveScale: Double
    public var constrainCrop: Bool

    enum CodingKeys: String, CodingKey, CaseIterable {
        case crop
        case straightenDeg = "straighten_deg"
        case rotate90 = "rotate_90"
        case flipH = "flip_h"
        case flipV = "flip_v"
        case perspectiveVertical = "perspective_vertical"
        case perspectiveHorizontal = "perspective_horizontal"
        case perspectiveAspect = "perspective_aspect"
        case perspectiveScale = "perspective_scale"
        case constrainCrop = "constrain_crop"
    }

    private static let allowedKeys = Set(CodingKeys.allCases.map(\.rawValue))

    public init(
        crop: CropRect = .full,
        straightenDeg: Double = 0.0,
        rotate90: Int = 0,
        flipH: Bool = false,
        flipV: Bool = false,
        perspectiveVertical: Double = 0.0,
        perspectiveHorizontal: Double = 0.0,
        perspectiveAspect: Double = 0.0,
        perspectiveScale: Double = 100.0,
        constrainCrop: Bool = true
    ) {
        self.crop = crop
        self.straightenDeg = straightenDeg
        self.rotate90 = rotate90
        self.flipH = flipH
        self.flipV = flipV
        self.perspectiveVertical = perspectiveVertical
        self.perspectiveHorizontal = perspectiveHorizontal
        self.perspectiveAspect = perspectiveAspect
        self.perspectiveScale = perspectiveScale
        self.constrainCrop = constrainCrop
    }

    public init(from decoder: Decoder) throws {
        try validateNoUnknownKeys(in: decoder, allowed: Self.allowedKeys, typeName: "GeometrySettings")
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.crop = try decodeOrDefault(CropRect.self, forKey: .crop, in: container, default: .full)
        self.straightenDeg = try decodeOrDefault(Double.self, forKey: .straightenDeg, in: container, default: 0.0)
        self.rotate90 = try decodeOrDefault(Int.self, forKey: .rotate90, in: container, default: 0)
        self.flipH = try decodeOrDefault(Bool.self, forKey: .flipH, in: container, default: false)
        self.flipV = try decodeOrDefault(Bool.self, forKey: .flipV, in: container, default: false)
        self.perspectiveVertical = try decodeOrDefault(Double.self, forKey: .perspectiveVertical, in: container, default: 0.0)
        self.perspectiveHorizontal = try decodeOrDefault(Double.self, forKey: .perspectiveHorizontal, in: container, default: 0.0)
        self.perspectiveAspect = try decodeOrDefault(Double.self, forKey: .perspectiveAspect, in: container, default: 0.0)
        self.perspectiveScale = try decodeOrDefault(Double.self, forKey: .perspectiveScale, in: container, default: 100.0)
        self.constrainCrop = try decodeOrDefault(Bool.self, forKey: .constrainCrop, in: container, default: true)
        try validate()
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(crop, forKey: .crop)
        try container.encode(straightenDeg, forKey: .straightenDeg)
        try container.encode(rotate90, forKey: .rotate90)
        try container.encode(flipH, forKey: .flipH)
        try container.encode(flipV, forKey: .flipV)
        // Only emit Milestone 7 perspective keys when non-default so legacy sidecars round-trip with identical JSON trees.
        if abs(perspectiveVertical) > 1e-6 {
            try container.encode(perspectiveVertical, forKey: .perspectiveVertical)
        }
        if abs(perspectiveHorizontal) > 1e-6 {
            try container.encode(perspectiveHorizontal, forKey: .perspectiveHorizontal)
        }
        if abs(perspectiveAspect) > 1e-6 {
            try container.encode(perspectiveAspect, forKey: .perspectiveAspect)
        }
        if abs(perspectiveScale - 100.0) > 1e-6 {
            try container.encode(perspectiveScale, forKey: .perspectiveScale)
        }
        if !constrainCrop {
            try container.encode(constrainCrop, forKey: .constrainCrop)
        }
    }

    public var hasPerspective: Bool {
        abs(perspectiveVertical) > 1e-4
            || abs(perspectiveHorizontal) > 1e-4
            || abs(perspectiveAspect) > 1e-4
            || abs(perspectiveScale - 100.0) > 1e-4
            || !constrainCrop
    }

    public var isIdentity: Bool {
        abs(crop.x) < 1e-6
            && abs(crop.y) < 1e-6
            && abs(crop.width - 1.0) < 1e-6
            && abs(crop.height - 1.0) < 1e-6
            && abs(straightenDeg) < 1e-6
            && rotate90 == 0
            && !flipH
            && !flipV
            && !hasPerspective
    }

    public func validate() throws {
        try crop.validate()
        try validateRange(straightenDeg, field: "geometry.straighten_deg", min: -45.0, max: 45.0)
        guard Self.validRotations.contains(rotate90) else {
            throw KomaValidationError.invalidValue(
                field: "geometry.rotate_90",
                reason: "Expected one of 0, 90, 180, 270; got \(rotate90)."
            )
        }
        try validateRange(perspectiveVertical, field: "geometry.perspective_vertical", min: -100.0, max: 100.0)
        try validateRange(perspectiveHorizontal, field: "geometry.perspective_horizontal", min: -100.0, max: 100.0)
        try validateRange(perspectiveAspect, field: "geometry.perspective_aspect", min: -100.0, max: 100.0)
        try validateRange(perspectiveScale, field: "geometry.perspective_scale", min: 50.0, max: 150.0)
    }
}

// MARK: - EditRecipe

/// Single source of truth representing all non-destructive adjustments.
public struct EditRecipe: Codable, Equatable, Hashable, Sendable {
    public var filmSim: FilmSimSettings
    public var whiteBalance: WhiteBalanceSettings
    public var light: LightSettings
    public var color: ColorSettings
    public var toneCurve: ToneCurveSettings
    public var hsl: [String: HSLBandAdjustment]
    public var detail: DetailSettings
    public var geometry: GeometrySettings

    enum CodingKeys: String, CodingKey, CaseIterable {
        case filmSim = "film_sim"
        case whiteBalance = "white_balance"
        case light
        case color
        case toneCurve = "tone_curve"
        case hsl
        case detail
        case geometry
    }

    private static let allowedKeys = Set(CodingKeys.allCases.map(\.rawValue))
    private static let validHSLBandKeys = Set(HSLBand.allCases.map(\.rawValue))

    public init(
        filmSim: FilmSimSettings = FilmSimSettings(),
        whiteBalance: WhiteBalanceSettings = WhiteBalanceSettings(),
        light: LightSettings = LightSettings(),
        color: ColorSettings = ColorSettings(),
        toneCurve: ToneCurveSettings = ToneCurveSettings(),
        hsl: [String: HSLBandAdjustment] = [:],
        detail: DetailSettings = DetailSettings(),
        geometry: GeometrySettings = GeometrySettings()
    ) {
        self.filmSim = filmSim
        self.whiteBalance = whiteBalance
        self.light = light
        self.color = color
        self.toneCurve = toneCurve
        self.hsl = Self.normalizeHSLPruned(hsl)
        self.detail = detail
        self.geometry = geometry
    }

    public init(from decoder: Decoder) throws {
        try validateNoUnknownKeys(in: decoder, allowed: Self.allowedKeys, typeName: "EditRecipe")
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.filmSim = try decodeOrDefault(FilmSimSettings.self, forKey: .filmSim, in: container, default: FilmSimSettings())
        self.whiteBalance = try decodeOrDefault(WhiteBalanceSettings.self, forKey: .whiteBalance, in: container, default: WhiteBalanceSettings())
        self.light = try decodeOrDefault(LightSettings.self, forKey: .light, in: container, default: LightSettings())
        self.color = try decodeOrDefault(ColorSettings.self, forKey: .color, in: container, default: ColorSettings())
        self.toneCurve = try decodeOrDefault(ToneCurveSettings.self, forKey: .toneCurve, in: container, default: ToneCurveSettings())
        let rawHSL = try decodeOrDefault([String: HSLBandAdjustment].self, forKey: .hsl, in: container, default: [:])
        self.hsl = try Self.validateAndNormalizeHSL(rawHSL, ignoreUnknownBands: isTolerantDecoding(decoder))
        self.detail = try decodeOrDefault(DetailSettings.self, forKey: .detail, in: container, default: DetailSettings())
        self.geometry = try decodeOrDefault(GeometrySettings.self, forKey: .geometry, in: container, default: GeometrySettings())
        try validate()
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(filmSim, forKey: .filmSim)
        try container.encode(whiteBalance, forKey: .whiteBalance)
        try container.encode(light, forKey: .light)
        try container.encode(color, forKey: .color)
        try container.encode(toneCurve, forKey: .toneCurve)
        try container.encode(Self.normalizeHSLPruned(hsl), forKey: .hsl)
        try container.encode(detail, forKey: .detail)
        try container.encode(geometry, forKey: .geometry)
    }

    public var isNeutral: Bool {
        var normalized = self
        normalized.hsl = Self.normalizeHSLPruned(hsl)
        return normalized == EditRecipe()
    }

    public func validate() throws {
        try filmSim.validate()
        try whiteBalance.validate()
        try light.validate()
        try color.validate()
        try toneCurve.validate()
        _ = try Self.validateAndNormalizeHSL(hsl)
        try detail.validate()
        try geometry.validate()
    }

    /// Deterministic SHA-256 hash (`"sha256:<hex>"`) over sorted compact JSON.
    public func canonicalHash() -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let payload = (try? encoder.encode(self)) ?? Data()
        let digest = SHA256.hash(data: payload)
        let hex = digest.map { String(format: "%02x", $0) }.joined()
        return "sha256:\(hex)"
    }

    /// Deep-merge a partial nested dictionary patch onto `self` and return a strictly validated `EditRecipe`.
    public func applyingPatch(_ patch: [String: JSONValue]) throws -> EditRecipe {
        let baseValue = try JSONValue.fromEncodable(self)
        guard case .object(let baseDict) = baseValue else {
            throw KomaValidationError.invalidValue(
                field: "recipe",
                reason: "Failed to serialize EditRecipe as a JSON object."
            )
        }
        let merged = Self.deepMerge(baseDict, patch: patch)
        let data = try JSONEncoder().encode(JSONValue.object(merged))
        return try JSONDecoder().decode(EditRecipe.self, from: data)
    }

    /// Return sorted dotted field names where `self` and `other` differ.
    public func diffFields(against other: EditRecipe) -> [String] {
        guard
            case .object(let leftObj) = try? JSONValue.fromEncodable(self),
            case .object(let rightObj) = try? JSONValue.fromEncodable(other)
        else {
            return []
        }
        let left = Self.flattenJSON(leftObj)
        let right = Self.flattenJSON(rightObj)
        let keys = Set(left.keys).union(right.keys).sorted()
        return keys.filter { !Self.jsonValuesEqual(left[$0], right[$0]) }
    }

    // MARK: - Private Helpers

    private static func normalizeHSLPruned(_ raw: [String: HSLBandAdjustment]) -> [String: HSLBandAdjustment] {
        var normalized: [String: HSLBandAdjustment] = [:]
        for (band, adjustment) in raw {
            let key = band.lowercased()
            if !adjustment.isNeutral {
                normalized[key] = adjustment
            }
        }
        return normalized
    }

    private static func validateAndNormalizeHSL(
        _ raw: [String: HSLBandAdjustment],
        ignoreUnknownBands: Bool = false
    ) throws -> [String: HSLBandAdjustment] {
        var normalized: [String: HSLBandAdjustment] = [:]
        for (band, adjustment) in raw {
            let key = band.lowercased()
            guard validHSLBandKeys.contains(key) else {
                if ignoreUnknownBands {
                    continue
                }
                throw KomaValidationError.invalidHSLBand(band: band)
            }
            try adjustment.validate(band: key)
            if !adjustment.isNeutral {
                normalized[key] = adjustment
            }
        }
        return normalized
    }

    private static func deepMerge(
        _ base: [String: JSONValue],
        patch: [String: JSONValue]
    ) -> [String: JSONValue] {
        var merged = base
        for (key, value) in patch {
            if case .object(let patchObj) = value,
               case .object(let baseObj) = merged[key]
            {
                merged[key] = .object(deepMerge(baseObj, patch: patchObj))
            } else {
                merged[key] = value
            }
        }
        return merged
    }

    private static func flattenJSON(
        _ dict: [String: JSONValue],
        prefix: String = ""
    ) -> [String: JSONValue] {
        var flat: [String: JSONValue] = [:]
        for (key, value) in dict {
            let dotted = prefix.isEmpty ? key : "\(prefix).\(key)"
            if case .object(let nested) = value {
                if nested.isEmpty {
                    flat[dotted] = .object([:])
                } else {
                    for (subKey, subVal) in flattenJSON(nested, prefix: dotted) {
                        flat[subKey] = subVal
                    }
                }
            } else {
                flat[dotted] = value
            }
        }
        return flat
    }

    private static func jsonValuesEqual(_ lhs: JSONValue?, _ rhs: JSONValue?) -> Bool {
        switch (lhs, rhs) {
        case (nil, nil):
            return true
        case (let a?, let b?):
            if let numA = a.doubleValue, let numB = b.doubleValue {
                return numA == numB
            }
            if case .array(let arrA) = a, case .array(let arrB) = b {
                guard arrA.count == arrB.count else { return false }
                return zip(arrA, arrB).allSatisfy { jsonValuesEqual($0, $1) }
            }
            return a == b
        default:
            return false
        }
    }
}
