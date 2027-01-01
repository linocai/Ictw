import SwiftUI
import UIKit

// MARK: - Clean-room iOS controls

struct V2IOSPage: ViewModifier {
    func body(content: Content) -> some View {
        content
            .foregroundStyle(.primary)
            .tint(V2IOSColors.blue)
            .background(V2IOSColors.surface.ignoresSafeArea())
    }
}

extension View {
    func v2IOSPage() -> some View { modifier(V2IOSPage()) }

    func v2IOSPaper(_ token: V2DeskColorToken = .manuscriptPaper, corner: CGFloat = V2DeskMetric.cardCornerRadius) -> some View {
        modifier(V2IOSPaper(token: token, corner: corner))
    }
}

private struct V2IOSPaper: ViewModifier {
    let token: V2DeskColorToken
    let corner: CGFloat
    @Environment(\.colorScheme) private var colorScheme

    func body(content: Content) -> some View {
        content
            .background(V2DeskPalette.color(token, scheme: colorScheme), in: RoundedRectangle(cornerRadius: corner, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: corner, style: .continuous)
                    .stroke(V2DeskPalette.color(.line, scheme: colorScheme), lineWidth: 1)
            }
    }
}

struct V2IOSSectionLabel: View {
    let title: String
    var body: some View {
        Text(title)
            .font(V2DeskType.control(11, weight: .medium))
            .tracking(0.9)
            .foregroundStyle(Color.secondary)
    }
}

struct V2IOSBackButton: View {
    let action: () -> Void
    var label = "返回"

    var body: some View {
        Button(action: action) {
            Label(label, systemImage: "chevron.left")
                .font(.subheadline.weight(.medium))
                .foregroundStyle(V2IOSColors.blue)
                .frame(minHeight: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}

struct V2IOSPrimaryButton: View {
    let title: String
    var disabled = false
    var action: () -> Void
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        Button(action: action) {
            Text(title)
                .font(V2DeskType.control(14, weight: .medium))
                .frame(maxWidth: .infinity, minHeight: 48)
                .foregroundStyle(V2DeskPalette.color(.card, scheme: colorScheme))
                .background(V2DeskPalette.color(.ink, scheme: colorScheme), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        }
        .buttonStyle(.plain)
        .disabled(disabled)
        .opacity(disabled ? 0.45 : 1)
        .accessibilityHint(disabled ? "当前不可用" : "")
    }
}

struct V2IOSSecondaryButton: View {
    let title: String
    var tone: V2DeskTone = .neutral
    var action: () -> Void
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        Button(action: action) {
            Text(title)
                .font(V2DeskType.control(13, weight: .medium))
                .foregroundStyle(toneColor)
                .frame(maxWidth: .infinity, minHeight: 44)
                .overlay {
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .stroke(toneColor.opacity(0.42), lineWidth: 1)
                }
        }
        .buttonStyle(.plain)
    }

    private var toneColor: Color {
        switch tone {
        case .neutral: V2DeskPalette.color(.secondaryInk, scheme: colorScheme)
        case .accent: V2DeskPalette.color(.accent, scheme: colorScheme)
        case .success: V2DeskPalette.color(.success, scheme: colorScheme)
        case .warning: V2DeskPalette.color(.warning, scheme: colorScheme)
        case .danger: V2DeskPalette.color(.danger, scheme: colorScheme)
        case .stale: V2DeskPalette.color(.disabledInk, scheme: colorScheme)
        }
    }
}

struct V2IOSStripedSurface: View {
    var body: some View {
        V2DeskStripeFill(lineWidth: 2, spacing: 7)
            .allowsHitTesting(false)
    }
}

struct V2IOSShareSheet: UIViewControllerRepresentable {
    let urls: [URL]

    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: urls, applicationActivities: nil)
    }

    func updateUIViewController(_ uiViewController: UIActivityViewController, context: Context) {}
}

enum V2IOSExportFiles {
    static func write(_ files: [ExportFile]) throws -> [URL] {
        try files.map { file in
            let url = FileManager.default.temporaryDirectory.appendingPathComponent(file.filename)
            try file.text.write(to: url, atomically: true, encoding: .utf8)
            return url
        }
    }
}

extension String {
    var v2IOSTrimmed: String { trimmingCharacters(in: .whitespacesAndNewlines) }
}

enum V2IOSColors {
    static let blue = Color(red: 0, green: 0.43, blue: 0.91)
    static let surface = Color(uiColor: .systemBackground)
    static let fill = Color(uiColor: .secondarySystemBackground)
}

