import Foundation

struct ProjectImportResult: Codable, Hashable, Sendable {
    var bookID: String
    var title: String
    var warnings: [ProjectImportWarning]

    enum CodingKeys: String, CodingKey { case bookID = "book_id", title, warnings }
}

struct ProjectImportWarning: Codable, Hashable, Sendable {
    var code: String
    var message: String
}

/// One bounded, public aggregation for text export. It intentionally omits
/// author-hidden candidates and rejected evidence, and replaces the old
/// client-side N+1 chapter fetch loop.
struct BookExportData: Codable, Hashable, Sendable {
    var bookID: String
    var title: String
    var worldSetting: String
    var chapters: [BookExportChapter]
    var characters: [BookExportCharacter]

    enum CodingKeys: String, CodingKey {
        case bookID = "book_id"
        case title, chapters, characters
        case worldSetting = "world_setting"
    }
}

struct BookExportChapter: Codable, Hashable, Sendable {
    var id: String
    var index: Int
    var title: String
    var draftText: String
    var userPrompt: String?
    var status: String
    enum CodingKeys: String, CodingKey { case id, index, title, status; case draftText = "draft_text"; case userPrompt = "user_prompt" }
}

struct BookExportCharacter: Codable, Hashable, Sendable {
    var id: String
    var name: String
    var role: String
    var fixedProfile: String
    enum CodingKeys: String, CodingKey { case id, name, role; case fixedProfile = "fixed_profile" }
}

enum ExportFormat: String, CaseIterable, Identifiable, Sendable {
    case plainText, markdown
    var id: String { rawValue }
    var fileExtension: String { self == .markdown ? "md" : "txt" }
    var label: String { self == .markdown ? "Markdown" : "纯文本" }
}

enum ExportScope: String, CaseIterable, Identifiable, Sendable {
    case accepted, all, current
    var id: String { rawValue }
    var label: String {
        switch self { case .accepted: "已接受章节"; case .all: "全部章节"; case .current: "本章" }
    }
}

/// Presentation-only scope policy. The composer still accepts every scope so
/// existing callers retain their export semantics; a book-level surface simply
/// must not offer a chapter that it cannot identify.
enum ExportPresentationPolicy {
    static func availableScopes(currentChapterID: String?) -> [ExportScope] {
        var scopes: [ExportScope] = [.accepted, .all]
        if currentChapterID?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false {
            scopes.append(.current)
        }
        return scopes
    }
}

struct ExportFile: Hashable, Sendable {
    var filename: String
    var text: String
}

/// Pure composer deliberately consumes only chapter prose and fixed book data;
enum ExportComposer {
    static func chapters(for scope: ExportScope, chapters: [Chapter], currentID: String?) -> [Chapter] {
        switch scope {
        case .accepted: chapters.filter { $0.status == "finalized" }
        case .all: chapters
        case .current: chapters.filter { $0.id == currentID }
        }
    }

