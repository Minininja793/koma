import KomaCore
import SwiftUI

/// Sheet to save (or update) the active photo's recipe as a reusable preset with selective category checkboxes.
struct SavePresetSheet: View {
    @Bindable var model: StudioModel
    @Environment(\.dismiss) private var dismiss

    @UIState private var presetName: String = ""
    @UIState private var presetDescription: String = ""
    @UIState private var selectedCategories: Set<RecipeCategory> = RecipeCategory.defaultSyncSelection

    private var matchingExistingPreset: RecipePreset? {
        let trimmed = presetName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let slug = PresetStore.slugify(trimmed)
        return model.presets.first { $0.presetId == slug }
    }

    private var capturedRecipe: EditRecipe {
        EditRecipe().applyingCategories(selectedCategories, from: model.displayedRecipe)
    }

    private var recipeSummary: String {
        let r = capturedRecipe
        var parts: [String] = []
        if let profile = r.filmSim.profileId, !profile.isEmpty {
            parts.append("Film: \(profile) (\(Int((r.filmSim.strength * 100).rounded()))%)")
        }
        if abs(r.light.exposure) > 0.01 {
            parts.append(String(format: "Exp %+.2f EV", r.light.exposure))
        }
        if abs(r.light.contrast) > 0.5 {
            parts.append(String(format: "Contrast %+.0f", r.light.contrast))
        }
        if abs(r.light.highlights) > 0.5 || abs(r.light.shadows) > 0.5 {
            parts.append(String(format: "Hi %+.0f / Sh %+.0f", r.light.highlights, r.light.shadows))
        }
        if abs(r.whiteBalance.tempShift) > 1.0 || abs(r.whiteBalance.tint) > 0.5 {
            parts.append(String(format: "WB %+.0fK / %+.0f", r.whiteBalance.tempShift, r.whiteBalance.tint))
        }
        if r.whiteBalance.fujiWbR != 0 || r.whiteBalance.fujiWbB != 0 {
            parts.append("Fuji R\(r.whiteBalance.fujiWbR >= 0 ? "+" : "")\(r.whiteBalance.fujiWbR) B\(r.whiteBalance.fujiWbB >= 0 ? "+" : "")\(r.whiteBalance.fujiWbB)")
        }
        if r.color.colorChrome != .off {
            parts.append("Chrome: \(r.color.colorChrome.rawValue.capitalized)")
        }
        if abs(r.color.vibrance) > 0.5 || abs(r.color.saturation) > 0.5 {
            parts.append(String(format: "Vib %+.0f / Sat %+.0f", r.color.vibrance, r.color.saturation))
        }
        if !r.toneCurve.isIdentity {
            parts.append("Tone Curve")
        }
        let activeBands = r.hsl.keys.sorted().map(\.capitalized)
        if !activeBands.isEmpty {
            parts.append("HSL: \(activeBands.joined(separator: ", "))")
        }
        if abs(r.detail.clarity) > 0.5 || r.detail.sharpening > 0.5 {
            parts.append(String(format: "Clarity %+.0f / Sharp %.0f", r.detail.clarity, r.detail.sharpening))
        }
        if r.detail.grainStrength > 0.5 {
            parts.append(String(format: "Grain %.0f", r.detail.grainStrength))
        }
        if abs(r.detail.vignette) > 0.5 {
            parts.append(String(format: "Vignette %+.0f", r.detail.vignette))
        }
        if !r.geometry.isIdentity {
            var gParts: [String] = []
            if abs(r.geometry.straightenDeg) > 0.05 {
                gParts.append(String(format: "%+.1f°", r.geometry.straightenDeg))
            }
            if r.geometry.hasPerspective {
                gParts.append(String(format: "Persp V%+.0f H%+.0f", r.geometry.perspectiveVertical, r.geometry.perspectiveHorizontal))
            }
            if r.geometry.crop != .full {
                gParts.append("Crop")
            }
            parts.append(gParts.isEmpty ? "Geometry" : gParts.joined(separator: " "))
        }
        return parts.isEmpty ? "Neutral recipe (no modified settings in selected categories)" : parts.joined(separator: " · ")
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Image(systemName: "slider.horizontal.3")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(KomaTheme.emerald)
                Text(matchingExistingPreset != nil ? "Update Edit Recipe Preset" : "Save Edit Recipe Preset")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(KomaTheme.textPrimary)
                Spacer()
            }
            .padding(.horizontal, 18)
            .padding(.vertical, 12)
            .background(KomaTheme.panelBackground)
            .overlay(Rectangle().frame(height: 1).foregroundStyle(KomaTheme.hairline), alignment: .bottom)

