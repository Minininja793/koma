import AppKit
import KomaCore
import SwiftUI

/// Grid / Library browser view (`G`) with left Folders/Presets sidebar, top Filter Bar,
/// and virtualized `LazyVGrid` thumbnail browser with async embedded-RAF / Metal thumbnails.
struct GridView: View {
    @Bindable var model: StudioModel
    @UIState private var thumbnailSize: Double = 210

    var body: some View {
        HStack(spacing: 0) {
            FolderSidebarView(model: model)

            VStack(spacing: 0) {
                FilterBarView(model: model)

                if model.currentFolder == nil {
                    welcomeEmptyState
                } else if model.filteredEntries.isEmpty {
                    noMatchesState
                } else {
                    ScrollView {
                        LazyVGrid(
                            columns: [GridItem(.adaptive(minimum: thumbnailSize, maximum: thumbnailSize + 60), spacing: 14)],
                            spacing: 14
                        ) {
                            ForEach(model.filteredEntries) { entry in
                                PhotoThumbnailCard(
                                    entry: entry,
                                    isSelected: model.selectedPaths.contains(entry.path),
                                    isActive: model.activePath == entry.path,
                                    isStackedPair: model.stackRawAndJpeg && entry.fileType == .raw && entry.pairedCompanion != nil,
                                    cullSuggestion: model.cullingSuggestions[entry.path],
                                    thumbnailLoader: model.thumbnailLoader,
                                    refreshVersion: model.thumbnailRefreshVersion,
                                    cardHeight: thumbnailSize * 0.72,
                                    onSelect: { flags in
                                        model.selectPhoto(
                                            entry,
                                            extendingSelection: flags.contains(.shift),
                                            toggleSelection: flags.contains(.command)
                                        )
                                    },
                                    onOpenDevelop: {
                                        model.openInDevelop(entry)
                                    },
                                    onSetRating: { stars in
                                        model.setRating(stars, for: [entry.path])
                                    },
                                    onSetFlag: { flag in
                                        model.setFlag(flag, for: [entry.path])
                                    }
                                )
                            }
                        }
                        .padding(16)
                    }
                    .background(KomaTheme.canvasBackground)
                }

                gridFooterBar
            }
        }
    }

