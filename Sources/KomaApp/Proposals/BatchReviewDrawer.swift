import AppKit
import KomaCore
import SwiftUI

/// Drawer/Sheet reviewing multi-photo agent proposal batches grouped by `batch_id`.
/// Lets the user inspect each photo's thumbnail, rationale, and changed controls, toggle
/// individual checkboxes, jump to a photo in Develop, and Accept Selected or Dismiss Batch.
struct BatchReviewDrawer: View {
    @Bindable var model: StudioModel
    @Environment(\.dismiss) private var dismiss

    @UIState private var selectedBatchId: String?
    @UIState private var checkedItemIds: Set<String> = []

    private var activeGroup: BatchProposalGroup? {
        if let selectedBatchId,
           let match = model.batchGroups.first(where: { $0.batchId == selectedBatchId })
        {
            return match
        }
        return model.batchGroups.first
    }

    var body: some View {
        VStack(spacing: 0) {
            // Header
            HStack(spacing: 10) {
                Image(systemName: "sparkles.rectangle.stack")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(KomaTheme.amber)
                Text("Agent Batch Proposal Review")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(KomaTheme.textPrimary)

                Spacer()

                if model.batchGroups.count > 1 {
                    Picker("Batch", selection: Binding(
                        get: { activeGroup?.batchId ?? "" },
                        set: { newId in
                            selectedBatchId = newId
                            syncCheckedItems(for: newId)
                        }
                    )) {
                        ForEach(model.batchGroups) { group in
                            Text("\(group.title) (\(group.items.count))").tag(group.batchId)
                        }
                    }
                    .labelsHidden()
                    .pickerStyle(.menu)
                    .frame(width: 210)
                }

                Button("Close") { dismiss() }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .keyboardShortcut(.cancelAction)
            }
            .padding(.horizontal, 18)
            .padding(.vertical, 12)
            .background(KomaTheme.panelBackground)
            .overlay(Rectangle().frame(height: 1).foregroundStyle(KomaTheme.hairline), alignment: .bottom)

            if let group = activeGroup {
                // Batch metadata bar
                HStack(spacing: 10) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(group.title)
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundStyle(KomaTheme.textPrimary)
                        Text("Batch ID: \(group.batchId) · Agent: \(group.sourceAgent) · \(group.items.count) photos")
                            .font(.system(size: 10, design: .monospaced))
                            .foregroundStyle(KomaTheme.textTertiary)
                    }

                    Spacer()

                    StudioPillButton(
                        title: "Select All",
                        isActive: checkedItemIds.count == group.items.count
                    ) {
                        checkedItemIds = Set(group.items.map(\.id))
                    }
                    StudioPillButton(
                        title: "None",
                        isActive: checkedItemIds.isEmpty
                    ) {
                        checkedItemIds = []
                    }
                }
                .padding(.horizontal, 18)
                .padding(.vertical, 9)
                .background(KomaTheme.canvasBackground)
                .overlay(Rectangle().frame(height: 1).foregroundStyle(KomaTheme.hairline), alignment: .bottom)

                // Batch item cards
                ScrollView {
                    LazyVStack(spacing: 8) {
                        ForEach(group.items) { item in
                            BatchProposalItemRow(
                                model: model,
                                item: item,
                                isChecked: checkedItemIds.contains(item.id),
                                onToggle: {
                                    if checkedItemIds.contains(item.id) {
                                        checkedItemIds.remove(item.id)
                                    } else {
                                        checkedItemIds.insert(item.id)
                                    }
                                },
                                onInspect: {
                                    model.selectActivePhoto(path: item.photoPath, openDevelop: true)
                                    model.selectProposal(item.proposal.proposalId)
                                    dismiss()
                                }
                            )
                        }
                    }
                    .padding(14)
                }

                // Footer actions
                let selectedCount = group.items.filter { checkedItemIds.contains($0.id) }.count
                HStack(spacing: 10) {
                    Button("Dismiss Entire Batch") {
                        model.dismissBatchProposals(batchId: group.batchId)
                        if model.batchGroups.isEmpty {
                            dismiss()
                        } else if let next = model.batchGroups.first {
                            selectedBatchId = next.batchId
                            syncCheckedItems(for: next.batchId)
                        }
                    }
                    .buttonStyle(.bordered)

                    Spacer()

                    Button {
                        model.acceptBatchProposals(batchId: group.batchId, selectedItemIds: checkedItemIds)
                        if model.batchGroups.isEmpty {
                            dismiss()
                        } else if let next = model.batchGroups.first {
                            selectedBatchId = next.batchId
                            syncCheckedItems(for: next.batchId)
                        }
                    } label: {
                        Label("Accept Selected (\(selectedCount))", systemImage: "checkmark.circle.fill")
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(KomaTheme.emerald)
                    .disabled(selectedCount == 0)
                    .keyboardShortcut(.defaultAction)
                }
                .padding(.horizontal, 18)
                .padding(.vertical, 12)
                .background(KomaTheme.panelBackground)
                .overlay(Rectangle().frame(height: 1).foregroundStyle(KomaTheme.hairline), alignment: .top)
            } else {
                VStack(spacing: 8) {
                    Spacer()
                    Image(systemName: "checkmark.seal")
                        .font(.system(size: 28))
                        .foregroundStyle(KomaTheme.emerald)
                    Text("No pending batch proposals")
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(KomaTheme.textPrimary)
                    Text("Multi-photo proposals submitted via Koma MCP will appear here.")
                        .font(.system(size: 11))
                        .foregroundStyle(KomaTheme.textSecondary)
                    Spacer()
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .frame(width: 660, height: 520)
        .background(KomaTheme.panelBackground)
        .onAppear {
            if let first = model.batchGroups.first {
                selectedBatchId = first.batchId
                syncCheckedItems(for: first.batchId)
            }
        }
    }

    private func syncCheckedItems(for batchId: String) {
        if let group = model.batchGroups.first(where: { $0.batchId == batchId }) {
            checkedItemIds = Set(group.items.map(\.id))
        } else {
            checkedItemIds = []
        }
    }
}

private struct BatchProposalItemRow: View {
    let model: StudioModel
    let item: BatchProposalItem
    let isChecked: Bool
    let onToggle: () -> Void
    let onInspect: () -> Void

    @UIState private var thumbnail: NSImage?

    var body: some View {
        HStack(spacing: 12) {
            Button(action: onToggle) {
                Image(systemName: isChecked ? "checkmark.square.fill" : "square")
                    .font(.system(size: 15))
                    .foregroundStyle(isChecked ? KomaTheme.emerald : KomaTheme.textTertiary)
            }
            .buttonStyle(.plain)

            // Thumbnail
            ZStack {
                KomaTheme.canvasBackground
                if let thumbnail {
                    Image(nsImage: thumbnail)
                        .resizable()
                        .aspectRatio(contentMode: .fill)
                } else {
                    Image(systemName: "photo")
                        .foregroundStyle(KomaTheme.textTertiary)
                }
            }
            .frame(width: 74, height: 54)
            .clipShape(RoundedRectangle(cornerRadius: 4, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 4, style: .continuous)
                    .stroke(KomaTheme.hairline, lineWidth: 1)
            )

            // Details
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Text(item.filename)
                        .font(.system(size: 12, weight: .semibold, design: .monospaced))
                        .foregroundStyle(KomaTheme.textPrimary)
                    if let profile = item.proposal.proposedRecipe.filmSim.profileId {
                        Text(profile)
                            .font(.system(size: 9, weight: .semibold))
                            .padding(.horizontal, 5)
                            .padding(.vertical, 1)
                            .background(KomaTheme.emerald.opacity(0.18))
                            .foregroundStyle(KomaTheme.emerald)
                            .clipShape(Capsule())
                    }
                }

                Text(item.proposal.rationale.isEmpty ? item.proposal.title : item.proposal.rationale)
                    .font(.system(size: 11))
                    .foregroundStyle(KomaTheme.textSecondary)
                    .lineLimit(2)

                if !item.proposal.changedFields.isEmpty {
                    let previewFields = item.proposal.changedFields.prefix(5).joined(separator: ", ")
                    let suffix = item.proposal.changedFields.count > 5 ? " +\(item.proposal.changedFields.count - 5)" : ""
                    Text("Changed: \(previewFields)\(suffix)")
                        .font(.system(size: 9, design: .monospaced))
                        .foregroundStyle(KomaTheme.amber)
                        .lineLimit(1)
                }
            }

            Spacer(minLength: 4)

            Button("Inspect") {
                onInspect()
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
            .help("Open this photo in Develop to inspect Before/After and tweak sliders")
        }
        .padding(10)
        .background(isChecked ? KomaTheme.cardBackground : KomaTheme.canvasBackground.opacity(0.7))
        .clipShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 7, style: .continuous)
                .stroke(isChecked ? KomaTheme.emerald.opacity(0.35) : KomaTheme.hairline, lineWidth: 1)
        )
        .task(id: item.photoPath) {
            if let entry = model.entries.first(where: { $0.path == item.photoPath }) {
                thumbnail = await model.thumbnailLoader.thumbnail(for: entry, longEdge: 200)
            }
        }
    }
}