    static func compose(
        book: Book,
        chapters: [Chapter],
        characters: [Character],
        format: ExportFormat,
        includeWorld: Bool,
        includeCharacters: Bool,
        separateChapters: Bool
    ) -> [ExportFile] {
        let sorted = chapters.sorted { $0.index < $1.index }
        let base = safeFilename(book.title.isEmpty ? "LinoI书稿" : book.title)
        if separateChapters {
            var files: [ExportFile] = []
            if let settings = companionSettingsText(
                book: book, characters: characters, format: format,
                includeWorld: includeWorld, includeCharacters: includeCharacters
            ) {
                files.append(ExportFile(filename: "\(base)-设定.\(format.fileExtension)", text: settings))
            }
            files.append(contentsOf: sorted.map { chapter in
                ExportFile(filename: "\(base)-第\(chapter.index)章.\(format.fileExtension)", text: chapterText(chapter, format: format, includeHeading: true))
            })
            return files
        }
        var parts: [String] = []
        if format == .markdown { parts.append("# \(book.title.isEmpty ? "未命名书籍" : book.title)") }
        else { parts.append(book.title.isEmpty ? "未命名书籍" : book.title) }
        if includeWorld, !book.worldSetting.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            parts.append(format == .markdown ? "## 世界观\n\n\(book.worldSetting)" : "世界观\n\(book.worldSetting)")
        }
        if includeCharacters, !characters.isEmpty {
            let rows = characters.sorted { $0.name < $1.name }.map { character in
                format == .markdown
                    ? "- **\(character.name)**（身份：\(character.role.isEmpty ? "未填写" : character.role)）\n  \(character.fixedProfile)"
                    : "\(character.name)（身份：\(character.role.isEmpty ? "未填写" : character.role)）\n\(character.fixedProfile)"
            }
            parts.append((format == .markdown ? "## 人物设定\n\n" : "人物设定\n") + rows.joined(separator: "\n\n"))
        }
        parts.append(contentsOf: sorted.map { chapterText($0, format: format, includeHeading: true) })
        return [ExportFile(filename: "\(base).\(format.fileExtension)", text: parts.joined(separator: "\n\n"))]
    }

    private static func chapterText(_ chapter: Chapter, format: ExportFormat, includeHeading: Bool) -> String {
        let title = chapter.title.isEmpty ? "第 \(chapter.index) 章" : "第 \(chapter.index) 章 \(chapter.title)"
        guard includeHeading else { return chapter.draftText }
        return format == .markdown ? "## \(title)\n\n\(chapter.draftText)" : "\(title)\n\n\(chapter.draftText)"
    }

    /// In per-chapter mode fixed material is emitted once as a companion
    /// instead of being silently dropped or repeated in every chapter file.
    private static func companionSettingsText(
        book: Book, characters: [Character], format: ExportFormat,
        includeWorld: Bool, includeCharacters: Bool
    ) -> String? {
        var parts: [String] = []
        if includeWorld, !book.worldSetting.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            parts.append(format == .markdown ? "## 世界观\n\n\(book.worldSetting)" : "世界观\n\(book.worldSetting)")
        }
        if includeCharacters, !characters.isEmpty {
            let rows = characters.sorted { $0.name < $1.name }.map { character in
                format == .markdown
                    ? "- **\(character.name)**（身份：\(character.role.isEmpty ? "未填写" : character.role)）\n  \(character.fixedProfile)"
                    : "\(character.name)（身份：\(character.role.isEmpty ? "未填写" : character.role)）\n\(character.fixedProfile)"
            }
            parts.append((format == .markdown ? "## 人物设定\n\n" : "人物设定\n") + rows.joined(separator: "\n\n"))
        }
        guard !parts.isEmpty else { return nil }
        let title = book.title.isEmpty ? "未命名书籍" : book.title
        return (format == .markdown ? "# \(title)" : title) + "\n\n" + parts.joined(separator: "\n\n")
    }

    private static func safeFilename(_ name: String) -> String {
        name.replacingOccurrences(of: "/", with: "-")
    }
}

enum ExportContent: String, CaseIterable, Identifiable, Sendable {
    case prose, bibles, settings
    var id: String { rawValue }
    var label: String {
        switch self {
        case .prose: "正文"
        case .bibles: "各章 Bible"
        case .settings: "人物卡与世界观"
        }
    }

    enum Failure: LocalizedError {
        case missingBibles, empty
        var errorDescription: String? {
            switch self {
            case .missingBibles: "服务器没有提供完整的 Bible，请更新服务端后重试。"
            case .empty: "所选范围没有可导出的内容。"
            }
        }
    }

    func supplement(from data: BookExportData) throws -> ExportFile {
        var sections: [String] = []
        switch self {
        case .bibles:
            for chapter in data.chapters.sorted(by: { $0.index < $1.index }) {
                guard let bible = chapter.userPrompt else { throw Failure.missingBibles }
                sections.append("第 \(chapter.index) 章 \(chapter.title)\n\n\(bible)")
            }
        case .settings:
            sections.append("世界观\n\n\(data.worldSetting)")
            sections.append("人物卡")
            for person in data.characters {
                let role = person.role.isEmpty ? "" : "（\(person.role)）"
                sections.append("\(person.name)\(role)\n\(person.fixedProfile)")
            }
        case .prose: throw Failure.empty
        }
        guard !sections.isEmpty else { throw Failure.empty }
        let title = data.title.isEmpty ? "未命名书籍" : data.title
        let base = title.replacingOccurrences(of: "/", with: "-").replacingOccurrences(of: ":", with: "-")
        return ExportFile(filename: "\(base)-\(label).txt", text: ([title] + sections).joined(separator: "\n\n"))
    }
}
