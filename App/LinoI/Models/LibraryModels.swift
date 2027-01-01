import Foundation

struct Book: Codable, Identifiable, Hashable, Sendable {
    let id: String
    var title: String
    var worldSetting: String
    var chapterCount: Int
    var characterCount: Int
    var updatedAt: String
    /// Server-issued monotonic write baseline. `0` is reserved for a response
    /// from a pre-v2.1 backend during the rolling Backend-first upgrade.
    var contentRevision: Int = 0

    enum CodingKeys: String, CodingKey {
        case id, title
        case worldSetting = "world_setting"
        case chapterCount = "chapter_count"
        case characterCount = "character_count"
        case updatedAt = "updated_at"
        case contentRevision = "content_revision"
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(String.self, forKey: .id)
        title = try container.decode(String.self, forKey: .title)
        worldSetting = try container.decodeIfPresent(String.self, forKey: .worldSetting) ?? ""
        chapterCount = try container.decodeIfPresent(Int.self, forKey: .chapterCount) ?? 0
        characterCount = try container.decodeIfPresent(Int.self, forKey: .characterCount) ?? 0
        updatedAt = try container.decode(String.self, forKey: .updatedAt)
        contentRevision = try container.decodeIfPresent(Int.self, forKey: .contentRevision) ?? 0
    }
}

/// A server-side search never returns a full hidden candidate or rejected
/// evidence. The snippet is only the small, author-visible context needed to
/// choose a destination.
struct SearchResult: Codable, Identifiable, Hashable, Sendable {
    var id: String
    var resultType: String
    var bookId: String
    var chapterId: String?
    var characterId: String?
    var title: String
    var snippet: String?
    var field: String?
    var fieldLabel: String {
        switch field ?? resultType {
        case "book_title", "book": "书名"
        case "chapter_title", "chapter": "章节"
        case "bible": "Bible"
        case "body": "正文"
        case "character": "人物卡"
        case "worldview": "世界观"
        case "author_note": "作者备注"
        default: "搜索结果"
        }
    }

    enum CodingKeys: String, CodingKey {
        case id, title, snippet, field
        case resultType = "result_type"
        case bookId = "book_id"
        case chapterId = "chapter_id"
        case characterId = "character_id"
    }

    var type: String { resultType }
}

struct SearchResponse: Decodable, Hashable, Sendable {
    var query: String
    var items: [SearchResult]
    var total: Int

    enum CodingKeys: String, CodingKey { case query, items, results, total }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        query = try container.decodeIfPresent(String.self, forKey: .query) ?? ""
        items = try container.decodeIfPresent([SearchResult].self, forKey: .items)
            ?? container.decodeIfPresent([SearchResult].self, forKey: .results)
            ?? []
        total = try container.decodeIfPresent(Int.self, forKey: .total) ?? items.count
    }
}

struct CharacterEvent: Codable, Identifiable, Hashable, Sendable {
    let id: String
    let bookId: String
    let characterId: String
    let chapterId: String
    var eventType: String
    var eventText: String
    var chapterIndex: Int?
    var source: String?
    var editable: Bool?
    var contentRevision: Int = 0

    enum CodingKeys: String, CodingKey {
        case id, source, editable
        case bookId = "book_id"
        case characterId = "character_id"
        case chapterId = "chapter_id"
        case eventType = "event_type"
        case eventText = "event_text"
        case chapterIndex = "chapter_index"
        case contentRevision = "content_revision"
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(String.self, forKey: .id)
        bookId = try container.decode(String.self, forKey: .bookId)
        characterId = try container.decode(String.self, forKey: .characterId)
        chapterId = try container.decode(String.self, forKey: .chapterId)
        eventType = try container.decodeIfPresent(String.self, forKey: .eventType) ?? ""
        eventText = try container.decodeIfPresent(String.self, forKey: .eventText) ?? ""
        chapterIndex = try container.decodeIfPresent(Int.self, forKey: .chapterIndex)
        source = try container.decodeIfPresent(String.self, forKey: .source)
        editable = try container.decodeIfPresent(Bool.self, forKey: .editable)
        contentRevision = try container.decodeIfPresent(Int.self, forKey: .contentRevision) ?? 0
    }
}

struct Character: Codable, Identifiable, Hashable, Sendable {
    let id: String
    let bookId: String
    var name: String
    var role: String
    var fixedProfile: String
    var events: [CharacterEvent]
    var contentRevision: Int = 0

    enum CodingKeys: String, CodingKey {
        case id, name, role, events
        case bookId = "book_id"
        case fixedProfile = "fixed_profile"
        case contentRevision = "content_revision"
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(String.self, forKey: .id)
        bookId = try container.decode(String.self, forKey: .bookId)
        name = try container.decode(String.self, forKey: .name)
        role = try container.decodeIfPresent(String.self, forKey: .role) ?? ""
        fixedProfile = try container.decodeIfPresent(String.self, forKey: .fixedProfile) ?? ""
        events = [] // Discard retired projections even when opening a 3.0 offline cache.
        contentRevision = try container.decodeIfPresent(Int.self, forKey: .contentRevision) ?? 0
    }
}
