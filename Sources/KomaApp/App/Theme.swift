import SwiftUI

/// Property-wrapper alias for `SwiftUI.State<Value>` so Swift 6.4+ CLT (which omits
/// Xcode's `SwiftUIMacros` plugin binary on macOS 27.2 SDK) resolves to the classic
/// `@propertyWrapper public struct State<Value>` rather than `SwiftUIMacros.StateMacro`.
typealias UIState<Value> = SwiftUI.State<Value>

/// Neutral Dark Studio design tokens matching specification.md §6.1:
/// Strictly neutral dark grays so surrounding UI chrome never biases color perception,
/// paired with subtle Fujifilm emerald and amber functional accents.
enum KomaTheme {
    // Surfaces
    static let canvasBackground = Color(hex: 0x1A1A1A)
    static let panelBackground = Color(hex: 0x242424)
    static let elevatedSurface = Color(hex: 0x2B2B2B)
    static let cardBackground = elevatedSurface
    static let controlBackground = Color(hex: 0x303030)
    static let hairline = Color(hex: 0x333333)
    static let strongHairline = Color(hex: 0x444444)

    // Typography
    static let textPrimary = Color(hex: 0xE8E8E8)
    static let textSecondary = Color(hex: 0x9E9E9E)
    static let textMuted = Color(hex: 0x6E6E6E)
    static let textTertiary = textMuted

    // Functional Fujifilm Accents
    static let emerald = Color(hex: 0x2DB573)       // Fujifilm green accent (active selection, Pick, Accept)
    static let emeraldSoft = Color(hex: 0x2DB573).opacity(0.18)
    static let amber = Color(hex: 0xE5A23C)         // Agent proposals, delta badges, star ratings
    static let amberSoft = Color(hex: 0xE5A23C).opacity(0.18)
    static let crimson = Color(hex: 0xE05252)       // Reject flag, highlight clipping
    static let cobalt = Color(hex: 0x3B82F6)        // Shadow clipping, info badges

    // Typography helpers
    static let sectionTitleFont = Font.system(size: 11, weight: .semibold)
    static let controlLabelFont = Font.system(size: 11, weight: .medium)
    static let monoReadoutFont = Font.system(size: 11, weight: .regular, design: .monospaced)
    static let badgeFont = Font.system(size: 10, weight: .semibold, design: .rounded)
}

extension Color {
    init(hex: UInt32, opacity: Double = 1.0) {
        let r = Double((hex >> 16) & 0xFF) / 255.0
        let g = Double((hex >> 8) & 0xFF) / 255.0
        let b = Double(hex & 0xFF) / 255.0
        self.init(.sRGB, red: r, green: g, blue: b, opacity: opacity)
    }
}

/// Collapsible right-sidebar studio card with neutral chrome and optional agent-change dot.
struct CollapsibleStudioCard<Content: View>: View {
    let title: String
    let systemImage: String
    var hasChanges: Bool = false
    var resetAction: (() -> Void)? = nil
    @Binding var isExpanded: Bool
    @ViewBuilder let content: () -> Content

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 6) {
                Button {
                    withAnimation(.easeInOut(duration: 0.14)) {
                        isExpanded.toggle()
                    }
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: isExpanded ? "chevron.down" : "chevron.right")
                            .font(.system(size: 9, weight: .bold))
                            .foregroundStyle(KomaTheme.textMuted)
                            .frame(width: 10)
                        Image(systemName: systemImage)
                            .font(.system(size: 11))
                            .foregroundStyle(KomaTheme.textSecondary)
                        Text(title.uppercased())
                            .font(KomaTheme.sectionTitleFont)
                            .tracking(0.5)
                            .foregroundStyle(KomaTheme.textPrimary)
                        if hasChanges {
                            Circle()
                                .fill(KomaTheme.amber)
                                .frame(width: 6, height: 6)
                                .help("Modified in active Agent Proposal")
                        }
                        Spacer(minLength: 4)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)

                if let resetAction {
                    Button(action: resetAction) {
                        Image(systemName: "arrow.counterclockwise")
                            .font(.system(size: 10, weight: .medium))
                            .foregroundStyle(KomaTheme.textMuted)
                    }
                    .buttonStyle(.plain)
                    .help("Reset \(title) to neutral defaults")
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .background(KomaTheme.elevatedSurface.opacity(0.65))

            if isExpanded {
                VStack(alignment: .leading, spacing: 10) {
                    content()
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 10)
            }
        }
        .background(KomaTheme.panelBackground)
        .overlay(
            Rectangle()
                .frame(height: 1)
                .foregroundStyle(KomaTheme.hairline),
            alignment: .bottom
        )
    }
}

/// Small studio pill toggle used in toolbars and filter bars.
struct StudioPillButton: View {
    let title: String
    var systemImage: String? = nil
    let isActive: Bool
    var activeColor: Color = KomaTheme.emerald
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 4) {
                if let systemImage {
                    Image(systemName: systemImage)
                        .font(.system(size: 11, weight: .medium))
                }
                Text(title)
                    .font(.system(size: 11, weight: .medium))
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
            .foregroundStyle(isActive ? Color.black : KomaTheme.textPrimary)
            .background(
                RoundedRectangle(cornerRadius: 5, style: .continuous)
                    .fill(isActive ? activeColor : KomaTheme.controlBackground)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 5, style: .continuous)
                    .strokeBorder(isActive ? activeColor : KomaTheme.hairline, lineWidth: 1)
            )
        }
        .buttonStyle(.plain)
    }
}
