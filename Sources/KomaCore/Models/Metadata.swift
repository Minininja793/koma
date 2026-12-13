import Foundation

// MARK: - Image Format & File Types

public enum PhotoFileType: String, CaseIterable, Codable, Hashable, Sendable {
    case raw
    case raster
}

public enum KomaImageFormat {
    public static let rawExtensions: Set<String> = [
        ".raf", ".cr2", ".cr3", ".nef", ".arw", ".dng",
    ]

    public static let rasterExtensions: Set<String> = [
        ".jpg", ".jpeg", ".png", ".tif", ".tiff", ".heic", ".heif",
    ]

    public static let allSupportedExtensions: Set<String> = rawExtensions.union(rasterExtensions)

    public static func normalizedExtension(of url: URL) -> String {
        let ext = url.pathExtension.lowercased()
        return ext.isEmpty ? "" : ".\(ext)"
    }

    public static func isRawFile(_ url: URL) -> Bool {
        rawExtensions.contains(normalizedExtension(of: url))
    }

    public static func isSupportedImage(_ url: URL) -> Bool {
        allSupportedExtensions.contains(normalizedExtension(of: url))
    }

    /// Case-insensitive filename stem key for RAW+JPEG companion detection.
    public static func photoStemKey(_ url: URL) -> String {
        url.deletingPathExtension().lastPathComponent.lowercased()
    }
}

// MARK: - EXIF & Fujifilm MakerNotes

/// Parsed Fujifilm-specific EXIF MakerNotes.
public struct FujiMakerNotes: Codable, Equatable, Hashable, Sendable {
    public var filmMode: String?
    public var filmModeRaw: Int?
    public var dynamicRange: String?
    public var developmentDynamicRange: Int?
    public var highlightTone: Double?
    public var shadowTone: Double?
    public var saturationMode: String?
    public var whiteBalanceMode: String?
    public var wbShiftR: Int?
    public var wbShiftB: Int?
    public var grainRoughness: String?
    public var grainSize: String?
    public var colorChromeEffect: String?
    public var colorChromeFxBlue: String?
    public var sharpness: String?
    public var noiseReduction: String?
    public var rawTags: [String: String]

    enum CodingKeys: String, CodingKey, CaseIterable {
        case filmMode = "film_mode"
        case filmModeRaw = "film_mode_raw"
        case dynamicRange = "dynamic_range"
        case developmentDynamicRange = "development_dynamic_range"
        case highlightTone = "highlight_tone"
        case shadowTone = "shadow_tone"
        case saturationMode = "saturation_mode"
        case whiteBalanceMode = "white_balance_mode"
        case wbShiftR = "wb_shift_r"
        case wbShiftB = "wb_shift_b"
        case grainRoughness = "grain_roughness"
        case grainSize = "grain_size"
        case colorChromeEffect = "color_chrome_effect"
        case colorChromeFxBlue = "color_chrome_fx_blue"
        case sharpness
        case noiseReduction = "noise_reduction"
        case rawTags = "raw_tags"
    }

    private static let allowedKeys = Set(CodingKeys.allCases.map(\.rawValue))

    public init(
        filmMode: String? = nil,
        filmModeRaw: Int? = nil,
        dynamicRange: String? = nil,
        developmentDynamicRange: Int? = nil,
        highlightTone: Double? = nil,
        shadowTone: Double? = nil,
        saturationMode: String? = nil,
        whiteBalanceMode: String? = nil,
        wbShiftR: Int? = nil,
        wbShiftB: Int? = nil,
        grainRoughness: String? = nil,
        grainSize: String? = nil,
        colorChromeEffect: String? = nil,
        colorChromeFxBlue: String? = nil,
        sharpness: String? = nil,
        noiseReduction: String? = nil,
        rawTags: [String: String] = [:]
    ) {
        self.filmMode = filmMode
        self.filmModeRaw = filmModeRaw
        self.dynamicRange = dynamicRange
        self.developmentDynamicRange = developmentDynamicRange
        self.highlightTone = highlightTone
        self.shadowTone = shadowTone
        self.saturationMode = saturationMode
        self.whiteBalanceMode = whiteBalanceMode
        self.wbShiftR = wbShiftR
        self.wbShiftB = wbShiftB
        self.grainRoughness = grainRoughness
        self.grainSize = grainSize
        self.colorChromeEffect = colorChromeEffect
        self.colorChromeFxBlue = colorChromeFxBlue
        self.sharpness = sharpness
        self.noiseReduction = noiseReduction
        self.rawTags = rawTags
    }

