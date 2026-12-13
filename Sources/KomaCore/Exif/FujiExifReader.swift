import Foundation
import ImageIO

/// Errors thrown while reading photo EXIF or Fujifilm MakerNotes metadata.
public enum FujiExifError: Error, LocalizedError, Sendable, Equatable {
    case fileNotFound(URL)
    case unreadableFile(URL, String)

    public var errorDescription: String? {
        switch self {
        case .fileNotFound(let url):
            return "Photo file not found: \(url.path)"
        case .unreadableFile(let url, let reason):
            return "Unable to read metadata from \(url.path): \(reason)"
        }
    }
}

/// Pure-Swift EXIF and Fujifilm MakerNotes reader for `.RAF`, `.JPG`, TIFF, and raster photos.
///
/// Uses `ImageIO` for standard EXIF and image dimensions, and a zero-dependency binary
/// JPEG APP1 / TIFF / ExifIFD / Fujifilm MakerNote IFD parser for Fujifilm-specific tags.
public enum FujiExifReader: Sendable {
    // MARK: - Fujifilm MakerNote Lookup Tables (ExifTool specification, matching fuji_exif.py)

    private static let fujiFilmModes: [Int: String] = [
        0x000: "Provia/Standard",
        0x100: "Studio Portrait",
        0x110: "Studio Portrait Enhanced Saturation",
        0x120: "Astia/Soft",
        0x130: "Studio Portrait Increased Sharpness",
        0x200: "Velvia/Vivid",
        0x300: "Studio Portrait Ex",
        0x400: "Velvia",
        0x500: "Pro Neg. Std",
        0x501: "Pro Neg. Hi",
        0x600: "Classic Chrome",
        0x700: "Eterna/Cinema",
        0x800: "Classic Neg",
        0x900: "Eterna Bleach Bypass",
        0xA00: "Nostalgic Neg",
        0xB00: "Reala Ace",
    ]

    private static let fujiBWModes: [Int: String] = [
        0x300: "Monochrome",
        0x301: "Monochrome + R Filter",
        0x302: "Monochrome + Ye Filter",
        0x303: "Monochrome + G Filter",
        0x310: "Sepia",
        0x500: "Acros",
        0x501: "Acros + R Filter",
        0x502: "Acros + Ye Filter",
        0x503: "Acros + G Filter",
    ]

    private static let fujiSaturationModes: [Int: String] = [
        0x000: "Normal",
        0x080: "Medium High",
        0x100: "High",
        0x180: "Medium Low",
        0x200: "Low",
        0x300: "Monochrome",
        0x301: "Monochrome + R Filter",
        0x302: "Monochrome + Ye Filter",
        0x303: "Monochrome + G Filter",
        0x310: "Sepia",
        0x400: "Low 2",
        0x4C0: "High 2",
        0x4E0: "High 3",
        0x500: "Acros",
        0x501: "Acros + R Filter",
        0x502: "Acros + Ye Filter",
        0x503: "Acros + G Filter",
        0x0C0: "Very High",
        0x1C0: "Very Low",
    ]

    private static let fujiWBModes: [Int: String] = [
        0x000: "Auto",
        0x001: "Auto (White Priority)",
        0x002: "Auto (Ambience Priority)",
        0x100: "Daylight",
        0x200: "Cloudy",
        0x300: "Daylight Fluorescent",
        0x301: "Day White Fluorescent",
        0x302: "White Fluorescent",
        0x303: "Warm White Fluorescent",
        0x304: "Living Room Warm White Fluorescent",
        0x400: "Incandescent",
        0x500: "Flash",
        0x600: "Underwater",
        0xF00: "Custom",
        0xF01: "Custom2",
        0xF02: "Custom3",
        0xF03: "Custom4",
        0xF04: "Custom5",
        0xFF0: "Kelvin",
    ]

    private static let fujiDynamicRange: [Int: String] = [
        1: "Standard",
        3: "Wide",
    ]

    private static let fujiStrengthMap: [Int: String] = [
        0: "Off",
        32: "Weak",
        64: "Strong",
    ]

    private static let fujiGrainSizeMap: [Int: String] = [
        0: "Off",
        16: "Small",
        32: "Large",
    ]

    private static let fujiSharpnessMap: [Int: String] = [
        0x000: "-4 (softest)",
        0x001: "-3 (very soft)",
        0x002: "-2 (soft)",
        0x003: "0 (normal)",
        0x004: "+2 (hard)",
        0x005: "+3 (very hard)",
        0x006: "+4 (hardest)",
        0x082: "-1 (medium soft)",
        0x084: "+1 (medium hard)",
    ]

    private static let fujiNoiseReductionMap: [Int: String] = [
        0x040: "Low",
        0x080: "Normal",
        0x100: "n/a",
        0x180: "Medium High",
        0x200: "High",
        0x280: "Medium Weak",
        0x2C0: "Weak",
        0x2E0: "Weakest",
    ]

