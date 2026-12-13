import Foundation
import KomaCore

enum CoreCommands {
    static func runList(_ args: [String]) throws -> Int32 {
        let parsed = try ParsedArguments.parse(args, valueFlags: [])
        if parsed.hasFlag("--help") {
            print(
                """
                Usage: koma-cli list <folder> [--json]

                Lists supported photos in a folder with RAW+JPEG companion detection and sidecar status.
                """
            )
            return 0
        }
        guard let folderArg = parsed.positionals.first else {
            throw CLIError.missingRequiredArgument("<folder>")
        }
        if parsed.positionals.count > 1 {
            throw CLIError.unexpectedArgument(parsed.positionals[1])
        }

        let folderURL = URL(fileURLWithPath: folderArg).standardizedFileURL
        let entries = try SidecarStore().listFolderPhotos(in: folderURL)

        if parsed.hasFlag("--json") {
            try printJSON(entries)
            return 0
        }

        if entries.isEmpty {
            print("No supported photos found.")
            return 0
        }

        for entry in entries {
            let sizeMB = Double(entry.fileSizeBytes) / (1024.0 * 1024.0)
            let pair = entry.pairedCompanion.map { " [paired: \($0)]" } ?? ""
            let edited = entry.isEdited ? " *edited*" : ""
            let props = entry.pendingProposalCount > 0 ? " (\(entry.pendingProposalCount) proposals)" : ""
            let namePad = entry.filename.padding(toLength: 24, withPad: " ", startingAt: 0)
            let typePad = entry.fileType.rawValue.padding(toLength: 6, withPad: " ", startingAt: 0)
            print(
                String(
                    format: "%@ %@ %6.2f MB  rating=%d flag=%@%@%@%@",
                    namePad,
                    typePad,
                    sizeMB,
                    entry.rating,
                    entry.flag.rawValue,
                    edited,
                    props,
                    pair
                )
            )
        }
        return 0
    }

    static func runInspect(_ args: [String]) throws -> Int32 {
        let parsed = try ParsedArguments.parse(args, valueFlags: [])
        if parsed.hasFlag("--help") {
            print(
                """
                Usage: koma-cli inspect <photo> [--json]

                Inspects camera EXIF metadata, Fujifilm MakerNotes, and active sidecar state.
                """
            )
            return 0
        }
        guard let photoArg = parsed.positionals.first else {
            throw CLIError.missingRequiredArgument("<photo>")
        }
        if parsed.positionals.count > 1 {
            throw CLIError.unexpectedArgument(parsed.positionals[1])
        }

        let photoURL = try resolveExistingFileURL(photoArg)
        let meta = try FujiExifReader.readPhotoMetadata(at: photoURL)
        let store = SidecarStore()
        let hasSidecar = store.hasSidecar(for: photoURL)
        let sidecar = try store.loadSidecar(for: photoURL)

        if parsed.hasFlag("--json") {
            struct InspectPayload: Encodable {
                let metadata: PhotoMetadata
                let hasSidecar: Bool
                let sidecar: Sidecar

                enum CodingKeys: String, CodingKey {
                    case metadata
                    case hasSidecar = "has_sidecar"
                    case sidecar
                }
            }
            try printJSON(InspectPayload(metadata: meta, hasSidecar: hasSidecar, sidecar: sidecar))
            return 0
        }

        let widthStr = meta.width.map(String.init) ?? "?"
        let heightStr = meta.height.map(String.init) ?? "?"
        print("File: \(meta.filename) (\(meta.fileType.rawValue), \(widthStr)x\(heightStr), \(formatBytes(meta.fileSizeBytes)) bytes)")

        let cam = [meta.cameraMake, meta.cameraModel].compactMap { $0 }.joined(separator: " ")
        print("Camera: \(cam.isEmpty ? "Unknown" : cam) | Lens: \(meta.lensModel ?? "Unknown")")

        let isoStr = meta.iso.map(String.init) ?? "?"
        let shutterStr = meta.shutterSpeed ?? "?"
        let apertureStr = meta.aperture.map { String(format: "%.1f", $0) } ?? "?"
        let focalStr = meta.focalLengthMm.map { String(format: "%.0f", $0) } ?? "?"
        let dateStr = meta.dateTaken ?? "?"
        print("Exposure: ISO \(isoStr) | \(shutterStr)s | f/\(apertureStr) | \(focalStr)mm | Taken: \(dateStr)")

        if let fuji = meta.fuji {
            let wbShift: String
            if let r = fuji.wbShiftR, let b = fuji.wbShiftB {
                wbShift = String(format: "R%+d B%+d", r, b)
            } else {
                wbShift = "Unknown"
            }
            let drStr = fuji.developmentDynamicRange.map(String.init) ?? fuji.dynamicRange ?? "Unknown"
            print(
                "Fuji MakerNotes: FilmMode=\(fuji.filmMode ?? "nil") | DR=\(drStr) | "
                    + "WB=\(fuji.whiteBalanceMode ?? "nil") (\(wbShift)) | "
                    + "ColorChrome=\(fuji.colorChromeEffect ?? "nil") | "
                    + "ChromeBlue=\(fuji.colorChromeFxBlue ?? "nil") | "
                    + "Grain=\(fuji.grainRoughness ?? "nil")/\(fuji.grainSize ?? "nil")"
            )
        }

        let sidecarStatus = hasSidecar ? "saved" : "none (neutral default)"
        let profileDesc = sidecar.activeRecipe.filmSim.profileId ?? "none"
        print(
            "Sidecar: \(sidecarStatus) | Rating=\(sidecar.culling.rating) Flag=\(sidecar.culling.flag.rawValue) | "
                + "Profile=\(profileDesc) | Proposals=\(sidecar.pendingProposals.count)"
        )
        return 0
    }

    static func runProfiles(_ args: [String]) throws -> Int32 {
        let parsed = try ParsedArguments.parse(args, valueFlags: [])
        if parsed.hasFlag("--help") {
            print(
                """
                Usage: koma-cli profiles [--json]

                Lists all discovered Film Simulation .cube LUT profiles from LutRegistry.
                """
            )
            return 0
        }
        if let extra = parsed.positionals.first {
            throw CLIError.unexpectedArgument(extra)
        }

        let registry = LutRegistry()
        let profiles = registry.listProfiles()

        if parsed.hasFlag("--json") {
            struct ProfileJSON: Encodable {
                let profileId: String
                let name: String
                let source: LutSource
                let size: Int
                let path: String

                enum CodingKeys: String, CodingKey {
                    case profileId = "profile_id"
                    case name
                    case source
                    case size
                    case path
                }
            }
            let payload = profiles.map {
                ProfileJSON(
                    profileId: $0.profileId,
                    name: $0.name,
                    source: $0.source,
                    size: $0.size,
                    path: $0.url.path
                )
            }
            try printJSON(payload)
            return 0
        }

        for profile in profiles {
            let idPad = profile.profileId.padding(toLength: 16, withPad: " ", startingAt: 0)
            let namePad = profile.name.padding(toLength: 24, withPad: " ", startingAt: 0)
            print("\(idPad) \(namePad) \(profile.size)x\(profile.size)x\(profile.size)  [\(profile.source.rawValue)]")
        }
        return 0
    }

    static func formatBytes(_ bytes: Int) -> String {
        let formatter = NumberFormatter()
        formatter.numberStyle = .decimal
        formatter.groupingSeparator = ","
        return formatter.string(from: NSNumber(value: bytes)) ?? String(bytes)
    }
}
