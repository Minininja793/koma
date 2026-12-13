import AppKit
import KomaCore
import SwiftUI

/// Bottom thumbnail filmstrip in Develop View with quick photo switching + Copy / Paste / Sync Edit buttons.
struct FilmstripView: View {
    @Bindable var model: StudioModel

    var body: some View {
        VStack(spacing: 0) {
            // Action bar above filmstrip
            HStack(spacing: 8) {
                Text(model.activeEntry?.filename ?? "No photo")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(KomaTheme.textPrimary)
                    .lineLimit(1)

                if let entry = model.activeEntry {
                    // Interactive rating stars
                    HStack(spacing: 2) {
                        ForEach(1...5, id: \.self) { star in
                            Button {
                                model.setRating(entry.rating == star ? 0 : star, for: [entry.path])
                            } label: {
                                Image(systemName: star <= entry.rating ? "star.fill" : "star")
                                    .font(.system(size: 10))
                                    .foregroundStyle(star <= entry.rating ? KomaTheme.amber : KomaTheme.textMuted)
                            }
                            .buttonStyle(.plain)
                        }
                    }

                    // Pick / Reject quick buttons
                    HStack(spacing: 4) {
                        Button {
                            model.setFlag(entry.flag == .pick ? .unflagged : .pick, for: [entry.path])
                        } label: {
                            Image(systemName: entry.flag == .pick ? "flag.fill" : "flag")
                                .font(.system(size: 10))
                                .foregroundStyle(entry.flag == .pick ? KomaTheme.emerald : KomaTheme.textMuted)
                        }
                        .buttonStyle(.plain)
                        .help("Pick (P)")

                        Button {
                            model.setFlag(entry.flag == .reject ? .unflagged : .reject, for: [entry.path])
                        } label: {
                            Image(systemName: entry.flag == .reject ? "xmark.circle.fill" : "xmark.circle")
                                .font(.system(size: 10))
                                .foregroundStyle(entry.flag == .reject ? KomaTheme.crimson : KomaTheme.textMuted)
                        }
                        .buttonStyle(.plain)
                        .help("Reject (X)")
                    }
                }

                Spacer()

                // Copy / Paste / Sync Edit controls
                HStack(spacing: 6) {
                    Button {
                        model.copyActiveRecipe()
                    } label: {
                        Label("Copy Edit", systemImage: "doc.on.doc")
                            .font(.system(size: 10, weight: .medium))
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.mini)
                    .disabled(model.activeEntry == nil)
                    .help("Copy current edit recipe (⇧⌘C)")

                    Button {
                        model.pasteCopiedRecipe()
                    } label: {
                        Label("Paste", systemImage: "doc.on.clipboard")
                            .font(.system(size: 10, weight: .medium))
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.mini)
                    .disabled(model.copiedRecipe == nil || model.activeEntry == nil)
                    .help("Paste copied recipe onto selected photo(s) (⇧⌘V)")

                    Button {
                        model.showCopySyncSheet = true
                    } label: {
                        Label("Sync…", systemImage: "arrow.triangle.2.circlepath")
                            .font(.system(size: 10, weight: .medium))
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.mini)
                    .disabled(model.activeEntry == nil)
                    .help("Selectively sync edit categories across selected photos")
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 5)
            .background(KomaTheme.panelBackground)
            .overlay(
                Rectangle().frame(height: 1).foregroundStyle(KomaTheme.hairline),
                alignment: .top
            )

            // Horizontal filmstrip thumbnails
            ScrollViewReader { proxy in
                ScrollView(.horizontal, showsIndicators: false) {
                    LazyHStack(spacing: 8) {
                        ForEach(model.filteredEntries) { entry in
                            FilmstripTile(
                                entry: entry,
                                isActive: model.activePath == entry.path,
                                isSelected: model.selectedPaths.contains(entry.path),
                                thumbnailLoader: model.thumbnailLoader,
                                refreshVersion: model.thumbnailRefreshVersion
                            )
                            .id(entry.path)
                            .onTapGesture {
                                model.selectPhoto(
                                    entry,
                                    extendingSelection: NSEvent.modifierFlags.contains(.shift),
                                    toggleSelection: NSEvent.modifierFlags.contains(.command)
                                )
                            }
                        }
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 6)
                }
                .onChange(of: model.activePath) { _, newPath in
                    if let newPath {
                        withAnimation(.easeInOut(duration: 0.16)) {
                            proxy.scrollTo(newPath, anchor: .center)
                        }
                    }
                }
            }
            .frame(height: 76)
            .background(Color(hex: 0x1E1E1E))
        }
    }
}

private struct FilmstripTile: View {
    let entry: PhotoEntry
    let isActive: Bool
    let isSelected: Bool
    let thumbnailLoader: ThumbnailLoader
    let refreshVersion: UInt64

    @UIState private var image: NSImage?

    var body: some View {
        ZStack(alignment: .topTrailing) {
            RoundedRectangle(cornerRadius: 5, style: .continuous)
                .fill(Color(hex: 0x141414))

            if let image {
                Image(nsImage: image)
                    .resizable()
                    .aspectRatio(contentMode: .fill)
                    .frame(width: 84, height: 60)
                    .clipped()
                    .clipShape(RoundedRectangle(cornerRadius: 4, style: .continuous))
            } else {
                ProgressView().controlSize(.mini)
            }

            HStack(spacing: 3) {
                if entry.pendingProposalCount > 0 {
                    Text("AI")
                        .font(.system(size: 8, weight: .bold))
                        .foregroundStyle(.black)
                        .padding(.horizontal, 4)
                        .padding(.vertical, 1)
                        .background(KomaTheme.amber, in: RoundedRectangle(cornerRadius: 3))
                }
                if entry.flag == .pick {
                    Image(systemName: "flag.fill")
                        .font(.system(size: 8))
                        .foregroundStyle(KomaTheme.emerald)
                } else if entry.flag == .reject {
                    Image(systemName: "xmark.circle.fill")
                        .font(.system(size: 8))
                        .foregroundStyle(KomaTheme.crimson)
                }
            }
            .padding(4)
        }
        .frame(width: 86, height: 62)
        .opacity(entry.flag == .reject ? 0.45 : 1.0)
        .overlay(
            RoundedRectangle(cornerRadius: 5, style: .continuous)
                .strokeBorder(
                    isActive ? KomaTheme.emerald : (isSelected ? KomaTheme.emerald.opacity(0.55) : KomaTheme.hairline),
                    lineWidth: isActive ? 2 : 1
                )
        )
        .task(id: "\(entry.path)|\(entry.isEdited)|\(refreshVersion)") {
            image = await thumbnailLoader.thumbnail(for: entry, longEdge: 200)
        }
    }
}