    private static let rafMagic = Data("FUJIFILMCCD-RAW".utf8)
    private static let exifHeader = Data([0x45, 0x78, 0x69, 0x66, 0x00, 0x00]) // "Exif\0\0"
    private static let fujiMakerNoteMagic = Data("FUJIFILM".utf8)

    // MARK: - Public API

    /// Extract the embedded JPEG preview (containing full EXIF + Fujifilm MakerNotes)
    /// from a Fujifilm `.RAF` file without mutating or loading the entire file.
    public static func extractRAFEmbeddedJPEG(from url: URL) -> Data? {
        guard let handle = try? FileHandle(forReadingFrom: url) else {
            return nil
        }
        defer { try? handle.close() }

        guard let header = try? handle.read(upToCount: 96), header.count >= 92 else {
            return nil
        }
        guard header.prefix(rafMagic.count) == rafMagic else {
            return nil
        }

        let slice = BinarySlice(header)
        guard let jpegOffset = slice.u32(at: 84, littleEndian: false),
              let jpegLength = slice.u32(at: 88, littleEndian: false),
              jpegOffset > 0,
              jpegLength >= 2
        else {
            return nil
        }

        do {
            try handle.seek(toOffset: UInt64(jpegOffset))
            guard let data = try handle.read(upToCount: Int(jpegLength)),
                  data.count >= 2
            else {
                return nil
            }
            let start = data.startIndex
            guard data[start] == 0xFF && data[start + 1] == 0xD8 else {
                return nil
            }
            return data
        } catch {
            return nil
        }
    }

    /// Read standard EXIF metadata and Fujifilm MakerNotes for a photo without mutating it.
    public static func readPhotoMetadata(at url: URL) throws -> PhotoMetadata {
        let resolvedURL = url.standardizedFileURL.resolvingSymlinksInPath()
        let path = resolvedURL.path

        guard FileManager.default.fileExists(atPath: path) else {
            throw FujiExifError.fileNotFound(resolvedURL)
        }

        let fileSizeBytes: Int
        do {
            let attrs = try FileManager.default.attributesOfItem(atPath: path)
            fileSizeBytes = (attrs[.size] as? NSNumber)?.intValue ?? 0
        } catch {
            throw FujiExifError.unreadableFile(resolvedURL, error.localizedDescription)
        }

        let rawExt = resolvedURL.pathExtension
        let ext = rawExt.isEmpty ? "" : ".\(rawExt.lowercased())"
        let isRaw = KomaImageFormat.isRawFile(resolvedURL)
        let fileType: PhotoFileType = isRaw ? .raw : .raster

        // Extract RAF embedded JPEG once if this is a Fujifilm .RAF
        let rafEmbeddedJPEG: Data? = (ext == ".raf") ? extractRAFEmbeddedJPEG(from: resolvedURL) : nil

        // 1. Standard EXIF + pixel dimensions via ImageIO
        var standard = readImageIOProperties(at: resolvedURL)
        if let embedded = rafEmbeddedJPEG, standard.isMissingExif {
            let embeddedStandard = readImageIOProperties(fromData: embedded)
            standard.mergeMissing(from: embeddedStandard)
        }

        // 2. Pure-Swift binary TIFF / ExifIFD / Fujifilm MakerNotes parsing
        let tiffData: Data?
        if let embedded = rafEmbeddedJPEG {
            tiffData = extractExifTIFFFromJPEGData(embedded)
        } else if ext == ".jpg" || ext == ".jpeg" {
            tiffData = extractExifTIFFFromJPEGFile(at: resolvedURL)
        } else if ext == ".tif" || ext == ".tiff" || ext == ".dng" {
            tiffData = try? Data(contentsOf: resolvedURL, options: .mappedIfSafe)
        } else {
            tiffData = nil
        }

        let fuji: FujiMakerNotes?
        if let tiffData {
            fuji = parseFujiMakerNotes(fromTIFFData: tiffData)
        } else {
            fuji = nil
        }

        // Apply orientation swap for RAW files with 90/270-degree orientation tags (5, 6, 7, 8)
        // so reported dimensions match oriented RAW decode (matching rawpy / test_fuji_exif.py).
        let orientation = standard.orientation
        var width = standard.width
        var height = standard.height
        if isRaw, let w = width, let h = height, (5...8).contains(orientation) {
            width = h
            height = w
        }

        return PhotoMetadata(
            filePath: resolvedURL.path,
            filename: resolvedURL.lastPathComponent,
            fileType: fileType,
            fileExtension: ext,
            fileSizeBytes: fileSizeBytes,
            width: width,
            height: height,
            cameraMake: standard.cameraMake,
            cameraModel: standard.cameraModel,
            lensModel: standard.lensModel,
            iso: standard.iso,
            shutterSpeed: standard.shutterSpeed,
            aperture: standard.aperture,
            focalLengthMm: standard.focalLengthMm,
            dateTaken: standard.dateTaken,
            orientation: orientation,
            fuji: fuji
        )
    }