    public init(from decoder: Decoder) throws {
        try validateNoUnknownKeys(in: decoder, allowed: Self.allowedKeys, typeName: "FujiMakerNotes")
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.filmMode = try container.decodeIfPresent(String.self, forKey: .filmMode)
        self.filmModeRaw = try container.decodeIfPresent(Int.self, forKey: .filmModeRaw)
        self.dynamicRange = try container.decodeIfPresent(String.self, forKey: .dynamicRange)
        self.developmentDynamicRange = try container.decodeIfPresent(Int.self, forKey: .developmentDynamicRange)
        self.highlightTone = try container.decodeIfPresent(Double.self, forKey: .highlightTone)
        self.shadowTone = try container.decodeIfPresent(Double.self, forKey: .shadowTone)
        self.saturationMode = try container.decodeIfPresent(String.self, forKey: .saturationMode)
        self.whiteBalanceMode = try container.decodeIfPresent(String.self, forKey: .whiteBalanceMode)
        self.wbShiftR = try container.decodeIfPresent(Int.self, forKey: .wbShiftR)
        self.wbShiftB = try container.decodeIfPresent(Int.self, forKey: .wbShiftB)
        self.grainRoughness = try container.decodeIfPresent(String.self, forKey: .grainRoughness)
        self.grainSize = try container.decodeIfPresent(String.self, forKey: .grainSize)
        self.colorChromeEffect = try container.decodeIfPresent(String.self, forKey: .colorChromeEffect)
        self.colorChromeFxBlue = try container.decodeIfPresent(String.self, forKey: .colorChromeFxBlue)
        self.sharpness = try container.decodeIfPresent(String.self, forKey: .sharpness)
        self.noiseReduction = try container.decodeIfPresent(String.self, forKey: .noiseReduction)
        self.rawTags = try decodeOrDefault([String: String].self, forKey: .rawTags, in: container, default: [:])
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(filmMode, forKey: .filmMode)
        try container.encode(filmModeRaw, forKey: .filmModeRaw)
        try container.encode(dynamicRange, forKey: .dynamicRange)
        try container.encode(developmentDynamicRange, forKey: .developmentDynamicRange)
        try container.encode(highlightTone, forKey: .highlightTone)
        try container.encode(shadowTone, forKey: .shadowTone)
        try container.encode(saturationMode, forKey: .saturationMode)
        try container.encode(whiteBalanceMode, forKey: .whiteBalanceMode)
        try container.encode(wbShiftR, forKey: .wbShiftR)
        try container.encode(wbShiftB, forKey: .wbShiftB)
        try container.encode(grainRoughness, forKey: .grainRoughness)
        try container.encode(grainSize, forKey: .grainSize)
        try container.encode(colorChromeEffect, forKey: .colorChromeEffect)
        try container.encode(colorChromeFxBlue, forKey: .colorChromeFxBlue)
        try container.encode(sharpness, forKey: .sharpness)
        try container.encode(noiseReduction, forKey: .noiseReduction)
        try container.encode(rawTags, forKey: .rawTags)
    }
}

/// Combined standard EXIF and Fujifilm MakerNotes metadata for a photo.
public struct PhotoMetadata: Codable, Equatable, Hashable, Sendable {
    public var filePath: String
    public var filename: String
    public var fileType: PhotoFileType
    public var fileExtension: String
    public var fileSizeBytes: Int
    public var width: Int?
    public var height: Int?
    public var cameraMake: String?
    public var cameraModel: String?
    public var lensModel: String?
    public var iso: Int?
    public var shutterSpeed: String?
    public var aperture: Double?
    public var focalLengthMm: Double?
    public var dateTaken: String?
    public var orientation: Int
    public var fuji: FujiMakerNotes?

