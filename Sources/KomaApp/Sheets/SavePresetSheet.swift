import KomaCore
import SwiftUI

/// Sheet to save the active photo's current recipe as a reusable preset in the Preset Library.
struct SavePresetSheet: View {
    @Bindable var model: StudioModel
    @Environment(\.dismiss) private var dismiss

    @UIState private var presetName: String = ""
    @UIState private var presetDescription: String = ""

    private var recipeSummary: String {
        let r = model.displayedRecipe
        var parts: [String] = []
        if let profile = r.filmSim.profileId {
            parts.append("Film: \(profile) (\(Int((r.filmSim.strength * 100).rounded()))%)")
        }
        if abs(r.light.exposure) > 0.01 {
            parts.append(String(format: "Exp %+.2f EV", r.light.exposure))
        }
        if abs(r.light.contrast) > 0.5 {
            parts.append(String(format: "Contrast %+.0f", r.light.contrast))
        }
        if r.whiteBalance.fujiWbR != 0 || r.whiteBalance.fujiWbB != 0 {
            parts.append("WB R\(r.whiteBalance.fujiWbR >= 0 ? "+" : "")\(r.whiteBalance.fujiWbR) B\(r.whiteBalance.fujiWbB >= 0 ? "+" : "")\(r.whiteBalance.fujiWbB)")
        }
        if r.detail.grainStrength > 0.5 {
            parts.append(String(format: "Grain %.0f", r.detail.grainStrength))
        }
        return parts.isEmpty ? "Neutral recipe" : parts.joined(separator: " · ")
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Image(systemName: "slider.horizontal.3")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(KomaTheme.emerald)
                Text("Save Edit Recipe Preset")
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
                    TextField("e.g. Kyoto Rainy Classic Chrome", text: $presetName)
                        .textFieldStyle(.roundedBorder)
                        .font(.system(size: 12))
                }

                VStack(alignment: .leading, spacing: 4) {
                    Text("Notes / Description")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(KomaTheme.textSecondary)
                    TextField("Optional mood or lighting notes", text: $presetDescription)
                        .textFieldStyle(.roundedBorder)
                        .font(.system(size: 12))
                }

                VStack(alignment: .leading, spacing: 4) {
                    Text("Captured Look")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(KomaTheme.textTertiary)
                        .textCase(.uppercase)
                    Text(recipeSummary)
                        .font(.system(size: 11, design: .monospaced))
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

                Spacer()
            }
            .padding(18)

            HStack {
                Button("Cancel") { dismiss() }
                    .buttonStyle(.bordered)
                    .keyboardShortcut(.cancelAction)
                Spacer()
                Button("Save Preset") {
                    model.savePreset(name: presetName, description: presetDescription)
                    dismiss()
                }
                .buttonStyle(.borderedProminent)
                .tint(KomaTheme.emerald)
                .disabled(presetName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                .keyboardShortcut(.defaultAction)
            }
            .padding(.horizontal, 18)
            .padding(.vertical, 12)
            .background(KomaTheme.panelBackground)
            .overlay(Rectangle().frame(height: 1).foregroundStyle(KomaTheme.hairline), alignment: .top)
        }
        .frame(width: 400, height: 280)
        .background(KomaTheme.panelBackground)
    }
}