    private var welcomeEmptyState: some View {
        VStack(spacing: 14) {
            Image(systemName: "camera.aperture")
                .font(.system(size: 44, weight: .ultraLight))
                .foregroundStyle(KomaTheme.emerald)
            Text("Koma Photo Studio")
                .font(.system(size: 18, weight: .semibold))
                .foregroundStyle(KomaTheme.textPrimary)
            Text("Fujifilm-first Metal RAW studio. Open any folder — zero catalog import, originals untouched.")
                .font(.system(size: 12))
                .foregroundStyle(KomaTheme.textSecondary)
            HStack(spacing: 10) {
                Button("Open Folder… (⌘O)") {
                    model.presentOpenFolderPanel()
                }
                .buttonStyle(.borderedProminent)
                .tint(KomaTheme.emerald)

                if let firstRecent = model.recentFolders.first {
                    Button("Open \(firstRecent.lastPathComponent)") {
                        model.openFolder(firstRecent)
                    }
                    .buttonStyle(.bordered)
                }

                if let rawURL = model.suggestedRawFolderURL(),
                   rawURL.standardizedFileURL.path != model.recentFolders.first?.standardizedFileURL.path
                {
                    Button("Open raw/") {
                        model.openFolder(rawURL)
                    }
                    .buttonStyle(.bordered)
                    .help(rawURL.path)
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(KomaTheme.canvasBackground)
    }

    private var noMatchesState: some View {
        VStack(spacing: 10) {
            Image(systemName: "line.3.horizontal.decrease.circle")
                .font(.system(size: 32, weight: .light))
                .foregroundStyle(KomaTheme.textMuted)
            Text("No photos match current filters")
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(KomaTheme.textPrimary)
            Button("Clear Filters") {
                model.minRatingFilter = 0
                model.flagFilter = .all
                model.fileTypeFilter = .all
                model.onlyWithProposals = false
                model.searchText = ""
                model.persistFolderState()
            }
            .buttonStyle(.bordered)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(KomaTheme.canvasBackground)
    }

    private var gridFooterBar: some View {
        HStack(spacing: 12) {
            Text("\(model.filteredEntries.count) of \(model.entries.count) photos")
                .font(.system(size: 11))
                .foregroundStyle(KomaTheme.textSecondary)

            if !model.selectedPaths.isEmpty {
                Text("· \(model.selectedPaths.count) selected")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(KomaTheme.emerald)
            }

            Spacer()

            if model.selectedPaths.count > 1 {
                Button("Sync Edits…") {
                    model.showCopySyncSheet = true
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
            }

            HStack(spacing: 6) {
                Image(systemName: "square.grid.3x3")
                    .font(.system(size: 10))
                    .foregroundStyle(KomaTheme.textMuted)
                Slider(value: $thumbnailSize, in: 140...320)
                    .frame(width: 96)
                    .controlSize(.mini)
                Image(systemName: "square.grid.2x2")
                    .font(.system(size: 11))
                    .foregroundStyle(KomaTheme.textMuted)
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 6)
        .background(KomaTheme.panelBackground)
        .overlay(
            Rectangle()
                .frame(height: 1)
                .foregroundStyle(KomaTheme.hairline),
            alignment: .top
        )
    }
}

/// Individual virtualized thumbnail card in Grid View.
struct PhotoThumbnailCard: View {
    let entry: PhotoEntry
    let isSelected: Bool
    let isActive: Bool
    let isStackedPair: Bool
    let cullSuggestion: AgentCullSuggestion?
    let thumbnailLoader: ThumbnailLoader
    let refreshVersion: UInt64
    let cardHeight: Double
    let onSelect: (NSEvent.ModifierFlags) -> Void
    let onOpenDevelop: () -> Void
    let onSetRating: (Int) -> Void
    let onSetFlag: (CullingFlag) -> Void

    @UIState private var image: NSImage?

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            ZStack {
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .fill(Color(hex: 0x141414))

                if let image {
                    Image(nsImage: image)
                        .resizable()
                        .aspectRatio(contentMode: .fit)
                        .clipShape(RoundedRectangle(cornerRadius: 4, style: .continuous))
                        .padding(4)
                } else {
                    ProgressView()
                        .controlSize(.small)
                }

                // Top overlay badges (RAW / Stacked / AI Proposals / Flag)
                VStack {
                    HStack(spacing: 4) {
                        if isStackedPair {
                            badgePill("RAW+JPG", fg: KomaTheme.textPrimary, bg: Color.black.opacity(0.72))
                        } else {
                            badgePill(
                                entry.fileType == .raw ? "RAW" : entry.fileExtension.dropFirst().uppercased(),
                                fg: entry.fileType == .raw ? KomaTheme.emerald : KomaTheme.textSecondary,
                                bg: Color.black.opacity(0.72)
                            )
                        }

                        if entry.isEdited {
                            Circle()
                                .fill(KomaTheme.emerald)
                                .frame(width: 7, height: 7)
                                .help("Has non-destructive edits")
                        }

                        Spacer()

                        if entry.pendingProposalCount > 0 {
                            badgePill("AI \(entry.pendingProposalCount)", fg: .black, bg: KomaTheme.amber)
                                .help("\(entry.pendingProposalCount) pending agent edit proposal(s)")
                        }

                        if let cull = cullSuggestion {
                            let label = cull.suggestedFlag == .pick ? "AI Pick" : (cull.suggestedFlag == .reject ? "AI Reject" : "AI ★")
                            badgePill(label, fg: .white, bg: KomaTheme.cobalt.opacity(0.92))
                                .help("Agent suggestion: \(cull.rationale)")
                        }

                        if entry.flag == .pick {
                            Image(systemName: "flag.fill")
                                .font(.system(size: 10))
                                .foregroundStyle(KomaTheme.emerald)
                                .padding(4)
                                .background(Color.black.opacity(0.7), in: Circle())
                        } else if entry.flag == .reject {
                            Image(systemName: "xmark.circle.fill")
                                .font(.system(size: 11))
                                .foregroundStyle(KomaTheme.crimson)
                                .padding(3)
                                .background(Color.black.opacity(0.7), in: Circle())
                        }
                    }
                    .padding(6)
                    Spacer()
                }
            }
            .frame(height: cardHeight)
            .opacity(entry.flag == .reject ? 0.48 : 1.0)

            // Filename + interactive stars footer
            HStack(spacing: 4) {
                Text(entry.filename)
                    .font(.system(size: 11, weight: isActive ? .semibold : .regular))
                    .foregroundStyle(isActive ? KomaTheme.textPrimary : KomaTheme.textSecondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Spacer(minLength: 4)
                HStack(spacing: 1) {
                    ForEach(1...5, id: \.self) { star in
                        Image(systemName: star <= entry.rating ? "star.fill" : "star")
                            .font(.system(size: 9))
                            .foregroundStyle(star <= entry.rating ? KomaTheme.amber : KomaTheme.textMuted.opacity(0.45))
                            .onTapGesture {
                                onSetRating(entry.rating == star ? 0 : star)
                            }
                    }
                }
            }
            .padding(.horizontal, 4)
            .padding(.bottom, 4)
        }
        .padding(6)
        .background(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(isSelected ? KomaTheme.elevatedSurface : KomaTheme.panelBackground)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .strokeBorder(
                    isActive ? KomaTheme.emerald : (isSelected ? KomaTheme.emerald.opacity(0.55) : KomaTheme.hairline),
                    lineWidth: isActive ? 2 : 1
                )
        )
        .contentShape(Rectangle())
        .onTapGesture(count: 2) {
            onOpenDevelop()
        }
        .onTapGesture(count: 1) {
            onSelect(NSEvent.modifierFlags)
        }
        .contextMenu {
            Button("Open in Develop (D)") { onOpenDevelop() }
            Divider()
            Button("Flag as Pick (P)") { onSetFlag(.pick) }
            Button("Flag as Reject (X)") { onSetFlag(.reject) }
            Button("Unflag (U)") { onSetFlag(.unflagged) }
            Divider()
            Menu("Set Rating") {
                ForEach(0...5, id: \.self) { s in
                    Button(s == 0 ? "No Rating" : String(repeating: "★", count: s)) {
                        onSetRating(s)
                    }
                }
            }
            Divider()
            Button("Reveal in Finder") {
                NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: entry.path)])
            }
        }
        .task(id: "\(entry.path)|\(entry.isEdited)|\(refreshVersion)") {
            image = await thumbnailLoader.thumbnail(for: entry, longEdge: 420)
        }
    }

    private func badgePill(_ text: String, fg: Color, bg: Color) -> some View {
        Text(text)
            .font(.system(size: 9, weight: .bold, design: .rounded))
            .foregroundStyle(fg)
            .padding(.horizontal, 5)
            .padding(.vertical, 2)
            .background(bg, in: RoundedRectangle(cornerRadius: 4, style: .continuous))
    }
}