            VStack(alignment: .leading, spacing: 12) {
                VStack(alignment: .leading, spacing: 4) {
                    Text("Preset Name")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(KomaTheme.textSecondary)
                    TextField("e.g. Kyoto Rainy Classic Neg", text: $presetName)
                        .textFieldStyle(.roundedBorder)
                        .font(.system(size: 12))
                    if let existing = matchingExistingPreset {
                        HStack(spacing: 5) {
                            Image(systemName: "arrow.triangle.2.circlepath")
                                .font(.system(size: 10))
                            Text("Will overwrite existing preset “\(existing.name)”")
                                .font(.system(size: 10, weight: .medium))
                        }
                        .foregroundStyle(KomaTheme.amber)
                    }
                }

                VStack(alignment: .leading, spacing: 4) {
                    Text("Notes / Description")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(KomaTheme.textSecondary)
                    TextField("Optional mood or lighting notes", text: $presetDescription)
                        .textFieldStyle(.roundedBorder)
                        .font(.system(size: 12))
                }

                // Selective Category Checkboxes
                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        Text("Included Adjustments")
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(KomaTheme.textTertiary)
                            .textCase(.uppercase)
                        Spacer()
                        Button("Look Only") {
                            selectedCategories = RecipeCategory.defaultSyncSelection
                        }
                        .buttonStyle(.plain)
                        .font(.system(size: 10, weight: .medium))
                        .foregroundStyle(KomaTheme.emerald)

                        Text("·")
                            .foregroundStyle(KomaTheme.textMuted)

                        Button("Select All") {
                            selectedCategories = Set(RecipeCategory.allCases)
                        }
                        .buttonStyle(.plain)
                        .font(.system(size: 10, weight: .medium))
                        .foregroundStyle(KomaTheme.textSecondary)
                    }

                    LazyVGrid(columns: [GridItem(.flexible()), GridItem(.flexible())], alignment: .leading, spacing: 6) {
                        ForEach(RecipeCategory.allCases) { category in
                            Toggle(isOn: Binding(
                                get: { selectedCategories.contains(category) },
                                set: { isOn in
                                    if isOn {
                                        selectedCategories.insert(category)
                                    } else {
                                        selectedCategories.remove(category)
                                    }
                                }
                            )) {
                                Text(category.rawValue)
                                    .font(.system(size: 11))
                                    .foregroundStyle(KomaTheme.textPrimary)
                                    .lineLimit(1)
                            }
                            .toggleStyle(.checkbox)
                            .controlSize(.small)
                        }
                    }
                    .padding(9)
                    .background(KomaTheme.canvasBackground)
                    .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 6, style: .continuous)
                            .stroke(KomaTheme.hairline, lineWidth: 1)
                    )
                }

                VStack(alignment: .leading, spacing: 4) {
                    Text("Captured Look")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(KomaTheme.textTertiary)
                        .textCase(.uppercase)
                    Text(recipeSummary)
                        .font(.system(size: 10.5, design: .monospaced))
                        .foregroundStyle(KomaTheme.textSecondary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(9)
                        .background(KomaTheme.canvasBackground)
                        .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                        .overlay(
                            RoundedRectangle(cornerRadius: 6, style: .continuous)
                                .stroke(KomaTheme.hairline, lineWidth: 1)
                        )
                }

                Spacer(minLength: 0)
            }
            .padding(18)

            HStack {
                Button("Cancel") { dismiss() }
                    .buttonStyle(.bordered)
                    .keyboardShortcut(.cancelAction)
                Spacer()
                Button(matchingExistingPreset != nil ? "Update Preset" : "Save Preset") {
                    model.savePreset(
                        name: presetName,
                        description: presetDescription,
                        categories: selectedCategories
                    )
                    dismiss()
                }
                .buttonStyle(.borderedProminent)
                .tint(matchingExistingPreset != nil ? KomaTheme.amber : KomaTheme.emerald)
                .disabled(
                    presetName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                        || selectedCategories.isEmpty
                )
                .keyboardShortcut(.defaultAction)
            }
            .padding(.horizontal, 18)
            .padding(.vertical, 12)
            .background(KomaTheme.panelBackground)
            .overlay(Rectangle().frame(height: 1).foregroundStyle(KomaTheme.hairline), alignment: .top)
        }
        .frame(width: 440, height: 430)
        .background(KomaTheme.panelBackground)
    }
}
