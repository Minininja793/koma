import KomaCore
import SwiftUI

/// Left sidebar in Grid View showing Quick/Recent Folders and the Saved Presets/Recipes library.
struct FolderSidebarView: View {
    @Bindable var model: StudioModel

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                // Folders section
                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        Label("FOLDERS", systemImage: "folder")
                            .font(KomaTheme.sectionTitleFont)
                            .tracking(0.5)
                            .foregroundStyle(KomaTheme.textSecondary)
                        Spacer()
                        Button {
                            model.presentOpenFolderPanel()
                        } label: {
                            Image(systemName: "plus")
                                .font(.system(size: 11, weight: .semibold))
                                .foregroundStyle(KomaTheme.emerald)
                        }
                        .buttonStyle(.plain)
                        .help("Open Photo Folder (⌘O)")
                    }

                    Button {
                        model.presentOpenFolderPanel()
                    } label: {
                        HStack(spacing: 6) {
                            Image(systemName: "folder.badge.plus")
                                .font(.system(size: 12))
                            Text("Open Folder…")
                                .font(.system(size: 12, weight: .medium))
                            Spacer()
                            Text("⌘O")
                                .font(KomaTheme.monoReadoutFont)
                                .foregroundStyle(KomaTheme.textMuted)
                        }
                        .foregroundStyle(KomaTheme.textPrimary)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 6)
                        .background(KomaTheme.controlBackground, in: RoundedRectangle(cornerRadius: 6))
                    }
                    .buttonStyle(.plain)

                    if let current = model.currentFolder {
                        folderRow(url: current, isCurrent: true)
                    }

                    // Quick shortcuts (Pictures, Desktop, Downloads, plus recent folders)
                    let quickFolders = buildQuickFolders()
                    if !quickFolders.isEmpty {
                        Text("RECENT & QUICK")
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(KomaTheme.textMuted)
                            .padding(.top, 4)
                        ForEach(quickFolders, id: \.path) { url in
                            folderRow(url: url, isCurrent: model.currentFolder?.path == url.path)
                        }
                    }
                }

                Divider().background(KomaTheme.hairline)

                // Saved Presets & Recipes section
                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        Label("PRESETS & RECIPES", systemImage: "slider.horizontal.3")
                            .font(KomaTheme.sectionTitleFont)
                            .tracking(0.5)
                            .foregroundStyle(KomaTheme.textSecondary)
                        Spacer()
                        Button {
                            model.showSavePresetSheet = true
                        } label: {
                            Image(systemName: "plus")
                                .font(.system(size: 11, weight: .semibold))
                                .foregroundStyle(KomaTheme.emerald)
                        }
                        .buttonStyle(.plain)
                        .disabled(model.activeEntry == nil)
                        .help("Save current edit recipe as a reusable preset")
                    }

                    if model.presets.isEmpty {
                        Text("No saved presets yet.\nSave a look from Develop or via an AI agent.")
                            .font(.system(size: 11))
                            .foregroundStyle(KomaTheme.textMuted)
                            .padding(.vertical, 4)
                    } else {
                        ForEach(model.presets) { preset in
                            presetRow(preset)
                        }
                    }
                }

                // Batch Agent Proposals summary card when present
                if !model.batchGroups.isEmpty {
                    Divider().background(KomaTheme.hairline)
                    VStack(alignment: .leading, spacing: 6) {
                        Label("AGENT BATCHES", systemImage: "sparkles")
                            .font(KomaTheme.sectionTitleFont)
                            .tracking(0.5)
                            .foregroundStyle(KomaTheme.amber)

                        ForEach(model.batchGroups) { group in
                            Button {
                                model.showBatchReviewDrawer = true
                            } label: {
                                HStack(spacing: 6) {
                                    Image(systemName: "square.stack.3d.up")
                                        .font(.system(size: 11))
                                        .foregroundStyle(KomaTheme.amber)
                                    VStack(alignment: .leading, spacing: 1) {
                                        Text(group.title)
                                            .font(.system(size: 11, weight: .medium))
                                            .foregroundStyle(KomaTheme.textPrimary)
                                            .lineLimit(1)
                                        Text("\(group.items.count) photos · \(group.sourceAgent)")
                                            .font(.system(size: 10))
                                            .foregroundStyle(KomaTheme.textMuted)
                                    }
                                    Spacer()
                                }
                                .padding(.horizontal, 8)
                                .padding(.vertical, 6)
                                .background(KomaTheme.amberSoft, in: RoundedRectangle(cornerRadius: 6))
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
            }
            .padding(12)
        }
        .frame(width: 224)
        .background(KomaTheme.panelBackground)
        .overlay(
            Rectangle()
                .frame(width: 1)
                .foregroundStyle(KomaTheme.hairline),
            alignment: .trailing
        )
    }

    private func folderRow(url: URL, isCurrent: Bool) -> some View {
        Button {
            model.openFolder(url)
        } label: {
            HStack(spacing: 6) {
                Image(systemName: isCurrent ? "folder.fill" : "folder")
                    .font(.system(size: 11))
                    .foregroundStyle(isCurrent ? KomaTheme.emerald : KomaTheme.textSecondary)
                VStack(alignment: .leading, spacing: 1) {
                    Text(url.lastPathComponent)
                        .font(.system(size: 12, weight: isCurrent ? .semibold : .regular))
                        .foregroundStyle(KomaTheme.textPrimary)
                        .lineLimit(1)
                    Text(abbreviatedPath(url))
                        .font(.system(size: 9))
                        .foregroundStyle(KomaTheme.textMuted)
                        .lineLimit(1)
                        .truncationMode(.head)
                }
                Spacer()
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 5)
            .background(
                RoundedRectangle(cornerRadius: 5)
                    .fill(isCurrent ? KomaTheme.emeraldSoft : Color.clear)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private func presetRow(_ preset: RecipePreset) -> some View {
        HStack(spacing: 6) {
            Button {
                model.applyPreset(preset)
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: preset.author == "agent" ? "sparkles" : "camera.filters")
                        .font(.system(size: 11))
                        .foregroundStyle(preset.author == "agent" ? KomaTheme.amber : KomaTheme.emerald)
                    VStack(alignment: .leading, spacing: 1) {
                        Text(preset.name)
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(KomaTheme.textPrimary)
                            .lineLimit(1)
                        if let sim = preset.recipe.filmSim.profileId {
                            Text(sim.replacingOccurrences(of: "_", with: " ").capitalized)
                                .font(.system(size: 9))
                                .foregroundStyle(KomaTheme.textMuted)
                        }
                    }
                    Spacer()
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help(preset.description.isEmpty ? "Apply preset “\(preset.name)”" : preset.description)

            Button {
                model.deletePreset(preset)
            } label: {
                Image(systemName: "trash")
                    .font(.system(size: 10))
                    .foregroundStyle(KomaTheme.textMuted)
            }
            .buttonStyle(.plain)
            .help("Delete preset")
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 5)
        .background(KomaTheme.elevatedSurface.opacity(0.6), in: RoundedRectangle(cornerRadius: 5))
    }

    private func buildQuickFolders() -> [URL] {
        var result: [URL] = []
        var seen: Set<String> = []
        if let current = model.currentFolder {
            seen.insert(current.path)
        }
        for url in model.recentFolders {
            if seen.insert(url.path).inserted {
                result.append(url)
            }
        }
        let home = FileManager.default.homeDirectoryForCurrentUser
        let defaults = [
            home.appendingPathComponent("Pictures", isDirectory: true),
            home.appendingPathComponent("Desktop", isDirectory: true),
        ]
        for url in defaults where FileManager.default.fileExists(atPath: url.path) {
            if seen.insert(url.path).inserted {
                result.append(url)
            }
        }
        return result
    }

    private func abbreviatedPath(_ url: URL) -> String {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        if url.path.hasPrefix(home) {
            return "~" + url.path.dropFirst(home.count)
        }
        return url.path
    }
}