    /// Parse Fujifilm MakerNotes from in-memory JPEG bytes (locates APP1 Exif segment).
    public static func parseFujiMakerNotes(fromJPEGData jpegData: Data) -> FujiMakerNotes? {
        guard let tiffData = extractExifTIFFFromJPEGData(jpegData) else {
            return nil
        }
        return parseFujiMakerNotes(fromTIFFData: tiffData)
    }

    /// Parse Fujifilm MakerNotes from a TIFF byte buffer (starting with `"II"` or `"MM"`).
    public static func parseFujiMakerNotes(fromTIFFData tiffData: Data) -> FujiMakerNotes? {
        let tiff = BinarySlice(tiffData)
        guard tiff.count >= 8 else { return nil }

        guard let b0 = tiff.u8(at: 0), let b1 = tiff.u8(at: 1) else { return nil }
        let littleEndian: Bool
        if b0 == 0x49 && b1 == 0x49 {
            littleEndian = true
        } else if b0 == 0x4D && b1 == 0x4D {
            littleEndian = false
        } else {
            return nil
        }

        guard tiff.u16(at: 2, littleEndian: littleEndian) == 42 else { return nil }
        guard let ifd0Offset = tiff.u32(at: 4, littleEndian: littleEndian) else { return nil }

        let ifd0Entries = parseIFD(in: tiff, offset: Int(ifd0Offset), littleEndian: littleEndian)
        guard let exifPointerEntry = ifd0Entries[0x8769],
              let exifIFDOffset = exifPointerEntry.firstUInt32(in: tiff, littleEndian: littleEndian)
        else {
            return nil
        }

        let exifEntries = parseIFD(in: tiff, offset: Int(exifIFDOffset), littleEndian: littleEndian)
        guard let makerNoteEntry = exifEntries[0x927C],
              let makerNoteData = makerNoteEntry.rawBytes(in: tiff, littleEndian: littleEndian)
        else {
            return nil
        }

        return parseFujiMakerNotes(fromMakerNoteData: makerNoteData)
    }

