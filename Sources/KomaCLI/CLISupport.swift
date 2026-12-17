import Foundation
import KomaCore

enum CLIError: Error, LocalizedError {
    case missingCommand
    case unknownCommand(String)
    case missingValue(String)
    case invalidValue(flag: String, value: String, expected: String)
    case missingRequiredArgument(String)
    case unexpectedArgument(String)
    case fileNotFound(String)
    case refuseOverwriteSource(String)
    case outputExists(String)
    case invalidRecipeFile(String, Error)

    var errorDescription: String? {
        switch self {
        case .missingCommand:
            return "Missing subcommand. Run 'koma-cli --help' for usage."
        case let .unknownCommand(cmd):
            return "Unknown subcommand '\(cmd)'. Run 'koma-cli --help' for usage."
        case let .missingValue(flag):
            return "Missing value for option '\(flag)'."
        case let .invalidValue(flag, value, expected):
            return "Invalid value '\(value)' for '\(flag)' (expected \(expected))."
        case let .missingRequiredArgument(arg):
            return "Missing required argument: \(arg)."
        case let .unexpectedArgument(arg):
            return "Unexpected argument: '\(arg)'."
        case let .fileNotFound(path):
            return "File not found: \(path)"
        case let .refuseOverwriteSource(path):
            return "Refusing to overwrite original source image file: \(path)"
        case let .outputExists(path):
            return "Output file already exists (pass --overwrite to replace): \(path)"
        case let .invalidRecipeFile(path, err):
            return "Failed to load recipe from '\(path)': \(err.localizedDescription)"
        }
    }
}

struct ParsedArguments {
    var positionals: [String] = []
    var options: [String: String] = [:]
    var flags: Set<String> = []

    static func parse(
        _ args: [String],
        valueFlags: Set<String>,
        shortAliases: [String: String] = ["-o": "--output"]
    ) throws -> ParsedArguments {
        var result = ParsedArguments()
        var index = 0
        var afterDoubleDash = false

        while index < args.count {
            let token = args[index]

            if afterDoubleDash {
                result.positionals.append(token)
                index += 1
                continue
            }

            if token == "--" {
                afterDoubleDash = true
                index += 1
                continue
            }

            if token.hasPrefix("--"), token.count > 2 {
                if let eqIdx = token.firstIndex(of: "=") {
                    let key = String(token[..<eqIdx])
                    let val = String(token[token.index(after: eqIdx)...])
                    guard valueFlags.contains(key) else {
                        throw CLIError.unexpectedArgument(key)
                    }
                    result.options[key] = val
                    index += 1
                } else if valueFlags.contains(token) {
                    let nextIndex = index + 1
                    guard nextIndex < args.count else {
                        throw CLIError.missingValue(token)
                    }
                    result.options[token] = args[nextIndex]
                    index += 2
                } else {
                    result.flags.insert(token)
                    index += 1
                }
                continue
            }

            if let mapped = shortAliases[token] {
                if valueFlags.contains(mapped) {
                    let nextIndex = index + 1
                    guard nextIndex < args.count else {
                        throw CLIError.missingValue(token)
                    }
                    result.options[mapped] = args[nextIndex]
                    index += 2
                } else {
                    result.flags.insert(mapped)
                    index += 1
                }
                continue
            }

            if token == "-h" {
                result.flags.insert("--help")
                index += 1
                continue
            }

            if token.hasPrefix("-"), token.count > 1 {
                // Allow negative numbers as option values? Already consumed by valueFlags above;
                // reaching here means an unknown short flag.
                throw CLIError.unexpectedArgument(token)
            }

            result.positionals.append(token)
            index += 1
        }

        return result
    }

    func hasFlag(_ name: String) -> Bool {
        flags.contains(name)
    }

    func string(_ name: String) -> String? {
        options[name]
    }

    func int(_ name: String) throws -> Int? {
        guard let raw = options[name] else { return nil }
        guard let parsed = Int(raw) else {
            throw CLIError.invalidValue(flag: name, value: raw, expected: "integer")
        }
        return parsed
    }

    func double(_ name: String) throws -> Double? {
        guard let raw = options[name] else { return nil }
        guard let parsed = Double(raw), parsed.isFinite else {
            throw CLIError.invalidValue(flag: name, value: raw, expected: "number")
        }
        return parsed
    }
}

struct RecipeOverrides {
    static let valueFlags: Set<String> = [
        "--recipe",
        "--profile",
        "--profile-strength",
        "--exposure",
        "--contrast",
        "--highlights",
        "--shadows",
        "--whites",
        "--blacks",
        "--temp-shift",
        "--tint",
        "--wb-r",
        "--wb-b",
        "--color-chrome",
        "--vibrance",
        "--saturation",
        "--clarity",
        "--sharpening",
        "--grain",
    ]

