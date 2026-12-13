import KomaCore
import SwiftUI

/// Compact non-destructive banner surfacing an agent's culling suggestion (`agent_cull_suggestion`)
/// without ever overwriting the user's own rating or Pick/Reject flag until explicitly applied.
struct CullingSuggestionBanner: View {
    let suggestion: AgentCullSuggestion
    let onApply: () -> Void
    let onDismiss: () -> Void

    private var summaryText: String {
        var parts: [String] = []
        if let flag = suggestion.suggestedFlag {
            switch flag {
            case .pick: parts.append("Pick")
            case .reject: parts.append("Reject")
            case .unflagged: parts.append("Unflagged")
            }
        }
        if let rating = suggestion.suggestedRating {
            parts.append("\(rating)★")
        }
        return parts.isEmpty ? "Review" : parts.joined(separator: " · ")
    }

    var body: some View {
        HStack(spacing: 10) {
            HStack(spacing: 5) {
                Image(systemName: "flag.badge.ellipsis")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(KomaTheme.cobalt)
                Text("AI Cull: \(summaryText)")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(KomaTheme.cobalt)
            }

            if !suggestion.rationale.isEmpty {
                Text(suggestion.rationale)
                    .font(.system(size: 11))
                    .foregroundStyle(KomaTheme.textSecondary)
                    .lineLimit(1)
                    .truncationMode(.tail)
            }

            Spacer(minLength: 6)

            Button("Ignore") {
                onDismiss()
            }
            .buttonStyle(.bordered)
            .controlSize(.small)

            Button("Apply Suggestion") {
                onApply()
            }
            .buttonStyle(.borderedProminent)
            .tint(KomaTheme.cobalt)
            .controlSize(.small)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
        .background(KomaTheme.cobalt.opacity(0.09))
        .overlay(
            Rectangle().frame(height: 1).foregroundStyle(KomaTheme.cobalt.opacity(0.30)),
            alignment: .bottom
        )
    }
}
