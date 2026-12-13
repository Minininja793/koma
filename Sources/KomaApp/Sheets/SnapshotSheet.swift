import KomaCore
import SwiftUI

/// Named non-destructive recipe Snapshot Manager for the active photo.
struct SnapshotSheet: View {
    @Bindable var model: StudioModel
    @Environment(\.dismiss) private var dismiss

    @UIState private var newSnapshotName: String = ""

    private var snapshots: [Snapshot] {
        model.activeSidecar?.snapshots ?? []
    }

    var body: some View {
        VStack(spacing: 0) {
            // Header
            HStack {
                Image(systemName: "camera.aperture")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(KomaTheme.emerald)
                Text("Recipe Snapshots")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(KomaTheme.textPrimary)
                Spacer()
                if let entry = model.activeEntry {
                    Text(entry.filename)
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(KomaTheme.textSecondary)
                }
            }
            .padding(.horizontal, 18)
            .padding(.vertical, 12)
            .background(KomaTheme.panelBackground)
            .overlay(Rectangle().frame(height: 1).foregroundStyle(KomaTheme.hairline), alignment: .bottom)

            VStack(spacing: 12) {
                // Create snapshot bar
                HStack(spacing: 8) {
                    TextField("Snapshot name (e.g. Moody Evening v2)", text: $newSnapshotName)
                        .textFieldStyle(.roundedBorder)
                        .font(.system(size: 12))
                        .onSubmit { saveSnapshot() }

                    Button("Save Snapshot") {
                        saveSnapshot()
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(KomaTheme.emerald)
                    .disabled(newSnapshotName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || model.activeEntry == nil)
                }

                // Saved snapshots list
                if snapshots.isEmpty {
                    VStack(spacing: 6) {
                        Spacer()
                        Image(systemName: "clock.arrow.circlepath")
                            .font(.system(size: 24))
                            .foregroundStyle(KomaTheme.textTertiary)
                        Text("No snapshots saved for this photo yet")
                            .font(.system(size: 12))
                            .foregroundStyle(KomaTheme.textSecondary)
                        Text("Save snapshots to compare alternate grades or checkpoint before big edits.")
                            .font(.system(size: 11))
                            .foregroundStyle(KomaTheme.textTertiary)
                            .multilineTextAlignment(.center)
                        Spacer()
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .background(KomaTheme.canvasBackground)
                    .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                } else {
                    ScrollView {
                        LazyVStack(spacing: 6) {
                            ForEach(snapshots.reversed()) { snap in
                                HStack(spacing: 10) {
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(snap.name)
                                            .font(.system(size: 12, weight: .medium))
                                            .foregroundStyle(KomaTheme.textPrimary)
                                        HStack(spacing: 8) {
                                            Text(snap.createdAt)
                                                .font(.system(size: 10, design: .monospaced))
                                                .foregroundStyle(KomaTheme.textTertiary)
                                            if let profile = snap.recipe.filmSim.profileId {
                                                Text(profile)
                                                    .font(.system(size: 10, weight: .medium))
                                                    .foregroundStyle(KomaTheme.emerald)
                                            }
                                        }
                                    }

                                    Spacer()

                                    Button("Restore") {
                                        model.restoreSnapshot(snap)
                                        dismiss()
                                    }
                                    .buttonStyle(.bordered)
                                    .controlSize(.small)

                                    Button {
                                        model.deleteSnapshot(snap)
                                    } label: {
                                        Image(systemName: "trash")
                                            .font(.system(size: 11))
                                    }
                                    .buttonStyle(.borderless)
                                    .foregroundStyle(KomaTheme.textTertiary)
                                    .help("Delete snapshot")
                                }
                                .padding(.horizontal, 12)
                                .padding(.vertical, 8)
                                .background(KomaTheme.canvasBackground)
                                .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                                .overlay(
                                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                                        .stroke(KomaTheme.hairline, lineWidth: 1)
                                )
                            }
                        }
                    }
                }
            }
            .padding(16)

            // Footer
            HStack {
                Spacer()
                Button("Done") { dismiss() }
                    .buttonStyle(.bordered)
                    .keyboardShortcut(.cancelAction)
            }
            .padding(.horizontal, 18)
            .padding(.vertical, 10)
            .background(KomaTheme.panelBackground)
            .overlay(Rectangle().frame(height: 1).foregroundStyle(KomaTheme.hairline), alignment: .top)
        }
        .frame(width: 440, height: 380)
        .background(KomaTheme.panelBackground)
    }

    private func saveSnapshot() {
        let trimmed = newSnapshotName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        model.createSnapshot(name: trimmed)
        newSnapshotName = ""
    }
}