struct V2IOSDeskButton: View {
    enum Style { case primary, secondary, outline, danger }
    let title: String
    let symbol: String?
    let style: Style
    let minimumWidth: CGFloat?
    let disabled: Bool
    let action: () -> Void

    init(_ title: String, symbol: String? = nil, style: Style = .secondary,
         minimumWidth: CGFloat? = nil, disabled: Bool = false, action: @escaping () -> Void) {
        self.title = title
        self.symbol = symbol
        self.style = style
        self.minimumWidth = minimumWidth
        self.disabled = disabled
        self.action = action
    }

    var body: some View {
        Button(action: action) {
            HStack(spacing: 5) {
                if let symbol { Image(systemName: symbol) }
                Text(title)
            }
            .font(.subheadline.weight(style == .primary ? .semibold : .medium))
            .foregroundStyle(style == .primary || style == .danger ? Color.white : Color.primary)
            .padding(.horizontal, 12)
            .frame(minWidth: minimumWidth, minHeight: 44)
            .background(background, in: RoundedRectangle(cornerRadius: 12))
            .overlay {
                if style == .outline {
                    RoundedRectangle(cornerRadius: 12).strokeBorder(.quaternary, lineWidth: 1)
                }
            }
        }
        .buttonStyle(.plain)
        .disabled(disabled)
        .opacity(disabled ? 0.42 : 1)
    }

    private var background: Color {
        switch style {
        case .primary: V2IOSColors.blue
        case .secondary: V2IOSColors.fill
        case .outline: .clear
        case .danger: .red
        }
    }
}

extension View {
    func v2IOSDock() -> some View {
        padding(.horizontal, 16)
            .padding(.vertical, 10)
            .background(V2IOSColors.surface)
            .overlay(alignment: .top) { Divider() }
    }

    func v2IOSDeskSheetTitle(_ title: String) -> some View {
        modifier(V2IOSDeskSheetTitle(title: title))
    }
}

private struct V2IOSDeskSheetTitle: ViewModifier {
    @Environment(\.dismiss) private var dismiss
    let title: String

    func body(content: Content) -> some View {
        content
            .v2IOSPage()
            .v2IOSNoticeOverlay()
            .navigationTitle(title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成", action: dismiss.callAsFunction)
                }
            }
    }
}

struct V2IOSBookCover: View {
    let id: String
    let width: CGFloat

    var body: some View {
        let designs: [(Color, Color, String)] = [
            (.init(red: 0.13, green: 0.31, blue: 0.47), .init(red: 0.33, green: 0.55, blue: 0.56), "water.waves"),
            (.init(red: 0.30, green: 0.28, blue: 0.23), .init(red: 0.68, green: 0.49, blue: 0.33), "sun.horizon"),
            (.init(red: 0.20, green: 0.30, blue: 0.30), .init(red: 0.46, green: 0.61, blue: 0.43), "mountain.2")
        ]
        let design = designs[Int(id.utf8.reduce(UInt(0)) { $0 &+ UInt($1) } % UInt(designs.count))]
        RoundedRectangle(cornerRadius: width / 11)
            .fill(.linearGradient(colors: [design.0, design.1], startPoint: .topLeading, endPoint: .bottomTrailing))
            .overlay {
                Image(systemName: design.2)
                    .font(.system(size: width * 0.36, weight: .thin))
                    .foregroundStyle(.white.opacity(0.63))
            }
            .overlay(alignment: .leading) {
                Rectangle().fill(.black.opacity(0.13)).frame(width: width * 0.075).padding(.leading, width * 0.065)
            }
            .frame(width: width, height: width * 1.31)
            .clipShape(RoundedRectangle(cornerRadius: width / 11))
            .accessibilityHidden(true)
    }
}

struct V2IOSCharacterAvatar: View {
    let character: Character
    var diameter: CGFloat = 28

    var body: some View {
        let colors: [Color] = [.blue, .mint, .indigo, .orange, .teal]
        let seed = character.id.utf8.reduce(UInt(0)) { $0 &+ UInt($1) }
        let color = colors[Int(seed % UInt(colors.count))]
        Circle().fill(color.opacity(0.15))
            .overlay {
                Text(String(character.name.v2IOSTrimmed.prefix(1)))
                    .font(.system(size: diameter * 0.48, weight: .medium))
                    .foregroundStyle(color)
            }
            .frame(width: diameter, height: diameter)
            .accessibilityHidden(true)
    }
}