    var recipePath: String?
    var applyCameraBaseline: Bool = false
    var profile: String?
    var profileStrength: Double?
    var exposure: Double?
    var contrast: Double?
    var highlights: Double?
    var shadows: Double?
    var whites: Double?
    var blacks: Double?
    var tempShift: Double?
    var tint: Double?
    var wbR: Int?
    var wbB: Int?
    var colorChrome: ColorChromeLevel?
    var vibrance: Double?
    var saturation: Double?
    var clarity: Double?
    var sharpening: Double?
    var grain: Double?

    static func parse(from parsed: ParsedArguments) throws -> RecipeOverrides {
        var o = RecipeOverrides()
        o.recipePath = parsed.string("--recipe")
        o.applyCameraBaseline = parsed.hasFlag("--apply-camera-baseline")
        o.profile = parsed.string("--profile")
        o.profileStrength = try parsed.double("--profile-strength")
        o.exposure = try parsed.double("--exposure")
        o.contrast = try parsed.double("--contrast")
        o.highlights = try parsed.double("--highlights")
        o.shadows = try parsed.double("--shadows")
        o.whites = try parsed.double("--whites")
        o.blacks = try parsed.double("--blacks")
        o.tempShift = try parsed.double("--temp-shift")
        o.tint = try parsed.double("--tint")
        o.wbR = try parsed.int("--wb-r")
        o.wbB = try parsed.int("--wb-b")
        if let rawChrome = parsed.string("--color-chrome") {
            guard let level = ColorChromeLevel(rawValue: rawChrome.lowercased()) else {
                throw CLIError.invalidValue(
                    flag: "--color-chrome",
                    value: rawChrome,
                    expected: "off | weak | strong"
                )
            }
            o.colorChrome = level
        }
        o.vibrance = try parsed.double("--vibrance")
        o.saturation = try parsed.double("--saturation")
        o.clarity = try parsed.double("--clarity")
        o.sharpening = try parsed.double("--sharpening")
        o.grain = try parsed.double("--grain")
        return o
    }

    func resolveRecipe(for photoURL: URL, store: SidecarStore = SidecarStore()) throws -> EditRecipe {
        var recipe: EditRecipe
        if let recipePath {
            let recipeURL = URL(fileURLWithPath: recipePath).standardizedFileURL
            guard FileManager.default.fileExists(atPath: recipeURL.path) else {
                throw CLIError.fileNotFound(recipeURL.path)
            }
            do {
                let data = try Data(contentsOf: recipeURL)
                let decoder = JSONDecoder.komaTolerant()
                if let direct = try? decoder.decode(EditRecipe.self, from: data) {
                    recipe = direct
                } else {
                    let sidecar = try decoder.decode(Sidecar.self, from: data)
                    recipe = sidecar.activeRecipe
                }
            } catch {
                throw CLIError.invalidRecipeFile(recipeURL.path, error)
            }
        } else if applyCameraBaseline {
            let meta = try FujiExifReader.readPhotoMetadata(at: photoURL)
            recipe = recipeFromCameraMetadata(meta)
        } else {
            recipe = try store.loadSidecar(for: photoURL).activeRecipe
        }

        if let profile {
            recipe.filmSim.profileId = profile.lowercased() == "none" ? nil : profile
            if let profileStrength {
                recipe.filmSim.strength = profileStrength
            } else {
                recipe.filmSim.strength = 1.0
            }
        } else if let profileStrength {
            recipe.filmSim.strength = profileStrength
        }

        if let exposure { recipe.light.exposure = exposure }
        if let contrast { recipe.light.contrast = contrast }
        if let highlights { recipe.light.highlights = highlights }
        if let shadows { recipe.light.shadows = shadows }
        if let whites { recipe.light.whites = whites }
        if let blacks { recipe.light.blacks = blacks }

        if let tempShift { recipe.whiteBalance.tempShift = tempShift }
        if let tint { recipe.whiteBalance.tint = tint }
        if let wbR { recipe.whiteBalance.fujiWbR = wbR }
        if let wbB { recipe.whiteBalance.fujiWbB = wbB }

        if let colorChrome { recipe.color.colorChrome = colorChrome }
        if let vibrance { recipe.color.vibrance = vibrance }
        if let saturation { recipe.color.saturation = saturation }

        if let clarity { recipe.detail.clarity = clarity }
        if let sharpening { recipe.detail.sharpening = sharpening }
        if let grain { recipe.detail.grainStrength = grain }

        try recipe.validate()
        return recipe
    }
}

func printJSON<T: Encodable>(_ value: T) throws {
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
    let data = try encoder.encode(value)
    if let text = String(data: data, encoding: .utf8) {
        print(text)
    }
}

func resolveExistingFileURL(_ path: String) throws -> URL {
    let url = URL(fileURLWithPath: path).standardizedFileURL
    var isDir: ObjCBool = false
    guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir), !isDir.boolValue else {
        throw CLIError.fileNotFound(url.path)
    }
    return url
}

func printStderr(_ message: String) {
    FileHandle.standardError.write(Data((message + "\n").utf8))
}