    enum CodingKeys: String, CodingKey, CaseIterable {
        case filePath = "file_path"
        case filename
        case fileType = "file_type"
        case fileExtension = "extension"
        case fileSizeBytes = "file_size_bytes"
        case width
        case height
        case cameraMake = "camera_make"
        case cameraModel = "camera_model"
        case lensModel = "lens_model"
        case iso
        case shutterSpeed = "shutter_speed"
        case aperture
        case focalLengthMm = "focal_length_mm"
        case dateTaken = "date_taken"
        case orientation
        case fuji
    }

    private static let allowedKeys = Set(CodingKeys.allCases.map(\.rawValue))

    public init(
        filePath: String,
        filename: String,
        fileType: PhotoFileType,
        fileExtension: String,
        fileSizeBytes: Int,
        width: Int? = nil,
        height: Int? = nil,
        cameraMake: String? = nil,
        cameraModel: String? = nil,
        lensModel: String? = nil,
        iso: Int? = nil,
        shutterSpeed: String? = nil,
        aperture: Double? = nil,
        focalLengthMm: Double? = nil,
        dateTaken: String? = nil,
        orientation: Int = 1,
        fuji: FujiMakerNotes? = nil
    ) {
        self.filePath = filePath
        self.filename = filename
        self.fileType = fileType
        self.fileExtension = fileExtension
        self.fileSizeBytes = fileSizeBytes
        self.width = width
        self.height = height
        self.cameraMake = cameraMake
        self.cameraModel = cameraModel
        self.lensModel = lensModel
        self.iso = iso
        self.shutterSpeed = shutterSpeed
        self.aperture = aperture
        self.focalLengthMm = focalLengthMm
        self.dateTaken = dateTaken
        self.orientation = orientation
        self.fuji = fuji
    }

    public init(from decoder: Decoder) throws {
        try validateNoUnknownKeys(in: decoder, allowed: Self.allowedKeys, typeName: "PhotoMetadata")
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.filePath = try container.decode(String.self, forKey: .filePath)
        self.filename = try container.decode(String.self, forKey: .filename)
        self.fileType = try container.decode(PhotoFileType.self, forKey: .fileType)
        self.fileExtension = try container.decode(String.self, forKey: .fileExtension)
        self.fileSizeBytes = try container.decode(Int.self, forKey: .fileSizeBytes)
        self.width = try container.decodeIfPresent(Int.self, forKey: .width)
        self.height = try container.decodeIfPresent(Int.self, forKey: .height)
        self.cameraMake = try container.decodeIfPresent(String.self, forKey: .cameraMake)
        self.cameraModel = try container.decodeIfPresent(String.self, forKey: .cameraModel)
        self.lensModel = try container.decodeIfPresent(String.self, forKey: .lensModel)
        self.iso = try container.decodeIfPresent(Int.self, forKey: .iso)
        self.shutterSpeed = try container.decodeIfPresent(String.self, forKey: .shutterSpeed)
        self.aperture = try container.decodeIfPresent(Double.self, forKey: .aperture)
        self.focalLengthMm = try container.decodeIfPresent(Double.self, forKey: .focalLengthMm)
        self.dateTaken = try container.decodeIfPresent(String.self, forKey: .dateTaken)
        self.orientation = try decodeOrDefault(Int.self, forKey: .orientation, in: container, default: 1)
        self.fuji = try container.decodeIfPresent(FujiMakerNotes.self, forKey: .fuji)
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(filePath, forKey: .filePath)
        try container.encode(filename, forKey: .filename)
        try container.encode(fileType, forKey: .fileType)
        try container.encode(fileExtension, forKey: .fileExtension)
        try container.encode(fileSizeBytes, forKey: .fileSizeBytes)
        try container.encode(width, forKey: .width)
        try container.encode(height, forKey: .height)
        try container.encode(cameraMake, forKey: .cameraMake)
        try container.encode(cameraModel, forKey: .cameraModel)
        try container.encode(lensModel, forKey: .lensModel)
        try container.encode(iso, forKey: .iso)
        try container.encode(shutterSpeed, forKey: .shutterSpeed)
        try container.encode(aperture, forKey: .aperture)
        try container.encode(focalLengthMm, forKey: .focalLengthMm)
        try container.encode(dateTaken, forKey: .dateTaken)
        try container.encode(orientation, forKey: .orientation)
        try container.encode(fuji, forKey: .fuji)
    }
}

