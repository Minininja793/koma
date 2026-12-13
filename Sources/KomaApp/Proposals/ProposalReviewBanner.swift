import KomaCore
import SwiftUI

/// Non-blocking Proposal Review Banner anchored above the Develop Metal canvas whenever the active
/// photo has one or more pending agent proposals. Supports instant Original / A / B variant switching,
/// plain-English rationale inspection, live sidebar fine-tuning before accepting, Save as Snapshot,
/// Accept (single labeled Undo step), and Dismiss.
struct ProposalReviewBanner: View {
    @Bindable var model: StudioModel

    private static let variantLetters = ["A", "B", "C", "D", "E", "F", "G", "H"]

    var body: some View {
        let proposals = model.pendingProposals
        if proposals.isEmpty {
            EmptyView()
        } else {
            VStack(alignment: .leading, spacing: 8) {
                // Top row: Variant pills + Action buttons
                HStack(spacing: 8) {
                    HStack(spacing: 4) {
                        Image(systemName: "sparkles")
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(KomaTheme.amber)
                        Text("Agent Proposal")
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(KomaTheme.amber)
                    }

                    // Original vs Proposal A / B / ... pill strip
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 4) {
                            variantPill(
                                label: "Original",
                                subtitle: nil,
                                isSelected: model.activeProposalId == nil,
                                accent: KomaTheme.emerald
                            ) {
                                model.selectProposal(nil)
                            }

                            ForEach(Array(proposals.enumerated()), id: \.element.proposalId) { idx, proposal in
                                let letter = idx < Self.variantLetters.count ? Self.variantLetters[idx] : "\(idx + 1)"
                                variantPill(
                                    label: "\(letter): \(proposal.title)",
                                    subtitle: nil,
                                    isSelected: model.activeProposalId == proposal.proposalId,
                                    accent: KomaTheme.amber
                                ) {
                                    model.selectProposal(proposal.proposalId)
                                }
                            }
                        }
                    }

                    Spacer(minLength: 4)

                    if let active = model.activeProposal {
                        if model.isProposalTweaked {
                            Text("Tweaked")
                                .font(.system(size: 9, weight: .bold))
                                .padding(.horizontal, 6)
                                .padding(.vertical, 2)
                                .background(KomaTheme.emerald.opacity(0.22))
                                .foregroundStyle(KomaTheme.emerald)
                                .clipShape(Capsule())
                                .help("You adjusted sliders while previewing this proposal; Accept will commit your fine-tuned version.")
                        }

                        Button {
                            model.saveActiveProposalAsSnapshot()
                        } label: {
                            Label("Snapshot", systemImage: "camera.aperture")
                                .font(.system(size: 11, weight: .medium))
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                        .help("Save this proposed look as a Snapshot without replacing your current edit")

                        Button {
                            model.dismissActiveProposal()
                        } label: {
                            Text("Dismiss")
                                .font(.system(size: 11, weight: .medium))
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)

                        Button {
                            model.acceptActiveProposal()
                        } label: {
                            Label("Accept", systemImage: "checkmark")
                                .font(.system(size: 11, weight: .semibold))
                        }
                        .buttonStyle(.borderedProminent)
                        .tint(KomaTheme.emerald)
                        .controlSize(.small)
                        .help("Commit '\(active.title)' as your active recipe in a single Undo step (⌘Z reverts)")
                    }
                }

                // Rationale + changed-fields pills when a specific proposal is selected
                if let active = model.activeProposal {
                    HStack(alignment: .top, spacing: 10) {
                        Text(active.rationale.isEmpty ? "No rationale provided." : active.rationale)
                            .font(.system(size: 11))
                            .foregroundStyle(KomaTheme.textPrimary.opacity(0.92))
                            .lineLimit(2)
                            .fixedSize(horizontal: false, vertical: true)

                        Spacer(minLength: 8)

                        // Source agent + changed fields count
                        HStack(spacing: 5) {
                            let changedCount = model.activeChangedFields.count
                            if changedCount > 0 {
                                Text("\(changedCount) control\(changedCount == 1 ? "" : "s") changed")
                                    .font(.system(size: 10, weight: .medium, design: .monospaced))
                                    .foregroundStyle(KomaTheme.amber)
                                    .padding(.horizontal, 6)
                                    .padding(.vertical, 2)
                                    .background(KomaTheme.amber.opacity(0.14))
                                    .clipShape(Capsule())
                            }
                            Text(active.sourceAgent)
                                .font(.system(size: 9, weight: .medium, design: .monospaced))
                                .foregroundStyle(KomaTheme.textTertiary)
                        }
                    }
                } else {
                    Text("Viewing your current active edit. Click a proposal variant above to compare side-by-side or tweak sliders before accepting.")
                        .font(.system(size: 11))
                        .foregroundStyle(KomaTheme.textSecondary)
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .background(KomaTheme.amber.opacity(0.08))
            .overlay(
                Rectangle().frame(height: 1).foregroundStyle(KomaTheme.amber.opacity(0.32)),
                alignment: .bottom
            )
        }
    }

    private func variantPill(
        label: String,
        subtitle: String?,
        isSelected: Bool,
        accent: Color,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            Text(label)
                .font(.system(size: 11, weight: isSelected ? .semibold : .medium))
                .lineLimit(1)
                .padding(.horizontal, 9)
                .padding(.vertical, 4)
                .background(isSelected ? accent.opacity(0.24) : KomaTheme.cardBackground)
                .foregroundStyle(isSelected ? accent : KomaTheme.textSecondary)
                .clipShape(Capsule())
                .overlay(
                    Capsule()
                        .stroke(isSelected ? accent.opacity(0.75) : KomaTheme.hairline, lineWidth: 1)
                )
        }
        .buttonStyle(.plain)
    }
}
