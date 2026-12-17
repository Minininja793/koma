import Foundation
import KomaCore

/// Active top-level workspace mode (`G` Grid, `D` Develop).
enum WorkspaceMode: String, CaseIterable, Sendable {
    case grid
    case develop
}

/// Canvas zoom state. `actualPixels` maps 1 native source pixel to 1 physical Retina display pixel.
enum CanvasZoomMode: Equatable, Sendable {
    case fit
    case actualPixels
    case custom(Double) // fraction relative to 1:1 physical pixels (1.0 = 100%)
}

/// Before/After comparison mode on the Metal canvas.
enum BeforeAfterMode: String, CaseIterable, Sendable {
    case off
    case toggleHold   // Press/hold `\` shows Before full-frame
    case split        // Draggable vertical divider: Left = Before, Right = After
}

/// Which reference image appears on the "Before" side of comparison.
enum BeforeSource: String, CaseIterable, Identifiable, Sendable {
    case neutral = "Neutral RAW"
    case soocCompanion = "SOOC JPEG"
    case activeBeforeProposal = "Current Edit"

    var id: String { rawValue }
}

/// Active channel for the Polar Color Wheel and Canvas Eyedropper (Targeted Adjustment Tool).
enum HSLChannel: String, CaseIterable, Identifiable, Hashable, Sendable {
    case saturation = "Sat"
    case luminance = "Lum"
    case hue = "Hue"

    var id: String { rawValue }

    var fullName: String {
        switch self {
        case .saturation: return "Saturation"
        case .luminance: return "Luminance"
        case .hue: return "Hue"
        }
    }
}

/// Aspect ratio presets for the interactive Crop & Straighten overlay.
enum CropAspectPreset: String, CaseIterable, Identifiable, Sendable {
    case free = "Free"
    case original = "Original"
    case square = "1:1"
    case portrait4x5 = "4:5"
    case classic3x2 = "3:2"
    case widescreen16x9 = "16:9"

    var id: String { rawValue }

    /// Numeric width/height ratio (returns `nil` for `.free` or `.original` which resolves dynamically).
    func numericRatio(imageAspect: Double) -> Double? {
        switch self {
        case .free:
            return nil
        case .original:
            return imageAspect > 0 ? imageAspect : 1.5
        case .square:
            return 1.0
        case .portrait4x5:
            return 4.0 / 5.0
        case .classic3x2:
            return 3.0 / 2.0
        case .widescreen16x9:
            return 16.0 / 9.0
        }
    }
}

/// Selectable recipe categories for Copy/Paste & Batch Sync sheets.
enum RecipeCategory: String, CaseIterable, Identifiable, Hashable, Sendable {
    case filmSim = "Film Simulation"
    case whiteBalance = "White Balance & Fuji Shift"
    case light = "Light & Tone"
    case color = "Color & Color Chrome"
    case toneCurve = "Tone Curve"
    case hsl = "HSL Color Mixer"
    case detail = "Detail, Grain & Vignette"
    case geometry = "Crop & Geometry"

    var id: String { rawValue }

    static var defaultSyncSelection: Set<RecipeCategory> {
        [.filmSim, .whiteBalance, .light, .color, .toneCurve, .hsl, .detail]
    }
}

/// One photo's pending proposal inside a grouped batch (`batch_id`).
struct BatchProposalItem: Identifiable, Equatable, Sendable {
    var id: String { "\(photoPath)::\(proposal.proposalId)" }
    let photoPath: String
    let filename: String
    let proposal: EditProposal
}

/// Group of agent proposals sharing a `batch_id` across multiple photos in the open folder.
struct BatchProposalGroup: Identifiable, Equatable, Sendable {
    var id: String { batchId }
    let batchId: String
    let title: String
    let sourceAgent: String
    let items: [BatchProposalItem]
}

/// Formatted proposal delta badge for a single control in the Develop sidebar.
struct ControlDeltaBadge: Equatable, Sendable {
    let fieldKey: String
    let text: String
    let isModified: Bool
}

/// Helper for applying selected categories of a source `EditRecipe` onto a target `EditRecipe`.
extension EditRecipe {
    func applyingCategories(_ categories: Set<RecipeCategory>, from source: EditRecipe) -> EditRecipe {
        var out = self
        if categories.contains(.filmSim) { out.filmSim = source.filmSim }
        if categories.contains(.whiteBalance) { out.whiteBalance = source.whiteBalance }
        if categories.contains(.light) { out.light = source.light }
        if categories.contains(.color) { out.color = source.color }
        if categories.contains(.toneCurve) { out.toneCurve = source.toneCurve }
        if categories.contains(.hsl) { out.hsl = source.hsl }
        if categories.contains(.detail) { out.detail = source.detail }
        if categories.contains(.geometry) { out.geometry = source.geometry }
        return out
    }
}

extension PhotoEntry: Identifiable {
    public var id: String { path }
}

extension Snapshot: Identifiable {}

extension EditProposal: Identifiable {
    public var id: String { proposalId }
}

extension RecipePreset: Identifiable {
    public var id: String { presetId }
}

extension LutProfileInfo: Identifiable {
    public var id: String { profileId }
}
