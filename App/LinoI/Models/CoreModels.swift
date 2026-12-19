import Foundation

/// Debug validation must never read a real connection, Keychain token, draft,
/// sync queue or task outcome. The isolated bundle used by UI verification
/// supplies all four values in `LSEnvironment`; command-line launches may
/// override those same values through the process environment.
enum DebugRuntimeConfiguration {
    static func value(for key: String) -> String? {
        #if DEBUG
        if let value = ProcessInfo.processInfo.environment[key], !value.isEmpty {
            return value
        }
        if let environment = Bundle.main.object(forInfoDictionaryKey: "LSEnvironment") as? [String: Any],
           let value = environment[key] as? String,
           !value.isEmpty {
            return value
        }
        #endif
        return nil
    }

    static var dataRoot: URL? {
        guard let value = self.value(for: "LINOI_DEBUG_DATA_ROOT") else { return nil }
        return URL(fileURLWithPath: value, isDirectory: true)
    }

    static var defaults: UserDefaults? {
        guard let suite = value(for: "LINOI_DEBUG_DEFAULTS_SUITE") else { return nil }
        return UserDefaults(suiteName: suite)
    }

    static var isIsolated: Bool {
        dataRoot != nil || defaults != nil || value(for: "LINOI_DEBUG_BASE_URL") != nil || value(for: "LINOI_DEBUG_TOKEN") != nil
    }
}

/// Connection persistence policy is Foundation-only so its migration contract
/// can be tested without constructing SwiftUI application state.
enum ConnectionEndpoint {
    static let currentDefault = "https://ictw.linotsai.top"
    static let legacyDefault = "https://linoi.neluvee.top"

    static func migratedBaseURL(saved: String?) -> (value: String, shouldPersist: Bool) {
        guard let saved else { return (currentDefault, true) }
        if saved == legacyDefault { return (currentDefault, true) }
        return (saved, false)
    }
}

/// Backend checker-target values are protocol identifiers. Keeping them
/// outside author-facing V2 presentation code prevents wire terminology from
/// becoming UI copy while still letting both platforms classify a task.
enum ChapterCheckerTarget {
    static let visibleDraft = "visible_draft"
    static let generatedCandidate = "generated_candidate"
}

/// Turns the backend's wire timestamp into quiet, author-facing shelf copy.
/// Only the calendar date is used: older backends return a timezone-less
/// value, so interpreting the clock portion would create false day changes.
enum BookUpdatedAtPresentation {
    static func label(
        _ rawValue: String,
        currentDate: Date = Date(),
        calendar: Calendar = .current
    ) -> String {
        let datePart = rawValue.prefix(10).split(separator: "-", omittingEmptySubsequences: false)
        guard datePart.count == 3,
              let year = Int(datePart[0]),
              let month = Int(datePart[1]),
              let day = Int(datePart[2]),
              (1...12).contains(month),
              (1...31).contains(day) else {
            return "最近更新"
        }

        let today = calendar.dateComponents([.year, .month, .day], from: currentDate)
        if today.year == year, today.month == month, today.day == day {
            return "今天更新"
        }
        if today.year == year {
            return "\(month)月\(day)日更新"
        }
        return "\(year)年\(month)月\(day)日更新"
    }
}

enum JSONValue: Codable, Hashable, Sendable, CustomStringConvertible {
    case string(String)
    case number(Double)
    case bool(Bool)
    case object([String: JSONValue])
    case array([JSONValue])
    case null

    init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if container.decodeNil() {
            self = .null
        } else if let value = try? container.decode(String.self) {
            self = .string(value)
        } else if let value = try? container.decode(Bool.self) {
            self = .bool(value)
        } else if let value = try? container.decode(Double.self) {
            self = .number(value)
        } else if let value = try? container.decode([String: JSONValue].self) {
            self = .object(value)
        } else if let value = try? container.decode([JSONValue].self) {
            self = .array(value)
        } else {
            self = .null
        }
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case .string(let value):
            try container.encode(value)
        case .number(let value):
            try container.encode(value)
        case .bool(let value):
            try container.encode(value)
        case .object(let value):
            try container.encode(value)
        case .array(let value):
            try container.encode(value)
        case .null:
            try container.encodeNil()
        }
    }

    var description: String {
        switch self {
        case .string(let value):
            return value
        case .number(let value):
            if value.rounded() == value {
                return String(Int(value))
            }
            return String(value)
        case .bool(let value):
            return value ? "true" : "false"
        case .object(let value):
            return value
                .sorted { $0.key < $1.key }
                .map { "\($0.key)：\($0.value.description)" }
                .joined(separator: "\n")
        case .array(let value):
            return value.map(\.description).joined(separator: "、")
        case .null:
            return ""
        }
    }
}

enum WorkspaceTab: String, CaseIterable, Identifiable {
    case chapters = "章节"
    case characters = "人物"
    case settings = "设定"
    case agents = "Agent"
    var id: String { rawValue }
}

extension String {
    var checkerLabel: String {
        switch self {
        case "passed": return "通过"
        case "suspect": return "存疑"
        case "violation": return "明确越界"
        case "stale": return "检查已失效"
        case "unavailable": return "检查不可用"
        default: return self
        }
    }

    var linoStatusLabel: String {
        switch self {
        case "draft": return "草稿"
        case "writing": return "写作中"
        case "draft_ready": return "待接受"
        case "finalized": return "已完成"
        case "failed": return "失败"
        case "extracting": return "提取中"
        default: return self
        }
    }

    var linoAgentName: String {
        switch self {
        case "memory_selector": return "Memory Selector"
        case "writer": return "Writer"
        case "checker": return "Checker"
        case "extractor": return "Extractor"
        case "inspiration_creator": return "灵感创造师"
        default: return capitalized
        }
    }

    /// 后端时间戳统一解析入口。SQLite 经 SQLAlchemy 存取后返回的是丢了时区
    /// 标记的裸时间字符串（如 `"2026-07-11T05:57:11.827494"`，无 `Z`/偏移），
    /// 标准 `ISO8601DateFormatter` 解析它稳定返回 nil。后端 `utc_now()` 写库
    /// 前就是 UTC，所以裸字符串按 UTC 解释；同时保留标准 ISO8601（含时区）
    /// 分支，未来后端序列化换成带时区字符串也能直接命中。
    var linoBackendDate: Date? {
        let fractional = ISO8601DateFormatter()
        fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = fractional.date(from: self) { return date }
        if let date = ISO8601DateFormatter().date(from: self) { return date }
        // Some Foundation versions fail the ISO8601 fractional-seconds branch
        // for six-digit microseconds followed by `Z`, so keep an explicit UTC
        // fallback in addition to the timezone-less SQLite formats.
        for format in [
            "yyyy-MM-dd'T'HH:mm:ss.SSSSSS'Z'",
            "yyyy-MM-dd'T'HH:mm:ss.SSSSSS",
            "yyyy-MM-dd'T'HH:mm:ss",
        ] {
            let formatter = DateFormatter()
            formatter.locale = Locale(identifier: "en_US_POSIX")
            formatter.timeZone = TimeZone(identifier: "UTC")
            formatter.dateFormat = format
            if let date = formatter.date(from: self) { return date }
        }
        return nil
    }

    var linoShortDate: String {
        guard let date = linoBackendDate else { return "最近更新" }
        let rel = RelativeDateTimeFormatter()
        rel.locale = Locale(identifier: "zh_CN")
        rel.unitsStyle = .short
        return rel.localizedString(for: date, relativeTo: Date())
    }
}