    /// Parse Fujifilm MakerNotes directly from the Exif `MakerNote` (tag `0x927C`) payload.
    ///
    /// Fujifilm MakerNotes begin with `"FUJIFILM"` (8 bytes) followed by a 4-byte little-endian
    /// IFD offset relative to the start of the MakerNote payload (NOT the TIFF header).
    public static func parseFujiMakerNotes(fromMakerNoteData makerNoteData: Data) -> FujiMakerNotes? {
        let mn = BinarySlice(makerNoteData)
        guard mn.count >= 12 else { return nil }
        guard let prefix = mn.subdata(offset: 0, length: 8), prefix == fujiMakerNoteMagic else {
            return nil
        }

        guard let ifdOffset = mn.u32(at: 8, littleEndian: true) else { return nil }
        let entries = parseIFD(in: mn, offset: Int(ifdOffset), littleEndian: true)
        guard !entries.isEmpty else { return nil }

        var rawTags: [String: String] = [:]
        rawTags.reserveCapacity(entries.count)
        for tag in entries.keys.sorted() {
            if let entry = entries[tag] {
                let key = String(format: "0x%04X", tag)
                rawTags[key] = entry.formattedValue(in: mn, littleEndian: true)
            }
        }

        // Tag 0x1401 (FilmMode) & Tag 0x1003 (Saturation — also encodes Monochrome / Acros)
        let filmModeRaw = entries[0x1401]?.firstInt(in: mn, littleEndian: true)
        let satEntry = entries[0x1003]
        let satRaw = satEntry?.firstInt(in: mn, littleEndian: true)

        let filmMode: String?
        if let satRaw, let bwMode = fujiBWModes[satRaw] {
            filmMode = bwMode
        } else if let filmModeRaw {
            filmMode = fujiFilmModes[filmModeRaw] ?? String(format: "Unknown (0x%04X)", filmModeRaw)
        } else {
            filmMode = nil
        }

        // Tag 0x1400 (DynamicRange) & Tag 0x1403 (DevelopmentDynamicRange)
        let drRaw = entries[0x1400]?.firstInt(in: mn, littleEndian: true)
        let dynamicRange = drRaw.flatMap { fujiDynamicRange[$0] }
        let devDynamicRange = entries[0x1403]?.firstInt(in: mn, littleEndian: true)

        // Tag 0x1040 (ShadowTone) & Tag 0x1041 (HighlightTone): signed int32 / -16.0
        let shadowTone: Double? = entries[0x1040]?.firstSignedInt32(in: mn, littleEndian: true).map {
            normalizeZero(roundToPlaces(Double($0) / -16.0, places: 2))
        }
        let highlightTone: Double? = entries[0x1041]?.firstSignedInt32(in: mn, littleEndian: true).map {
            normalizeZero(roundToPlaces(Double($0) / -16.0, places: 2))
        }

        // Tag 0x1002 (WhiteBalance) & Tag 0x100A (WhiteBalanceFineTune: signed32 [R, B] / 20)
        let wbRaw = entries[0x1002]?.firstInt(in: mn, littleEndian: true)
        let wbMode: String? = wbRaw.map { fujiWBModes[$0] ?? String($0) }

        var wbShiftR: Int?
        var wbShiftB: Int?
        if let wbFT = entries[0x100A]?.signedInt32Array(in: mn, littleEndian: true), wbFT.count >= 2 {
            wbShiftR = Int((Double(wbFT[0]) / 20.0).rounded())
            wbShiftB = Int((Double(wbFT[1]) / 20.0).rounded())
        }

        // Tag 0x1047 (GrainRoughness) & Tag 0x104C (GrainSize)
        let grainRoughness = entries[0x1047]?.firstInt(in: mn, littleEndian: true).flatMap {
            fujiStrengthMap[$0]
        }
        let grainSize = entries[0x104C]?.firstInt(in: mn, littleEndian: true).flatMap {
            fujiGrainSizeMap[$0]
        }

        // Tag 0x1048 (ColorChromeEffect) & Tag 0x104E (ColorChromeFXBlue)
        let colorChromeEffect = entries[0x1048]?.firstInt(in: mn, littleEndian: true).flatMap {
            fujiStrengthMap[$0]
        }
        let colorChromeFxBlue = entries[0x104E]?.firstInt(in: mn, littleEndian: true).flatMap {
            fujiStrengthMap[$0]
        }

        // Tag 0x1003 (Saturation), Tag 0x1001 (Sharpness), Tag 0x100B (NoiseReduction)
        let saturationMode: String? = satRaw.map { fujiSaturationModes[$0] ?? String($0) }
        let sharpness: String? = entries[0x1001]?.firstInt(in: mn, littleEndian: true).map {
            fujiSharpnessMap[$0] ?? String($0)
        }
        let noiseReduction: String? = entries[0x100B]?.firstInt(in: mn, littleEndian: true).map {
            fujiNoiseReductionMap[$0] ?? String($0)
        }

        return FujiMakerNotes(
            filmMode: filmMode,
            filmModeRaw: filmModeRaw,
            dynamicRange: dynamicRange,
            developmentDynamicRange: devDynamicRange,
            highlightTone: highlightTone,
            shadowTone: shadowTone,
            saturationMode: saturationMode,
            whiteBalanceMode: wbMode,
            wbShiftR: wbShiftR,
            wbShiftB: wbShiftB,
            grainRoughness: grainRoughness,
            grainSize: grainSize,
            colorChromeEffect: colorChromeEffect,
            colorChromeFxBlue: colorChromeFxBlue,
            sharpness: sharpness,
            noiseReduction: noiseReduction,
            rawTags: rawTags
        )
    }

    // MARK: - Exposure Time Formatting

    /// Format an exposure duration in seconds as a photography shutter speed string (e.g. `"1/250"`, `"2"`).
    public static func formatExposureTime(_ seconds: Double) -> String? {
        guard seconds.isFinite && seconds > 0 else { return nil }
        if seconds < 1.0 {
            let reciprocal = 1.0 / seconds
            let roundedRecip = Int(reciprocal.rounded())
            if roundedRecip >= 1 {
                let approx = 1.0 / Double(roundedRecip)
                if abs(approx - seconds) / seconds < 0.02 || seconds < 0.1 {
                    return "1/\(roundedRecip)"
                }
            }
            return trimTrailingZeros(String(format: "%.2f", seconds))
        }
        if abs(seconds - seconds.rounded()) < 0.01 {
            return String(Int(seconds.rounded()))
        }
        return trimTrailingZeros(String(format: "%.2f", seconds))
    }

    // MARK: - ImageIO Standard EXIF Reader

    private struct StandardExifProperties {
        var width: Int?
        var height: Int?
        var cameraMake: String?
        var cameraModel: String?
        var lensModel: String?
        var iso: Int?
        var shutterSpeed: String?
        var aperture: Double?
        var focalLengthMm: Double?
        var dateTaken: String?
        var orientation: Int = 1

        var isMissingExif: Bool {
            cameraMake == nil && cameraModel == nil && iso == nil && width == nil
        }

