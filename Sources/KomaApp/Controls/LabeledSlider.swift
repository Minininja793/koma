import SwiftUI

/// Pro studio slider with double-click-to-reset, Undo session hooks, plain-English hover tooltip,
/// and Milestone 5 Agent Proposal delta badge indicator.
struct LabeledSlider: View {
    let label: String
    let value: Double
    let range: ClosedRange<Double>
    let defaultValue: Double
    var step: Double? = nil
    var format: (Double) -> String = { v in
        v >= 0 ? String(format: "+%.0f", v) : String(format: "%.0f", v)
    }
    var helpText: String = ""
    var deltaBadge: ControlDeltaBadge? = nil
    var trackGradient: LinearGradient? = nil
    let onChanged: (Double) -> Void
    let onEditingBegan: () -> Void
    let onEditingEnded: () -> Void

    @UIState private var isDragging = false

    private var binding: Binding<Double> {
        Binding(
            get: { value },
            set: { newVal in
                let snapped: Double
                if let step, step > 0 {
                    snapped = (newVal / step).rounded() * step
                } else {
                    snapped = newVal
                }
                let clamped = max(range.lowerBound, min(range.upperBound, snapped))
                onChanged(clamped)
            }
        )
    }

    var body: some View {
        VStack(spacing: 3) {
            HStack(spacing: 5) {
                if deltaBadge != nil {
                    Circle()
                        .fill(KomaTheme.amber)
                        .frame(width: 5, height: 5)
                }
                Text(label)
                    .font(KomaTheme.controlLabelFont)
                    .foregroundStyle(abs(value - defaultValue) > 1e-4 ? KomaTheme.textPrimary : KomaTheme.textSecondary)
                    .onTapGesture(count: 2) {
                        onEditingBegan()
                        onChanged(defaultValue)
                        onEditingEnded()
                    }
                    .help(helpText.isEmpty ? "Double-click to reset \(label)" : "\(helpText)\n\nDouble-click label to reset.")

                Spacer(minLength: 4)

                if let badge = deltaBadge {
                    Text(badge.text)
                        .font(.system(size: 9, weight: .bold, design: .monospaced))
                        .foregroundStyle(Color.black)
                        .padding(.horizontal, 5)
                        .padding(.vertical, 1)
                        .background(KomaTheme.amber, in: Capsule())
                        .help("Proposed change for \(label)")
                }

                Text(format(value))
                    .font(KomaTheme.monoReadoutFont)
                    .foregroundStyle(abs(value - defaultValue) > 1e-4 ? KomaTheme.emerald : KomaTheme.textMuted)
                    .frame(minWidth: 44, alignment: .trailing)
                    .onTapGesture(count: 2) {
                        onEditingBegan()
                        onChanged(defaultValue)
                        onEditingEnded()
                    }
            }

            ZStack {
                if let trackGradient {
                    RoundedRectangle(cornerRadius: 2)
                        .fill(trackGradient)
                        .frame(height: 4)
                        .padding(.horizontal, 2)
                }

                Slider(
                    value: binding,
                    in: range,
                    onEditingChanged: { editing in
                        if editing && !isDragging {
                            isDragging = true
                            onEditingBegan()
                        } else if !editing && isDragging {
                            isDragging = false
                            onEditingEnded()
                        }
                    }
                )
                .controlSize(.mini)
                .tint(deltaBadge != nil ? KomaTheme.amber : KomaTheme.emerald)
            }
        }
        .help(helpText)
    }
}
