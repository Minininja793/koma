import Foundation

public enum PresetStoreError: Error, LocalizedError, Sendable {
    case presetNotFound(id: String, url: URL)

    public var errorDescription: String? {
        switch self {
        case let .presetNotFound(id, url):
            return "Preset '\(id)' not found at \(url.path)."
        }
    }
}

public struct PresetStore: Sendable {
    public let presetsDirectory: URL

    public init(presetsDirectory: URL? = nil) {
        if let presetsDirectory {
            self.presetsDirectory = presetsDirectory.standardizedFileURL
        } else {
            let repoRoot = URL(fileURLWithPath: #filePath)
                .deletingLastPathComponent() // Storage
                .deletingLastPathComponent() // KomaCore
                .deletingLastPathComponent() // Sources
                .deletingLastPathComponent() // repo root
            self.presetsDirectory = repoRoot
                .appendingPathComponent("edits/presets", isDirectory: true)
                .standardizedFileURL
        }
    }

    @discardableResult
    public func savePreset(
        name: String,
        recipe: EditRecipe,
        description: String = "",
        author: String = "user",
        presetId: String? = nil
    ) throws -> RecipePreset {
        let pid = Self.slugify(presetId ?? name)
        let preset = RecipePreset(
            presetId: pid,
            name: name,
            description: description,
            author: author,
            recipe: recipe
        )
        let outURL = presetsDirectory.appendingPathComponent("\(pid).json", isDirectory: false)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        var data = try encoder.encode(preset)
        data.append(0x0A) // trailing newline
        try AtomicIO.writeData(data, to: outURL)
        return preset
    }

    public func loadPreset(id presetId: String) throws -> RecipePreset {
        let pid = Self.slugify(presetId)
        let url = presetsDirectory.appendingPathComponent("\(pid).json", isDirectory: false)
        guard FileManager.default.fileExists(atPath: url.path) else {
            throw PresetStoreError.presetNotFound(id: presetId, url: url)
        }
        let data = try Data(contentsOf: url)
        return try JSONDecoder.komaTolerant().decode(RecipePreset.self, from: data)
    }

    public func listPresets() -> [RecipePreset] {
        guard FileManager.default.fileExists(atPath: presetsDirectory.path) else {
            return []
        }
        guard let urls = try? FileManager.default.contentsOfDirectory(
            at: presetsDirectory,
            includingPropertiesForKeys: nil,
            options: [.skipsHiddenFiles]
        ) else {
            return []
        }
        let jsonURLs = urls
            .filter { $0.pathExtension.lowercased() == "json" }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }

        let decoder = JSONDecoder.komaTolerant()
        var presets: [RecipePreset] = []
        for url in jsonURLs {
            if let data = try? Data(contentsOf: url),
               let preset = try? decoder.decode(RecipePreset.self, from: data) {
                presets.append(preset)
            }
        }
        return presets
    }

    @discardableResult
    public func deletePreset(id presetId: String) -> Bool {
        let pid = Self.slugify(presetId)
        let url = presetsDirectory.appendingPathComponent("\(pid).json", isDirectory: false)
        guard FileManager.default.fileExists(atPath: url.path) else {
            return false
        }
        do {
            try FileManager.default.removeItem(at: url)
            return true
        } catch {
            return false
        }
    }

    public static func slugify(_ text: String) -> String {
        var result = ""
        var inSeparator = false
        for scalar in text.lowercased().unicodeScalars {
            let isAsciiAlnum = (scalar.value >= 97 && scalar.value <= 122) || (scalar.value >= 48 && scalar.value <= 57)
            if isAsciiAlnum {
                result.unicodeScalars.append(scalar)
                inSeparator = false
            } else if !inSeparator && !result.isEmpty {
                result.append("_")
                inSeparator = true
            }
        }
        while result.last == "_" {
            result.removeLast()
        }
        return result.isEmpty ? "preset" : result
    }
}