        mutating func mergeMissing(from other: StandardExifProperties) {
            if width == nil { width = other.width }
            if height == nil { height = other.height }
            if cameraMake == nil { cameraMake = other.cameraMake }
            if cameraModel == nil { cameraModel = other.cameraModel }
            if lensModel == nil { lensModel = other.lensModel }
            if iso == nil { iso = other.iso }
            if shutterSpeed == nil { shutterSpeed = other.shutterSpeed }
            if aperture == nil { aperture = other.aperture }
            if focalLengthMm == nil { focalLengthMm = other.focalLengthMm }
            if dateTaken == nil { dateTaken = other.dateTaken }
            if orientation == 1 && other.orientation != 1 { orientation = other.orientation }
        }
    }

    private static func readImageIOProperties(at url: URL) -> StandardExifProperties {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil) else {
            return StandardExifProperties()
        }
        return extractImageIOProperties(from: source)
    }

    private static func readImageIOProperties(fromData data: Data) -> StandardExifProperties {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil) else {
            return StandardExifProperties()
        }
        return extractImageIOProperties(from: source)
    }

    private static func extractImageIOProperties(from source: CGImageSource) -> StandardExifProperties {
        guard let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any] else {
            return StandardExifProperties()
        }

        let tiff = props[kCGImagePropertyTIFFDictionary] as? [CFString: Any] ?? [:]
        let exif = props[kCGImagePropertyExifDictionary] as? [CFString: Any] ?? [:]

        var result = StandardExifProperties()
        result.width = (props[kCGImagePropertyPixelWidth] as? NSNumber)?.intValue
        result.height = (props[kCGImagePropertyPixelHeight] as? NSNumber)?.intValue

        result.cameraMake = trimmedString(tiff[kCGImagePropertyTIFFMake])
        result.cameraModel = trimmedString(tiff[kCGImagePropertyTIFFModel])
        result.lensModel = trimmedString(exif[kCGImagePropertyExifLensModel])

        if let isoArray = exif[kCGImagePropertyExifISOSpeedRatings] as? [NSNumber], let first = isoArray.first {
            result.iso = first.intValue
        } else if let isoNum = exif[kCGImagePropertyExifISOSpeedRatings] as? NSNumber {
            result.iso = isoNum.intValue
        }

        if let expNum = exif[kCGImagePropertyExifExposureTime] as? NSNumber {
            result.shutterSpeed = formatExposureTime(expNum.doubleValue)
        }

        if let fNum = exif[kCGImagePropertyExifFNumber] as? NSNumber {
            result.aperture = roundToPlaces(fNum.doubleValue, places: 2)
        }

        if let flNum = exif[kCGImagePropertyExifFocalLength] as? NSNumber {
            result.focalLengthMm = roundToPlaces(flNum.doubleValue, places: 1)
        }

        result.dateTaken =
            trimmedString(exif[kCGImagePropertyExifDateTimeOriginal])
            ?? trimmedString(tiff[kCGImagePropertyTIFFDateTime])

        let orientCandidate =
            (props[kCGImagePropertyOrientation] as? NSNumber)?.intValue
            ?? (tiff[kCGImagePropertyTIFFOrientation] as? NSNumber)?.intValue
            ?? 1
        result.orientation = (1...8).contains(orientCandidate) ? orientCandidate : 1

        return result
    }

    // MARK: - JPEG APP1 Scanner

    /// Locate APP1 (`0xFFE1`) `"Exif\0\0"` in an in-memory JPEG and return the TIFF payload.
    private static func extractExifTIFFFromJPEGData(_ data: Data) -> Data? {
        let slice = BinarySlice(data)
        guard slice.count >= 4, slice.u8(at: 0) == 0xFF, slice.u8(at: 1) == 0xD8 else {
            return nil
        }

        var pos = 2
        while pos < slice.count {
            guard let byte = slice.u8(at: pos) else { break }
            if byte != 0xFF {
                break
            }
            // Skip fill 0xFF bytes
            while pos < slice.count, slice.u8(at: pos) == 0xFF {
                pos += 1
            }
            guard let marker = slice.u8(at: pos) else { break }
            pos += 1

            // EOI or SOS terminates metadata header section
            if marker == 0xD9 || marker == 0xDA {
                break
            }
            // Standalone markers without length
            if marker == 0x01 || (0xD0...0xD8).contains(marker) {
                continue
            }

            guard let segmentLen = slice.u16(at: pos, littleEndian: false), segmentLen >= 2 else {
                break
            }
            let payloadOffset = pos + 2
            let payloadLength = Int(segmentLen) - 2
            guard payloadOffset + payloadLength <= slice.count else { break }

            if marker == 0xE1, payloadLength > exifHeader.count,
               let headerBytes = slice.subdata(offset: payloadOffset, length: exifHeader.count),
               headerBytes == exifHeader
            {
                return slice.subdata(
                    offset: payloadOffset + exifHeader.count,
                    length: payloadLength - exifHeader.count
                )
            }

            pos += Int(segmentLen)
        }
        return nil
    }

    /// Stream-scan JPEG segments from disk without reading the full pixel payload.
    private static func extractExifTIFFFromJPEGFile(at url: URL) -> Data? {
        guard let handle = try? FileHandle(forReadingFrom: url) else {
            return nil
        }
        defer { try? handle.close() }

        guard let soi = try? handle.read(upToCount: 2),
              soi.count == 2,
              soi[soi.startIndex] == 0xFF,
              soi[soi.startIndex + 1] == 0xD8
        else {
            return nil
        }

        while true {
            guard let markerStart = try? handle.read(upToCount: 1), markerStart.count == 1 else {
                return nil
            }
            var byte = markerStart[markerStart.startIndex]
            if byte != 0xFF {
                return nil
            }
            while byte == 0xFF {
                guard let next = try? handle.read(upToCount: 1), next.count == 1 else {
                    return nil
                }
                byte = next[next.startIndex]
            }

            let marker = byte
            if marker == 0xD9 || marker == 0xDA {
                return nil
            }
            if marker == 0x01 || (0xD0...0xD8).contains(marker) {
                continue
            }

            guard let lenBytes = try? handle.read(upToCount: 2), lenBytes.count == 2 else {
                return nil
            }
            let segmentLen = (UInt16(lenBytes[lenBytes.startIndex]) << 8)
                | UInt16(lenBytes[lenBytes.startIndex + 1])
            guard segmentLen >= 2 else { return nil }
            let payloadLength = Int(segmentLen) - 2

            if marker == 0xE1, payloadLength > exifHeader.count {
                guard let payload = try? handle.read(upToCount: payloadLength),
                      payload.count == payloadLength
                else {
                    return nil
                }
                if payload.prefix(exifHeader.count) == exifHeader {
                    return Data(payload.dropFirst(exifHeader.count))
                }
            } else if payloadLength > 0 {
                do {
                    let current = try handle.offset()
                    try handle.seek(toOffset: current + UInt64(payloadLength))
                } catch {
                    return nil
                }
            }
        }
    }

    // MARK: - Pure-Swift TIFF IFD Parser

    private struct IFDEntry {
        let tag: UInt16
        let fieldType: UInt16
        let count: UInt32
        let inlineOffset: Int // Offset of the 4-byte value/offset slot inside the buffer

        private var typeByteSize: Int? {
            switch fieldType {
            case 1, 2, 6, 7: return 1 // BYTE, ASCII, SBYTE, UNDEFINED
            case 3, 8: return 2       // SHORT, SSHORT
            case 4, 9, 11: return 4   // LONG, SLONG, FLOAT
            case 5, 10, 12: return 8  // RATIONAL, SRATIONAL, DOUBLE
            default: return nil
            }
        }

        private func valueByteRange(in slice: BinarySlice, littleEndian: Bool) -> (offset: Int, length: Int)? {
            guard let elemSize = typeByteSize else { return nil }
            let totalLength = Int(count) * elemSize
            guard totalLength >= 0 else { return nil }
            if totalLength <= 4 {
                guard inlineOffset + totalLength <= slice.count else { return nil }
                return (inlineOffset, totalLength)
            }
            guard let dataOffset = slice.u32(at: inlineOffset, littleEndian: littleEndian) else {
                return nil
            }
            let off = Int(dataOffset)
            guard off >= 0, off + totalLength <= slice.count else { return nil }
            return (off, totalLength)
        }

        func rawBytes(in slice: BinarySlice, littleEndian: Bool) -> Data? {
            guard let range = valueByteRange(in: slice, littleEndian: littleEndian) else { return nil }
            return slice.subdata(offset: range.offset, length: range.length)
        }

        func firstUInt32(in slice: BinarySlice, littleEndian: Bool) -> UInt32? {
            guard count >= 1, let range = valueByteRange(in: slice, littleEndian: littleEndian) else {
                return nil
            }
            switch fieldType {
            case 3:
                return slice.u16(at: range.offset, littleEndian: littleEndian).map(UInt32.init)
            case 4:
                return slice.u32(at: range.offset, littleEndian: littleEndian)
            default:
                return nil
            }
        }

        func firstInt(in slice: BinarySlice, littleEndian: Bool) -> Int? {
            guard count >= 1, let range = valueByteRange(in: slice, littleEndian: littleEndian) else {
                return nil
            }
            switch fieldType {
            case 1, 7:
                return slice.u8(at: range.offset).map(Int.init)
            case 3:
                return slice.u16(at: range.offset, littleEndian: littleEndian).map(Int.init)
            case 4:
                return slice.u32(at: range.offset, littleEndian: littleEndian).map(Int.init)
            case 6:
                return slice.u8(at: range.offset).map { Int(Int8(bitPattern: $0)) }
            case 8:
                return slice.i16(at: range.offset, littleEndian: littleEndian).map(Int.init)
            case 9:
                return slice.i32(at: range.offset, littleEndian: littleEndian).map(Int.init)
            case 5:
                guard let num = slice.u32(at: range.offset, littleEndian: littleEndian),
                      let den = slice.u32(at: range.offset + 4, littleEndian: littleEndian),
                      den != 0
                else { return nil }
                return Int((Double(num) / Double(den)).rounded())
            case 10:
                guard let num = slice.i32(at: range.offset, littleEndian: littleEndian),
                      let den = slice.i32(at: range.offset + 4, littleEndian: littleEndian),
                      den != 0
                else { return nil }
                return Int((Double(num) / Double(den)).rounded())
            default:
                return nil
            }
        }

        func firstSignedInt32(in slice: BinarySlice, littleEndian: Bool) -> Int32? {
            guard count >= 1, let range = valueByteRange(in: slice, littleEndian: littleEndian) else {
                return nil
            }
            switch fieldType {
            case 9:
                return slice.i32(at: range.offset, littleEndian: littleEndian)
            case 4:
                return slice.u32(at: range.offset, littleEndian: littleEndian).map { Int32(bitPattern: $0) }
            case 8:
                return slice.i16(at: range.offset, littleEndian: littleEndian).map(Int32.init)
            case 3:
                return slice.u16(at: range.offset, littleEndian: littleEndian).map { Int32(Int16(bitPattern: $0)) }
            default:
                return nil
            }
        }

        func signedInt32Array(in slice: BinarySlice, littleEndian: Bool) -> [Int32] {
            guard count > 0, let range = valueByteRange(in: slice, littleEndian: littleEndian) else {
                return []
            }
            let n = Int(count)
            var result: [Int32] = []
            result.reserveCapacity(n)
            switch fieldType {
            case 9:
                for i in 0..<n {
                    if let v = slice.i32(at: range.offset + i * 4, littleEndian: littleEndian) {
                        result.append(v)
                    }
                }
            case 4:
                for i in 0..<n {
                    if let v = slice.u32(at: range.offset + i * 4, littleEndian: littleEndian) {
                        result.append(Int32(bitPattern: v))
                    }
                }
            case 8:
                for i in 0..<n {
                    if let v = slice.i16(at: range.offset + i * 2, littleEndian: littleEndian) {
                        result.append(Int32(v))
                    }
                }
            case 3:
                for i in 0..<n {
                    if let v = slice.u16(at: range.offset + i * 2, littleEndian: littleEndian) {
                        result.append(Int32(Int16(bitPattern: v)))
                    }
                }
            default:
                break
            }
            return result
        }

        func formattedValue(in slice: BinarySlice, littleEndian: Bool) -> String {
            guard let range = valueByteRange(in: slice, littleEndian: littleEndian) else {
                return ""
            }
            let n = Int(count)
            switch fieldType {
            case 2: // ASCII
                guard let raw = slice.subdata(offset: range.offset, length: range.length) else {
                    return ""
                }
                let trimmed = raw.prefix { $0 != 0 }
                return (String(data: trimmed, encoding: .utf8) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            case 3: // SHORT
                let vals = (0..<min(n, 16)).compactMap {
                    slice.u16(at: range.offset + $0 * 2, littleEndian: littleEndian).map(String.init)
                }
                return vals.count == 1 ? vals[0] : "[\(vals.joined(separator: ", "))]"
            case 4: // LONG
                let vals = (0..<min(n, 16)).compactMap {
                    slice.u32(at: range.offset + $0 * 4, littleEndian: littleEndian).map(String.init)
                }
                return vals.count == 1 ? vals[0] : "[\(vals.joined(separator: ", "))]"
            case 8: // SSHORT
                let vals = (0..<min(n, 16)).compactMap {
                    slice.i16(at: range.offset + $0 * 2, littleEndian: littleEndian).map(String.init)
                }
                return vals.count == 1 ? vals[0] : "[\(vals.joined(separator: ", "))]"
            case 9: // SLONG
                let vals = (0..<min(n, 16)).compactMap {
                    slice.i32(at: range.offset + $0 * 4, littleEndian: littleEndian).map(String.init)
                }
                return vals.count == 1 ? vals[0] : "[\(vals.joined(separator: ", "))]"
            case 5: // RATIONAL
                let vals = (0..<min(n, 8)).compactMap { i -> String? in
                    guard let num = slice.u32(at: range.offset + i * 8, littleEndian: littleEndian),
                          let den = slice.u32(at: range.offset + i * 8 + 4, littleEndian: littleEndian)
                    else { return nil }
                    return "\(num)/\(den)"
                }
                return vals.count == 1 ? vals[0] : "[\(vals.joined(separator: ", "))]"
            case 10: // SRATIONAL
                let vals = (0..<min(n, 8)).compactMap { i -> String? in
                    guard let num = slice.i32(at: range.offset + i * 8, littleEndian: littleEndian),
                          let den = slice.i32(at: range.offset + i * 8 + 4, littleEndian: littleEndian)
                    else { return nil }
                    return "\(num)/\(den)"
                }
                return vals.count == 1 ? vals[0] : "[\(vals.joined(separator: ", "))]"
            case 1, 7: // BYTE / UNDEFINED
                guard let raw = slice.subdata(offset: range.offset, length: min(range.length, 32)) else {
                    return ""
                }
                if raw.allSatisfy({ $0 >= 0x20 && $0 <= 0x7E }), let text = String(data: raw, encoding: .ascii) {
                    return text
                }
                return raw.map { String(format: "%02X", $0) }.joined(separator: " ")
            default:
                return ""
            }
        }
    }

    private static func parseIFD(
        in slice: BinarySlice,
        offset: Int,
        littleEndian: Bool
    ) -> [UInt16: IFDEntry] {
        guard offset >= 0, let entryCount = slice.u16(at: offset, littleEndian: littleEndian) else {
            return [:]
        }
        var entries: [UInt16: IFDEntry] = [:]
        entries.reserveCapacity(Int(entryCount))

        let entriesStart = offset + 2
        for i in 0..<Int(entryCount) {
            let entryPos = entriesStart + i * 12
            guard entryPos + 12 <= slice.count else { break }
            guard let tag = slice.u16(at: entryPos, littleEndian: littleEndian),
                  let fieldType = slice.u16(at: entryPos + 2, littleEndian: littleEndian),
                  let count = slice.u32(at: entryPos + 4, littleEndian: littleEndian)
            else {
                break
            }
            entries[tag] = IFDEntry(
                tag: tag,
                fieldType: fieldType,
                count: count,
                inlineOffset: entryPos + 8
            )
        }
        return entries
    }

    // MARK: - Safe Binary Helper

    private struct BinarySlice {
        let data: Data
        let base: Int
        let count: Int

        init(_ data: Data) {
            self.data = data
            self.base = data.startIndex
            self.count = data.count
        }

        func u8(at offset: Int) -> UInt8? {
            guard offset >= 0, offset < count else { return nil }
            return data[base + offset]
        }

        func u16(at offset: Int, littleEndian: Bool) -> UInt16? {
            guard offset >= 0, offset + 2 <= count else { return nil }
            let b0 = UInt16(data[base + offset])
            let b1 = UInt16(data[base + offset + 1])
            return littleEndian ? (b0 | (b1 << 8)) : ((b0 << 8) | b1)
        }

        func i16(at offset: Int, littleEndian: Bool) -> Int16? {
            u16(at: offset, littleEndian: littleEndian).map { Int16(bitPattern: $0) }
        }

        func u32(at offset: Int, littleEndian: Bool) -> UInt32? {
            guard offset >= 0, offset + 4 <= count else { return nil }
            let b0 = UInt32(data[base + offset])
            let b1 = UInt32(data[base + offset + 1])
            let b2 = UInt32(data[base + offset + 2])
            let b3 = UInt32(data[base + offset + 3])
            if littleEndian {
                return b0 | (b1 << 8) | (b2 << 16) | (b3 << 24)
            } else {
                return (b0 << 24) | (b1 << 16) | (b2 << 8) | b3
            }
        }

        func i32(at offset: Int, littleEndian: Bool) -> Int32? {
            u32(at: offset, littleEndian: littleEndian).map { Int32(bitPattern: $0) }
        }

        func subdata(offset: Int, length: Int) -> Data? {
            guard offset >= 0, length >= 0, offset + length <= count else { return nil }
            return Data(data[(base + offset)..<(base + offset + length)])
        }
    }

    // MARK: - Formatting Helpers

    private static func trimmedString(_ value: Any?) -> String? {
        guard let str = value as? String else { return nil }
        let trimmed = str.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    private static func roundToPlaces(_ value: Double, places: Int) -> Double {
        let factor = pow(10.0, Double(places))
        return (value * factor).rounded() / factor
    }

    private static func normalizeZero(_ value: Double) -> Double {
        value == 0.0 ? 0.0 : value
    }

    private static func trimTrailingZeros(_ text: String) -> String {
        guard text.contains(".") else { return text }
        var out = text
        while out.last == "0" {
            out.removeLast()
        }
        if out.last == "." {
            out.removeLast()
        }
        return out
    }
}