/// Lightweight directory entry returned when listing a photo folder.
public struct PhotoEntry: Codable, Equatable, Hashable, Sendable {
    public var filename: String
    public var path: String
    public var fileType: PhotoFileType
    public var fileExtension: String
    public var fileSizeBytes: Int
    public var mtime: Double
    public var pairedCompanion: String?
    public var hasSidecar: Bool
    public var rating: Int
    public var flag: CullingFlag
    public var isEdited: Bool
    public var pendingProposalCount: Int

    enum CodingKeys: String, CodingKey, CaseIterable {
        case filename
        case path
        case fileType = "file_type"
        case fileExtension = "extension"
        case fileSizeBytes = "file_size_bytes"
        case mtime
        case pairedCompanion = "paired_companion"
        case hasSidecar = "has_sidecar"
        case rating
        case flag
        case isEdited = "is_edited"
        case pendingProposalCount = "pending_proposal_count"
    }

    private static let allowedKeys = Set(CodingKeys.allCases.map(\.rawValue))

    public init(
        filename: String,
        path: String,
        fileType: PhotoFileType,
        fileExtension: String,
        fileSizeBytes: Int,
        mtime: Double,
        pairedCompanion: String? = nil,
        hasSidecar: Bool = false,
        rating: Int = 0,
        flag: CullingFlag = .unflagged,
        isEdited: Bool = false,
        pendingProposalCount: Int = 0
    ) {
        self.filename = filename
        self.path = path
        self.fileType = fileType
        self.fileExtension = fileExtension
        self.fileSizeBytes = fileSizeBytes
        self.mtime = mtime
        self.pairedCompanion = pairedCompanion
        self.hasSidecar = hasSidecar
        self.rating = rating
        self.flag = flag
        self.isEdited = isEdited
        self.pendingProposalCount = pendingProposalCount
    }

    public init(from decoder: Decoder) throws {
        try validateNoUnknownKeys(in: decoder, allowed: Self.allowedKeys, typeName: "PhotoEntry")
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.filename = try container.decode(String.self, forKey: .filename)
        self.path = try container.decode(String.self, forKey: .path)
        self.fileType = try container.decode(PhotoFileType.self, forKey: .fileType)
        self.fileExtension = try container.decode(String.self, forKey: .fileExtension)
        self.fileSizeBytes = try container.decode(Int.self, forKey: .fileSizeBytes)
        self.mtime = try container.decode(Double.self, forKey: .mtime)
        self.pairedCompanion = try container.decodeIfPresent(String.self, forKey: .pairedCompanion)
        self.hasSidecar = try decodeOrDefault(Bool.self, forKey: .hasSidecar, in: container, default: false)
        self.rating = try decodeOrDefault(Int.self, forKey: .rating, in: container, default: 0)
        self.flag = try decodeOrDefault(CullingFlag.self, forKey: .flag, in: container, default: .unflagged)
        self.isEdited = try decodeOrDefault(Bool.self, forKey: .isEdited, in: container, default: false)
        self.pendingProposalCount = try decodeOrDefault(Int.self, forKey: .pendingProposalCount, in: container, default: 0)
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(filename, forKey: .filename)
        try container.encode(path, forKey: .path)
        try container.encode(fileType, forKey: .fileType)
        try container.encode(fileExtension, forKey: .fileExtension)
        try container.encode(fileSizeBytes, forKey: .fileSizeBytes)
        try container.encode(mtime, forKey: .mtime)
        try container.encode(pairedCompanion, forKey: .pairedCompanion)
        try container.encode(hasSidecar, forKey: .hasSidecar)
        try container.encode(rating, forKey: .rating)
        try container.encode(flag, forKey: .flag)
        try container.encode(isEdited, forKey: .isEdited)
        try container.encode(pendingProposalCount, forKey: .pendingProposalCount)
    }
}

// MARK: - Image Analysis Models

public struct DominantColor: Codable, Equatable, Hashable, Sendable {
    public var hex: String
    public var rgb: [Int]
    public var proportion: Double

    enum CodingKeys: String, CodingKey, CaseIterable {
        case hex
        case rgb
        case proportion
    }

