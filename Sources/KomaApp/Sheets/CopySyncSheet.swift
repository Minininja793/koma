import KomaCore
import SwiftUI

/// Sheet allowing selective Copy / Paste / Batch Sync of `EditRecipe` categories across selected photos.
struct CopySyncSheet: View {
    @Bindable var model: StudioModel
    @Environment(\.dismiss) private var dismiss

    @UIState private var selectedCategories: Set<RecipeCategory> = RecipeCategory.defaultSyncSelection

    private var targetPaths: Set<String> {
        if model.selectedPaths.count > 1 {
            return model.selectedPaths
        }
        if let active = model.activePath {
            return [active]
        }
        return []
    }

    var body: some View {
        VStack(spacing: 0) {
            // Header
            HStack {
                Image(systemName: "arrow.triangle.2.circlepath")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(KomaTheme.emerald)
                Text("Copy & Sync Edit Settings")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(KomaTheme.textPrimary)
                Spacer()
                Text("\(targetPaths.count) selected")
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(KomaTheme.textSecondary)
            }
            .padding(.horizontal, 18)
            .padding(.vertical, 12)
            .background(KomaTheme.panelBackground)
            .overlay(Rectangle().frame(height: 1).foregroundStyle(KomaTheme.hairline), alignment: .bottom)

            VStack(alignment: .leading, spacing: 12) {
                Text("Choose which categories from the active photo to copy or synchronize to other selected photos:")
                    .font(.system(size: 11))
                    .foregroundStyle(KomaTheme.textSecondary)

                // Quick selection pills
                HStack(spacing: 6) {
                    StudioPillButton(title: "Default (No Crop)", isActive: selectedCategories == RecipeCategory.defaultSyncSelection) {
                        selectedCategories = RecipeCategory.defaultSyncSelection
                    }
                    StudioPillButton(title: "All", isActive: selectedCategories.count == RecipeCategory.allCases.count) {
                        selectedCategories = Set(RecipeCategory.allCases)
                    }
                    StudioPillButton(title: "None", isActive: selectedCategories.isEmpty) {
                        selectedCategories = []
                    }
                }

                VStack(alignment: .leading, spacing: 7) {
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
                            HStack {
                                Text(category.rawValue)
                                    .font(.system(size: 12))
                                    .foregroundStyle(KomaTheme.textPrimary)
                                if category == .geometry {
                                    Text("(excluded by default)")
                                        .font(.system(size: 10))
                                        .foregroundStyle(KomaTheme.textTertiary)
                                }
                            }
                        }
                        .toggleStyle(.checkbox)
                    }
                }
                .padding(12)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(KomaTheme.canvasBackground)
                .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .stroke(KomaTheme.hairline, lineWidth: 1)
                )

                Spacer()
            }
            .padding(18)

            // Footer
            HStack(spacing: 10) {
                Button("Cancel") { dismiss() }
                    .buttonStyle(.bordered)
                    .keyboardShortcut(.cancelAction)

                Spacer()

                Button("Copy to Clipboard") {
                    model.copiedRecipe = EditRecipe().applyingCategories(selectedCategories, from: model.displayedRecipe)
                    model.showToast("Copied \(selectedCategories.count) categories")
                    dismiss()
                }
                .buttonStyle(.bordered)
                .disabled(selectedCategories.isEmpty)

                if targetPaths.count > 1 {
                    Button("Sync to \(targetPaths.count) Photos") {
                        model.syncRecipe(model.displayedRecipe, categories: selectedCategories, to: targetPaths)
                        dismiss()
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(KomaTheme.emerald)
                    .disabled(selectedCategories.isEmpty)
                    .keyboardShortcut(.defaultAction)
                } else if model.copiedRecipe != nil {
                    Button("Paste onto Active") {
                        model.pasteCopiedRecipe(categories: selectedCategories)
                        dismiss()
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(KomaTheme.emerald)
                    .disabled(selectedCategories.isEmpty)
                    .keyboardShortcut(.defaultAction)
                }
            }
            .padding(.horizontal, 18)
            .padding(.vertical, 12)
            .background(KomaTheme.panelBackground)
            .overlay(Rectangle().frame(height: 1).foregroundStyle(KomaTheme.hairline), alignment: .top)
        }
        .frame(width: 420, height: 390)
        .background(KomaTheme.panelBackground)
    }
}
