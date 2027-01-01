import SwiftUI

// MARK: - Clean-room macOS primitives

enum V2MacStyle {
    static let blue = V2DeskPalette.hex(0x087AFF)
    static let paper = Color(nsColor: .textBackgroundColor)

    static func rail(scheme: ColorScheme) -> Color {
        V2DeskPalette.hex(scheme == .dark ? 0x282A2D : 0xF2F3F6)
    }
}

struct V2MacBookCover: View {
    let title: String

    private var shade: Color {
        let colors: [UInt32] = [0x386A84, 0x5E536C, 0x586F5C, 0x815A53, 0x3C5875]
        let index = title.unicodeScalars.reduce(0) { ($0 + Int($1.value)) % colors.count }
        return V2DeskPalette.hex(colors[index])
    }

    var body: some View {
        GeometryReader { geometry in
            ZStack {
                LinearGradient(colors: [shade, shade.mix(with: .black, by: 0.35)], startPoint: .topTrailing, endPoint: .bottomLeading)
                Rectangle().fill(.white.opacity(0.13)).frame(width: 3)
                    .frame(maxWidth: .infinity, alignment: .leading)
                Text(title.trimmingCharacters(in: .whitespacesAndNewlines).prefix(1).description)
                    .font(.system(size: geometry.size.width * 0.42, weight: .semibold, design: .serif))
                    .foregroundStyle(.white.opacity(0.88))
            }
            .clipShape(UnevenRoundedRectangle(topLeadingRadius: 3, bottomLeadingRadius: 3, bottomTrailingRadius: 7, topTrailingRadius: 7))
            .shadow(color: .black.opacity(0.12), radius: 2, y: 2)
        }
        .accessibilityHidden(true)
    }
}

struct V2MacPersonBadge: View {
    let name: String

    var body: some View {
        Circle()
            .fill(V2MacStyle.blue.opacity(0.13))
            .overlay {
                Text(name.trimmingCharacters(in: .whitespacesAndNewlines).prefix(1).description)
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(V2MacStyle.blue)
            }
            .accessibilityHidden(true)
    }
}

struct V2MacDeskHairline: View {
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        Rectangle()
            .fill(V2DeskPalette.color(.line, scheme: colorScheme))
            .frame(height: 1)
    }
}

struct V2MacDeskButton: ButtonStyle {
    enum Kind { case primary, secondary, danger, quiet }
    let kind: Kind
    var compact = false

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.isEnabled) private var enabled

    func makeBody(configuration: Configuration) -> some View {
        let palette = V2MacDeskButtonPalette(kind: kind, scheme: colorScheme)
        configuration.label
            .font(V2DeskType.control(compact ? 11.5 : 12.5, weight: .medium))
            .foregroundStyle(palette.foreground)
            .padding(.horizontal, compact ? 11 : 15)
            .frame(minHeight: compact ? 28 : 39)
            .background(palette.background.opacity(configuration.isPressed ? 0.82 : 1))
            .overlay {
                RoundedRectangle(cornerRadius: V2DeskMetric.smallCornerRadius, style: .continuous)
                    .stroke(palette.border, lineWidth: 1)
            }
            .clipShape(RoundedRectangle(cornerRadius: V2DeskMetric.smallCornerRadius, style: .continuous))
            .contentShape(RoundedRectangle(cornerRadius: V2DeskMetric.smallCornerRadius, style: .continuous))
            .opacity(enabled ? 1 : 0.48)
    }
}

private struct V2MacDeskButtonPalette {
    let foreground: Color
    let background: Color
    let border: Color

    init(kind: V2MacDeskButton.Kind, scheme: ColorScheme) {
        let danger = V2DeskPalette.color(.danger, scheme: scheme)
        switch kind {
        case .primary:
            foreground = .white; background = V2MacStyle.blue; border = V2MacStyle.blue
        case .secondary:
            foreground = V2DeskPalette.color(.secondaryInk, scheme: scheme)
            background = .clear; border = V2DeskPalette.color(.strongLine, scheme: scheme)
        case .danger:
            foreground = danger; background = .clear; border = danger.opacity(0.38)
        case .quiet:
            foreground = V2DeskPalette.color(.secondaryInk, scheme: scheme)
            background = .clear; border = .clear
        }
    }
}

struct V2MacDeskIconButton: View {
    let symbol: String
    let label: String
    var disabled = false
    let action: () -> Void

    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 12, weight: .medium))
                .frame(width: 28, height: 28)
                .foregroundStyle(disabled
                    ? V2DeskPalette.color(.disabledInk, scheme: colorScheme)
                    : V2DeskPalette.color(.secondaryInk, scheme: colorScheme))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(disabled)
        .help(label)
        .accessibilityLabel(label)
    }
}

struct V2MacDeskStripeBackground: View {
    var body: some View {
        V2DeskStripeFill(lineWidth: 1.5, spacing: 6)
    }
}

struct V2MacDeskSectionLabel: View {
    let text: String
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        Text(text.uppercased())
            .font(V2DeskType.control(10, weight: .medium))
            .tracking(1.3)
            .foregroundStyle(V2DeskPalette.color(.metadataInk, scheme: colorScheme))
    }
}

struct V2MacDeskEmptyPrompt: View {
    let title: String
    let actionTitle: String
    let action: () -> Void
    var actionDisabled = false

    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        VStack(spacing: 13) {
            Text(title)
                .font(V2DeskType.prose(16))
                .foregroundStyle(V2DeskPalette.color(.tertiaryInk, scheme: colorScheme))
            Button(actionTitle, action: action)
                .buttonStyle(V2MacDeskButton(kind: .secondary))
                .disabled(actionDisabled)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .padding(36)
    }
}

struct V2MacFlowLayout: Layout {
    var spacing: CGFloat = 7

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let width = proposal.width ?? .greatestFiniteMagnitude
        var rowWidth: CGFloat = 0
        var rowHeight: CGFloat = 0
        var totalHeight: CGFloat = 0
        for view in subviews {
            let size = view.sizeThatFits(.unspecified)
            if rowWidth > 0 && rowWidth + spacing + size.width > width {
                totalHeight += rowHeight + spacing
                rowWidth = 0; rowHeight = 0
            }
            rowWidth += (rowWidth == 0 ? 0 : spacing) + size.width
            rowHeight = max(rowHeight, size.height)
        }
        return CGSize(width: proposal.width ?? rowWidth, height: totalHeight + rowHeight)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        var point = bounds.origin
        var rowHeight: CGFloat = 0
        for view in subviews {
            let size = view.sizeThatFits(.unspecified)
            if point.x > bounds.minX && point.x + spacing + size.width > bounds.maxX {
                point.x = bounds.minX
                point.y += rowHeight + spacing
                rowHeight = 0
            }
            if point.x > bounds.minX { point.x += spacing }
            view.place(at: point, proposal: ProposedViewSize(size))
            point.x += size.width
            rowHeight = max(rowHeight, size.height)
        }
    }
}

extension V2DeskTone {
    func v2MacColor(scheme: ColorScheme) -> Color {
        switch self {
        case .neutral: V2DeskPalette.color(.tertiaryInk, scheme: scheme)
        case .accent: V2DeskPalette.color(.accent, scheme: scheme)
        case .success: V2DeskPalette.color(.success, scheme: scheme)
        case .warning: V2DeskPalette.color(.warning, scheme: scheme)
        case .danger: V2DeskPalette.color(.danger, scheme: scheme)
        case .stale: V2DeskPalette.color(.disabledInk, scheme: scheme)
        }
    }
}