    private static let allowedKeys = Set(CodingKeys.allCases.map(\.rawValue))

    public init(hex: String, rgb: [Int], proportion: Double) {
        self.hex = hex
        self.rgb = rgb
        self.proportion = proportion
    }

    public init(hex: String, r: Int, g: Int, b: Int, proportion: Double) {
        self.hex = hex
        self.rgb = [r, g, b]
        self.proportion = proportion
    }

    public init(from decoder: Decoder) throws {
        try validateNoUnknownKeys(in: decoder, allowed: Self.allowedKeys, typeName: "DominantColor")
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.hex = try container.decode(String.self, forKey: .hex)
        self.rgb = try container.decode([Int].self, forKey: .rgb)
        self.proportion = try container.decode(Double.self, forKey: .proportion)
        try validate()
    }

    public func validate() throws {
        guard rgb.count == 3, rgb.allSatisfy({ (0...255).contains($0) }) else {
            throw KomaValidationError.invalidValue(
                field: "dominant_color.rgb",
                reason: "Expected 3 RGB channel integers in [0, 255]."
            )
        }
    }
}

/// Tonal and color statistics computed on a rendered 8-bit RGB image.
public struct PhotoAnalysis: Codable, Equatable, Hashable, Sendable {
    public var width: Int
    public var height: Int
    public var histogramR: [Int]
    public var histogramG: [Int]
    public var histogramB: [Int]
    public var histogramLuma: [Int]
    public var meanLuminance: Double
    public var medianLuminance: Double
    public var stdLuminance: Double
    public var shadowClipPct: Double
    public var highlightClipPct: Double
    public var dynamicRangeP01: Double
    public var dynamicRangeP99: Double
    public var dynamicRangeSpan: Double
    public var meanSaturation: Double
    public var dominantColors: [DominantColor]

    enum CodingKeys: String, CodingKey, CaseIterable {
        case width
        case height
        case histogramR = "histogram_r"
        case histogramG = "histogram_g"
        case histogramB = "histogram_b"
        case histogramLuma = "histogram_luma"
        case meanLuminance = "mean_luminance"
        case medianLuminance = "median_luminance"
        case stdLuminance = "std_luminance"
        case shadowClipPct = "shadow_clip_pct"
        case highlightClipPct = "highlight_clip_pct"
        case dynamicRangeP01 = "dynamic_range_p01"
        case dynamicRangeP99 = "dynamic_range_p99"
        case dynamicRangeSpan = "dynamic_range_span"
        case meanSaturation = "mean_saturation"
        case dominantColors = "dominant_colors"
    }

    private static let allowedKeys = Set(CodingKeys.allCases.map(\.rawValue))

    public init(
        width: Int,
        height: Int,
        histogramR: [Int],
        histogramG: [Int],
        histogramB: [Int],
        histogramLuma: [Int],
        meanLuminance: Double,
        medianLuminance: Double,
        stdLuminance: Double,
        shadowClipPct: Double,
        highlightClipPct: Double,
        dynamicRangeP01: Double,
        dynamicRangeP99: Double,
        dynamicRangeSpan: Double,
        meanSaturation: Double,
        dominantColors: [DominantColor]
    ) {
        self.width = width
        self.height = height
        self.histogramR = histogramR
        self.histogramG = histogramG
        self.histogramB = histogramB
        self.histogramLuma = histogramLuma
        self.meanLuminance = meanLuminance
        self.medianLuminance = medianLuminance
        self.stdLuminance = stdLuminance
        self.shadowClipPct = shadowClipPct
        self.highlightClipPct = highlightClipPct
        self.dynamicRangeP01 = dynamicRangeP01
        self.dynamicRangeP99 = dynamicRangeP99
        self.dynamicRangeSpan = dynamicRangeSpan
        self.meanSaturation = meanSaturation
        self.dominantColors = dominantColors
    }

