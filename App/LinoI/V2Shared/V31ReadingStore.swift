import SwiftUI

enum V31ReadingSpacing: String, CaseIterable {
    case compact, standard, relaxed

    var title: String {
        switch self {
        case .compact: "紧凑"
        case .standard: "适中"
        case .relaxed: "宽松"
        }
    }

    var multiplier: Double {
        switch self {
        case .compact: 1.65
        case .standard: 1.95
        case .relaxed: 2.25
        }
    }
}

enum V31ReadingTheme: String, CaseIterable {
    case warm, white, green, night

    var title: String {
        switch self {
        case .warm: "暖纸"
        case .white: "白色"
        case .green: "浅绿"
        case .night: "夜间"
        }
    }

    var paper: Color {
        switch self {
        case .warm: color(0xfaf6eb)
        case .white: color(0xffffff)
        case .green: color(0xeaf1e8)
        case .night: color(0x202226)
        }
    }

    var ink: Color {
        switch self {
        case .warm: color(0x3b3228)
        case .white: color(0x232427)
        case .green: color(0x263627)
        case .night: color(0xdedbd2)
        }
    }

    private func color(_ rgb: UInt32) -> Color {
        Color(red: Double((rgb >> 16) & 255) / 255,
              green: Double((rgb >> 8) & 255) / 255,
              blue: Double(rgb & 255) / 255)
    }
}

@MainActor
final class V31ReadingStore: ObservableObject {
    static let fontSizeRange: ClosedRange<Double> = 17...30
    private static let fontSizeKey = "linoi.reader.font-size"
    private static let lineSpacingKey = "linoi.reader.line-spacing"
    private static let themeKey = "linoi.reader.theme"
    private static let lastChapterPrefix = "linoi.reader.last-chapter"

    @Published var fontSize: Double {
        didSet {
            let bounded = Self.boundedFontSize(fontSize)
            if fontSize != bounded { fontSize = bounded }
            defaults.set(fontSize, forKey: Self.fontSizeKey)
        }
    }

    @Published var lineSpacing: V31ReadingSpacing {
        didSet { defaults.set(lineSpacing.rawValue, forKey: Self.lineSpacingKey) }
    }

    @Published var theme: V31ReadingTheme {
        didSet { defaults.set(theme.rawValue, forKey: Self.themeKey) }
    }

    private let defaults: UserDefaults
    /// A scrolling chapter can report dozens of offsets per second.
    private var visibleText: String?
    private var visibleFingerprint: String?

    init(defaults: UserDefaults? = nil) {
        let defaults = defaults ?? DebugRuntimeConfiguration.defaults ?? .standard
        self.defaults = defaults
        fontSize = Self.boundedFontSize(defaults.object(forKey: Self.fontSizeKey) as? Double ?? 21)
        lineSpacing = defaults.string(forKey: Self.lineSpacingKey).flatMap(V31ReadingSpacing.init(rawValue:)) ?? .standard
        theme = defaults.string(forKey: Self.themeKey).flatMap(V31ReadingTheme.init(rawValue:)) ?? .warm
    }

    func position(bookID: String, chapterID: String, text: String) -> Double {
        ReaderPositionStore.load(bookID: bookID, chapterID: chapterID,
                                 contentFingerprint: fingerprint(for: text), defaults: defaults) ?? 0
    }

    /// The offset is relative to the scrollable distance, between the first and last positions.
    func updatePosition(_ value: Double, bookID: String, chapterID: String, text: String) {
        guard value.isFinite, !text.isEmpty else { return }
        ReaderPositionStore.save(bookID: bookID, chapterID: chapterID, contentFingerprint: fingerprint(for: text),
                                 relativeOffset: value, defaults: defaults)
        markOpened(bookID: bookID, chapterID: chapterID)
    }

    func markOpened(bookID: String, chapterID: String) {
        let key = lastChapterKey(bookID)
        if defaults.string(forKey: key) != chapterID { defaults.set(chapterID, forKey: key) }
    }

    func lastChapterID(bookID: String) -> String? {
        defaults.string(forKey: lastChapterKey(bookID))
    }

    private func lastChapterKey(_ bookID: String) -> String { "\(Self.lastChapterPrefix).\(bookID)" }

    private func fingerprint(for text: String) -> String {
        if visibleText == text, let visibleFingerprint { return visibleFingerprint }
        let fingerprint = ReaderPositionStore.fingerprint(text)
        visibleText = text
        visibleFingerprint = fingerprint
        return fingerprint
    }

    private static func boundedFontSize(_ value: Double) -> Double {
        guard value.isFinite else { return 21 }
        return min(max(value, fontSizeRange.lowerBound), fontSizeRange.upperBound)
    }
}
