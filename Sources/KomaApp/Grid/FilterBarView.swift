import KomaCore
import SwiftUI

/// Top filter, stacking, and sort bar for Grid View (`specification.md` §6.2).
struct FilterBarView: View {
    @Bindable var model: StudioModel

    var body: some View {
        HStack(spacing: 10) {
            // Flag filter pills
            HStack(spacing: 4) {
                flagButton(.all, label: "All", icon: nil)
                flagButton(.pick, label: "Pick", icon: "flag.fill")
                flagButton(.reject, label: "Reject", icon: "xmark.circle")
                flagButton(.unflagged, label: "Unflagged", icon: "flag")
            }

            Divider().frame(height: 14)

            // Minimum star rating filter
            HStack(spacing: 2) {
                Text("★≥")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(KomaTheme.textMuted)
                ForEach(1...5, id: \.self) { star in
                    Button {
                        model.minRatingFilter = (model.minRatingFilter == star) ? 0 : star
                        model.persistFolderState()
                    } label: {
                        Image(systemName: star <= model.minRatingFilter ? "star.fill" : "star")
                            .font(.system(size: 11))
                            .foregroundStyle(star <= model.minRatingFilter ? KomaTheme.amber : KomaTheme.textMuted)
                    }
                    .buttonStyle(.plain)
                    .help("Filter photos with rating ≥ \(star) stars (click again to clear)")
                }
            }

            Divider().frame(height: 14)

            // File type filter (All / RAW / JPEG)
            HStack(spacing: 4) {
                fileTypeButton(.all, label: "All")
                fileTypeButton(.raw, label: "RAW")
                fileTypeButton(.raster, label: "JPEG")
            }

            Divider().frame(height: 14)

            // Has Agent Proposal filter pill
            StudioPillButton(
                title: model.totalPendingProposalsInFolder > 0
                    ? "AI Proposals (\(model.totalPendingProposalsInFolder))"
                    : "AI Proposals",
                systemImage: "sparkles",
                isActive: model.onlyWithProposals,
                activeColor: KomaTheme.amber
            ) {
                model.onlyWithProposals.toggle()
            }
            .help("Show only photos with pending Agent Proposals or Culling Suggestions")

            // Stack RAW + JPEG toggle
            StudioPillButton(
                title: "Stack RAW+JPG",
                systemImage: "square.2.layers.3d",
                isActive: model.stackRawAndJpeg,
                activeColor: KomaTheme.emerald
            ) {
                model.stackRawAndJpeg.toggle()
            }
            .help("Hide companion JPEGs when a matching .RAF RAW file exists in the same folder")

            Spacer()

            // Search box
            HStack(spacing: 4) {
                Image(systemName: "magnifyingglass")
                    .font(.system(size: 10))
                    .foregroundStyle(KomaTheme.textMuted)
                TextField("Filter filename…", text: $model.searchText)
                    .textFieldStyle(.plain)
                    .font(.system(size: 11))
                    .frame(width: 110)
                if !model.searchText.isEmpty {
                    Button {
                        model.searchText = ""
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .font(.system(size: 10))
                            .foregroundStyle(KomaTheme.textMuted)
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, 7)
            .padding(.vertical, 4)
            .background(KomaTheme.controlBackground, in: RoundedRectangle(cornerRadius: 5))

            // Sort dropdown + direction toggle
            HStack(spacing: 4) {
                Picker("Sort", selection: $model.sortBy) {
                    Text("Name").tag(FolderSortBy.name)
                    Text("Modified").tag(FolderSortBy.mtime)
                    Text("Rating").tag(FolderSortBy.rating)
                }
                .labelsHidden()
                .pickerStyle(.menu)
                .frame(width: 92)
                .onChange(of: model.sortBy) { _, _ in
                    model.persistFolderState()
                }

                Button {
                    model.sortDesc.toggle()
                    model.persistFolderState()
                } label: {
                    Image(systemName: model.sortDesc ? "arrow.down" : "arrow.up")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(KomaTheme.textSecondary)
                        .frame(width: 22, height: 22)
                        .background(KomaTheme.controlBackground, in: RoundedRectangle(cornerRadius: 5))
                }
                .buttonStyle(.plain)
                .help(model.sortDesc ? "Descending order" : "Ascending order")
            }

            if !model.batchGroups.isEmpty {
                StudioPillButton(
                    title: "Batch Review (\(model.batchGroups.count))",
                    systemImage: "tray.full",
                    isActive: model.showBatchReviewDrawer,
                    activeColor: KomaTheme.amber
                ) {
                    model.showBatchReviewDrawer.toggle()
                }
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(KomaTheme.panelBackground)
        .overlay(
            Rectangle()
                .frame(height: 1)
                .foregroundStyle(KomaTheme.hairline),
            alignment: .bottom
        )
    }

    private func flagButton(_ filter: FlagFilter, label: String, icon: String?) -> some View {
        let color: Color = (filter == .reject) ? KomaTheme.crimson : KomaTheme.emerald
        return StudioPillButton(
            title: label,
            systemImage: icon,
            isActive: model.flagFilter == filter,
            activeColor: color
        ) {
            model.flagFilter = filter
            model.persistFolderState()
        }
    }

    private func fileTypeButton(_ filter: FileTypeFilter, label: String) -> some View {
        StudioPillButton(
            title: label,
            isActive: model.fileTypeFilter == filter,
            activeColor: KomaTheme.emerald
        ) {
            model.fileTypeFilter = filter
            model.persistFolderState()
        }
    }
}
