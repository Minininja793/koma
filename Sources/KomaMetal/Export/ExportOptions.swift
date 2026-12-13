import Foundation
import UniformTypeIdentifiers

/// Supported export file formats for `ImageExporter`.
public enum ExportFormat: String, CaseIterable, Codable, Hashable, Sendable {
    case jpeg
    case png
    case tiff16
    case heic

    /// Parse common CLI/file-extension aliases (e.g. `"jpg"`, `"jpeg"`, `"png"`, `"tiff"`, `"tif"`, `"tiff16"`, `"heic"`, `"heif"`).
    public init?(alias: String) {
        switch alias.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "jpg", "jpeg":
            self = .jpeg
        case "png":
            self = .png
        case "tif", "tiff", "tiff16":
            self = .tiff16
        case "heic", "heif":
            self = .heic
        default:
            return nil
        }
    }

    /// Infer an `ExportFormat` from a destination file URL's extension.
    public static func infer(from url: URL) -> ExportFormat? {
        ExportFormat(alias: url.pathExtension)
    }

    /// Uniform Type Identifier passed to `CGImageDestination`.
    public var utType: UTType {
        switch self {
        case .jpeg:
            return .jpeg
        case .png:
            return .png
        case .tiff16:
            return .tiff
        case .heic:
            return .heic
        }
    }

    /// Canonical file extension (without leading dot).
    public var fileExtension: String {
        switch self {
        case .jpeg:
            return "jpg"
        case .png:
            return "png"
        case .tiff16:
            return "tiff"
        case .heic:
            return "heic"
        }
    }

    /// Bits per color component written to disk (`16` for `.tiff16`, `8` for others).
    public var bitDepth: Int {
        switch self {
        case .tiff16:
            return 16
        case .jpeg, .png, .heic:
            return 8
        }
    }
}

/// Configuration controlling full-resolution or resized non-destructive photo export.
public struct ExportOptions: Codable, Equatable, Hashable, Sendable {
    public var format: ExportFormat
    /// Lossy compression quality in `1...100` (applies to `.jpeg` and `.heic`).
    public var quality: Int
    /// Target SDR color space (`displayP3` or `sRGB`) whose macOS ColorSync ICC profile is embedded.
    public var colorSpace: OutputColorSpace
    /// Optional maximum long edge in pixels. `nil` exports full resolution.
    public var maxLongEdge: Int?
    /// Preserve sanitized EXIF metadata (`Orientation = 1`, `Software = "Koma"`, stripped stale thumbnail).
    public var preserveExif: Bool
    /// Allow replacing an existing non-source destination file. Never permits overwriting the source file.
    public var overwrite: Bool
    /// Apply embedded lens correction during RAW decoding when supported.
    public var lensCorrection: Bool

    enum CodingKeys: String, CodingKey {
        case format
        case quality
        case colorSpace = "color_space"
        case maxLongEdge = "max_long_edge"
        case preserveExif = "preserve_exif"
        case overwrite
        case lensCorrection = "lens_correction"
    }

    public init(
        format: ExportFormat = .jpeg,
        quality: Int = 92,
        colorSpace: OutputColorSpace = .displayP3,
        maxLongEdge: Int? = nil,
        preserveExif: Bool = true,
        overwrite: Bool = false,
        lensCorrection: Bool = true
    ) {
        self.format = format
        self.quality = quality
        self.colorSpace = colorSpace
        self.maxLongEdge = maxLongEdge
        self.preserveExif = preserveExif
        self.overwrite = overwrite
        self.lensCorrection = lensCorrection
    }
}

/// Structured summary returned after a successful photo export.
public struct ExportResult: Codable, Equatable, Hashable, Sendable {
    public let sourcePath: String
    public let outputPath: String
    public let width: Int
    public let height: Int
    public let format: ExportFormat
    public let colorSpace: OutputColorSpace
    public let bitDepth: Int
    public let fileSizeBytes: Int
    public let exifPreserved: Bool
    public let iccEmbedded: Bool

    enum CodingKeys: String, CodingKey {
        case sourcePath = "source_path"
        case outputPath = "output_path"
        case width
        case height
        case format
        case colorSpace = "color_space"
        case bitDepth = "bit_depth"
        case fileSizeBytes = "file_size_bytes"
        case exifPreserved = "exif_preserved"
        case iccEmbedded = "icc_embedded"
    }

    public init(
        sourcePath: String,
        outputPath: String,
        width: Int,
        height: Int,
        format: ExportFormat,
        colorSpace: OutputColorSpace,
        bitDepth: Int,
        fileSizeBytes: Int,
        exifPreserved: Bool,
        iccEmbedded: Bool
    ) {
        self.sourcePath = sourcePath
        self.outputPath = outputPath
        self.width = width
        self.height = height
        self.format = format
        self.colorSpace = colorSpace
        self.bitDepth = bitDepth
        self.fileSizeBytes = fileSizeBytes
        self.exifPreserved = exifPreserved
        self.iccEmbedded = iccEmbedded
    }
}