    public init(from decoder: Decoder) throws {
        try validateNoUnknownKeys(in: decoder, allowed: Self.allowedKeys, typeName: "PhotoAnalysis")
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.width = try container.decode(Int.self, forKey: .width)
        self.height = try container.decode(Int.self, forKey: .height)
        self.histogramR = try container.decode([Int].self, forKey: .histogramR)
        self.histogramG = try container.decode([Int].self, forKey: .histogramG)
        self.histogramB = try container.decode([Int].self, forKey: .histogramB)
        self.histogramLuma = try container.decode([Int].self, forKey: .histogramLuma)
        self.meanLuminance = try container.decode(Double.self, forKey: .meanLuminance)
        self.medianLuminance = try container.decode(Double.self, forKey: .medianLuminance)
        self.stdLuminance = try container.decode(Double.self, forKey: .stdLuminance)
        self.shadowClipPct = try container.decode(Double.self, forKey: .shadowClipPct)
        self.highlightClipPct = try container.decode(Double.self, forKey: .highlightClipPct)
        self.dynamicRangeP01 = try container.decode(Double.self, forKey: .dynamicRangeP01)
        self.dynamicRangeP99 = try container.decode(Double.self, forKey: .dynamicRangeP99)
        self.dynamicRangeSpan = try container.decode(Double.self, forKey: .dynamicRangeSpan)
        self.meanSaturation = try container.decode(Double.self, forKey: .meanSaturation)
        self.dominantColors = try container.decode([DominantColor].self, forKey: .dominantColors)
    }
}

// MARK: - Fujifilm Camera Metadata Mapping

private let filmModeToProfileMappings: [(needle: String, profileId: String)] = [
    ("provia", "provia"),
    ("standard", "provia"),
    ("velvia", "velvia"),
    ("vivid", "velvia"),
    ("astia", "astia"),
    ("soft", "astia"),
    ("classic chrome", "classic_chrome"),
    ("classic neg", "classic_neg"),
    ("classic negative", "classic_neg"),
    ("acros", "acros"),
    ("monochrome", "acros"),
    ("b&w", "acros"),
    ("eterna bleach bypass", "classic_chrome"),
    ("eterna", "eterna"),
    ("cinema", "eterna"),
    // Closest starter profile mappings for newer sims until dedicated LUTs are added
    ("reala ace", "provia"),
    ("nostalgic neg", "classic_neg"),
    ("pro neg hi", "astia"),
    ("pro neg std", "astia"),
]

/// Map a parsed Fujifilm `FilmMode` string to a built-in starter LUT profile ID.
public func mapFujiFilmModeToProfile(_ filmMode: String?) -> String? {
    guard let filmMode, !filmMode.isEmpty else {
        return nil
    }
    let lower = filmMode.lowercased()
    for (needle, profileId) in filmModeToProfileMappings {
        if lower.contains(needle) {
            return profileId
        }
    }
    return nil
}

/// Build an opt-in starting `EditRecipe` from Fujifilm MakerNotes.
///
/// `fujiWbR` and `fujiWbB` intentionally remain `(0, 0)` because RAW decoding with
/// camera white balance already incorporates the camera's As-Shot WB shift.
public func recipeFromCameraMetadata(_ metadata: PhotoMetadata) -> EditRecipe {
    guard let fuji = metadata.fuji else {
        return EditRecipe()
    }

    let profileId = mapFujiFilmModeToProfile(fuji.filmMode)

    let colorChrome: ColorChromeLevel
    if let effect = fuji.colorChromeEffect?.lowercased() {
        if effect.contains("strong") {
            colorChrome = .strong
        } else if effect.contains("weak") {
            colorChrome = .weak
        } else {
            colorChrome = .off
        }
    } else {
        colorChrome = .off
    }

    let grainStrength: Double
    if let roughness = fuji.grainRoughness?.lowercased() {
        if roughness.contains("strong") {
            grainStrength = 50.0
        } else if roughness.contains("weak") {
            grainStrength = 22.0
        } else {
            grainStrength = 0.0
        }
    } else {
        grainStrength = 0.0
    }

    let grainSize: GrainSize
    if let size = fuji.grainSize?.lowercased(), size.contains("large") {
        grainSize = .coarse
    } else {
        grainSize = .fine
    }

    return EditRecipe(
        filmSim: FilmSimSettings(profileId: profileId, strength: 1.0),
        color: ColorSettings(colorChrome: colorChrome),
        detail: DetailSettings(grainStrength: grainStrength, grainSize: grainSize)
    )
}
