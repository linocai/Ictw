import Foundation

struct ChapterLink: Codable, Hashable, Sendable {
    var characterId: String

    enum CodingKeys: String, CodingKey {
        case characterId = "character_id"
    }
}

struct Chapter: Codable, Identifiable, Hashable, Sendable {
    let id: String
    let bookId: String
    let index: Int
    var title: String
    var userPrompt: String
    var targetWordCount: Int
    var authorNote: String
    var draftText: String
    var status: String
    var source: String
    var updatedAt: String
    var characterLinks: [ChapterLink]
    var contentRevision: Int = 0

    enum CodingKeys: String, CodingKey {
        case id, index, title, status, source
        case bookId = "book_id"
        case userPrompt = "user_prompt"
        case targetWordCount = "target_word_count"
        case authorNote = "author_note"
        case legacyChapterStyle = "chapter_style"
        case draftText = "draft_text"
        case updatedAt = "updated_at"
        case characterLinks = "character_links"
        case contentRevision = "content_revision"
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(String.self, forKey: .id)
        bookId = try container.decode(String.self, forKey: .bookId)
        index = try container.decode(Int.self, forKey: .index)
        title = try container.decode(String.self, forKey: .title)
        userPrompt = try container.decode(String.self, forKey: .userPrompt)
        targetWordCount = try container.decodeIfPresent(Int.self, forKey: .targetWordCount) ?? 3000
        authorNote = try container.decodeIfPresent(String.self, forKey: .authorNote)
            ?? container.decodeIfPresent(String.self, forKey: .legacyChapterStyle)
            ?? ""
        draftText = try container.decode(String.self, forKey: .draftText)
        status = try container.decode(String.self, forKey: .status)
        source = try container.decode(String.self, forKey: .source)
        updatedAt = try container.decode(String.self, forKey: .updatedAt)
        characterLinks = try container.decodeIfPresent([ChapterLink].self, forKey: .characterLinks) ?? []
        contentRevision = try container.decodeIfPresent(Int.self, forKey: .contentRevision) ?? 0
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(id, forKey: .id)
        try container.encode(bookId, forKey: .bookId)
        try container.encode(index, forKey: .index)
        try container.encode(title, forKey: .title)
        try container.encode(userPrompt, forKey: .userPrompt)
        try container.encode(targetWordCount, forKey: .targetWordCount)
        try container.encode(authorNote, forKey: .authorNote)
        try container.encode(draftText, forKey: .draftText)
        try container.encode(status, forKey: .status)
        try container.encode(source, forKey: .source)
        try container.encode(updatedAt, forKey: .updatedAt)
        try container.encode(characterLinks, forKey: .characterLinks)
        try container.encode(contentRevision, forKey: .contentRevision)
    }
}

struct ChapterSummary: Codable, Identifiable, Hashable, Sendable {
    let id: String
    let bookId: String
    let index: Int
    var title: String
    var status: String
    var source: String
    var updatedAt: String
    var contentRevision: Int = 0

    enum CodingKeys: String, CodingKey {
        case id, index, title, status, source
        case bookId = "book_id"
        case updatedAt = "updated_at"
        case contentRevision = "content_revision"
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(String.self, forKey: .id)
        bookId = try container.decode(String.self, forKey: .bookId)
        index = try container.decode(Int.self, forKey: .index)
        title = try container.decode(String.self, forKey: .title)
        status = try container.decode(String.self, forKey: .status)
        source = try container.decode(String.self, forKey: .source)
        updatedAt = try container.decode(String.self, forKey: .updatedAt)
        contentRevision = try container.decodeIfPresent(Int.self, forKey: .contentRevision) ?? 0
    }

    init(
        id: String, bookId: String, index: Int, title: String, status: String,
        source: String, updatedAt: String, contentRevision: Int = 0
    ) {
        self.id = id; self.bookId = bookId; self.index = index; self.title = title
        self.status = status; self.source = source; self.updatedAt = updatedAt
        self.contentRevision = contentRevision
    }
}

/// Finalized prose is immutable until the Backend has accepted an explicit
/// reopen. Keep this policy shared so UI affordances and Store mutations agree.
enum ChapterEditingPolicy {
    static func canEdit(_ chapter: Chapter?) -> Bool {
        guard let chapter else { return false }
        return chapter.status != "finalized"
    }

    static func blocksMutation(phase: ChapterWritingPhase, saving: Bool, checking: Bool) -> Bool {
        if saving || checking || phase.isActive { return true }
        if case .failed(_, _, let stage) = phase, stage == nil { return true }
        return false
    }
}

struct V31DraftParagraph: Identifiable, Equatable {
    let id: Int
    let text: String
}

struct V31DraftEdit: Equatable {
    let chapterID: String
    let editorID: UUID
    let localRevision: UInt64
    let originalText: String

    var paragraphs: [V31DraftParagraph] {
        lines.enumerated().compactMap { index, line in
            guard line.contains(where: { !$0.isWhitespace }) else { return nil }
            return V31DraftParagraph(id: index, text: String(line))
        }
    }

    func removingParagraphs(_ ids: Set<Int>) -> String? {
        let available = Set(paragraphs.map(\.id))
        guard !ids.isEmpty, ids.isStrictSubset(of: available) else { return nil }

        let separators = Array(originalText.filter(\.isNewline))
        let retained = lines.enumerated().filter { !ids.contains($0.offset) }
        var output = ""
        for (position, line) in retained.enumerated() {
            output += line.element
            if position < retained.count - 1 {
                output.append(separators[line.offset])
            }
        }
        return output
    }

    private var lines: [Substring] {
        originalText.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline)
    }
}
