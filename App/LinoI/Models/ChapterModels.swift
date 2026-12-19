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
    var summary: String
    var headline: String
    var longSummary: String
    var stateChanges: [JSONValue]
    var unresolvedItems: [JSONValue]
    var atomicMemories: [JSONValue]
    var status: String
    var source: String
    var updatedAt: String
    var characterLinks: [ChapterLink]
    var exemptedCharacterNames: [String]
    var archive: ChapterArchive?
    var contentRevision: Int = 0

    enum CodingKeys: String, CodingKey {
        case id, index, title, summary, status, source, headline, archive
        case longSummary = "long_summary"
        case stateChanges = "state_changes"
        case unresolvedItems = "unresolved_items"
        case atomicMemories = "atomic_memories"
        case bookId = "book_id"
        case userPrompt = "user_prompt"
        case targetWordCount = "target_word_count"
        case authorNote = "author_note"
        case legacyChapterStyle = "chapter_style"
        case draftText = "draft_text"
        case updatedAt = "updated_at"
        case characterLinks = "character_links"
        case exemptedCharacterNames = "exempted_character_names"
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
        summary = try container.decode(String.self, forKey: .summary)
        headline = try container.decodeIfPresent(String.self, forKey: .headline) ?? ""
        let decodedLongSummary = try container.decodeIfPresent(String.self, forKey: .longSummary) ?? ""
        // v1.6.2 and older books may only have the legacy synopsis populated.
        // Present it immediately as the canonical summary even before the
        // backend data migration runs.
        longSummary = decodedLongSummary.isEmpty ? summary : decodedLongSummary
        stateChanges = try container.decodeIfPresent([JSONValue].self, forKey: .stateChanges) ?? []
        unresolvedItems = try container.decodeIfPresent([JSONValue].self, forKey: .unresolvedItems) ?? []
        atomicMemories = try container.decodeIfPresent([JSONValue].self, forKey: .atomicMemories) ?? []
        status = try container.decode(String.self, forKey: .status)
        source = try container.decode(String.self, forKey: .source)
        updatedAt = try container.decode(String.self, forKey: .updatedAt)
        characterLinks = try container.decodeIfPresent([ChapterLink].self, forKey: .characterLinks) ?? []
        exemptedCharacterNames = try container.decodeIfPresent([String].self, forKey: .exemptedCharacterNames) ?? []
        archive = try container.decodeIfPresent(ChapterArchive.self, forKey: .archive)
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
        try container.encode(summary, forKey: .summary)
        try container.encode(headline, forKey: .headline)
        try container.encode(longSummary, forKey: .longSummary)
        try container.encode(stateChanges, forKey: .stateChanges)
        try container.encode(unresolvedItems, forKey: .unresolvedItems)
        try container.encode(atomicMemories, forKey: .atomicMemories)
        try container.encode(status, forKey: .status)
        try container.encode(source, forKey: .source)
        try container.encode(updatedAt, forKey: .updatedAt)
        try container.encode(characterLinks, forKey: .characterLinks)
        try container.encode(exemptedCharacterNames, forKey: .exemptedCharacterNames)
        try container.encodeIfPresent(archive, forKey: .archive)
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
    var archiveStatus: String
    var archiveSchema: String
    var archiveCanRetry: Bool
    var archiveLatestAttemptStatus: String?
    var archiveEffectiveStatus: String = "none"
    var archiveStateStatus: String = "none"
    var archiveStateUncertaintyCount: Int = 0
    var contentRevision: Int = 0

    enum CodingKeys: String, CodingKey {
        case id, index, title, status, source
        case bookId = "book_id"
        case updatedAt = "updated_at"
        case archiveStatus = "archive_status"
        case archiveSchema = "archive_schema"
        case archiveCanRetry = "archive_can_retry"
        case archiveLatestAttemptStatus = "archive_latest_attempt_status"
        case archiveEffectiveStatus = "archive_effective_status"
        case archiveStateStatus = "archive_state_status"
        case archiveStateUncertaintyCount = "archive_state_uncertainty_count"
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
        archiveStatus = try container.decodeIfPresent(String.self, forKey: .archiveStatus) ?? "stale"
        archiveSchema = try container.decodeIfPresent(String.self, forKey: .archiveSchema) ?? "none"
        archiveCanRetry = try container.decodeIfPresent(Bool.self, forKey: .archiveCanRetry) ?? false
        archiveLatestAttemptStatus = try container.decodeIfPresent(String.self, forKey: .archiveLatestAttemptStatus)
        archiveEffectiveStatus = try container.decodeIfPresent(String.self, forKey: .archiveEffectiveStatus) ?? (archiveStatus == "complete" ? "full" : "none")
        archiveStateStatus = try container.decodeIfPresent(String.self, forKey: .archiveStateStatus) ?? (archiveStatus == "complete" ? "complete" : "none")
        archiveStateUncertaintyCount = try container.decodeIfPresent(Int.self, forKey: .archiveStateUncertaintyCount) ?? 0
        contentRevision = try container.decodeIfPresent(Int.self, forKey: .contentRevision) ?? 0
    }

    init(
        id: String, bookId: String, index: Int, title: String, status: String,
        source: String, updatedAt: String, archiveStatus: String = "stale",
        archiveSchema: String = "none", archiveCanRetry: Bool = false,
        archiveLatestAttemptStatus: String? = nil, archiveEffectiveStatus: String = "none",
        archiveStateStatus: String = "none", archiveStateUncertaintyCount: Int = 0,
        contentRevision: Int = 0
    ) {
        self.id = id; self.bookId = bookId; self.index = index; self.title = title
        self.status = status; self.source = source; self.updatedAt = updatedAt
        self.archiveStatus = archiveStatus; self.archiveSchema = archiveSchema
        self.archiveCanRetry = archiveCanRetry; self.archiveLatestAttemptStatus = archiveLatestAttemptStatus
        self.archiveEffectiveStatus = archiveEffectiveStatus; self.archiveStateStatus = archiveStateStatus
        self.archiveStateUncertaintyCount = archiveStateUncertaintyCount
        self.contentRevision = contentRevision
    }
}

/// Read-only dry-run response for `GET /chapters/{id}/rewrite-preview`. Lists
/// exactly the chapters a rewrite's reopen cascade would actually invalidate
/// — never a client-side guess — so the confirmation dialog can name them.
struct RewriteImpactChapter: Codable, Hashable, Sendable {
    var id: String
    var index: Int
    var title: String

    enum CodingKeys: String, CodingKey {
        case id, index, title
    }
}

struct RewriteImpactPreview: Codable, Hashable, Sendable {
    var chapterId: String
    var index: Int
    var affectedChapters: [RewriteImpactChapter]

    enum CodingKeys: String, CodingKey {
        case index
        case chapterId = "chapter_id"
        case affectedChapters = "affected_chapters"
    }
}

/// Result of `ChapterEditorStore.rewrite()`. A rewrite on an accepted chapter
/// is two server calls, and the state between them is real and visible: once
/// the reopen lands the server has *already* voided this chapter's archive and
/// cascaded staleness onto every downstream chapter that depended on it. A
/// plain optional cannot express that — "nothing was attempted" and "the
/// archives are already gone but no new prose is coming" would both arrive as
/// `nil`, and the UI would tell the author nothing happened while the rail's
/// staleness markers silently went out of date.
enum ChapterRewriteOutcome: Equatable, Sendable {
    /// No archive was voided. Covers the guard rejecting the call, the reopen
    /// itself failing, and a never-accepted draft whose write job failed to
    /// start — in all of them the chapter stands exactly as the author left
    /// it. Any error was already published as a notice by the failing step.
    case notStarted

    /// The reopen landed; the write job did not start. The chapter is
    /// editable again, the previous prose is untouched (hard rule 35), and
    /// this chapter's archive plus its downstream cascade are already invalid
    /// on the server. Also covers revocation of the original editing context:
    /// it stops further requests without reporting a generation failure. The
    /// caller still owes the author a refreshed chapter list.
    case reopenedButGenerateFailed

    /// The write job is running. The payload is the server's chapter as of
    /// the moment the job was accepted; the prose in it is still the old one.
    case succeeded(Chapter)

    /// The chapter to feed back into the workspace, when there is one.
    var chapter: Chapter? {
        if case .succeeded(let chapter) = self { return chapter }
        return nil
    }

    /// Whether the on-screen chapter list is now out of date. True for both
    /// non-`notStarted` cases: a successful rewrite changed this chapter's own
    /// row, and a half-completed one changed the downstream staleness markers
    /// the confirmation dialog explicitly promised would appear.
    var requiresChapterListRefresh: Bool { self != .notStarted }
}

/// Finalized prose is immutable until the Backend has accepted an explicit
/// reopen. Keep this policy shared so UI affordances and Store mutations agree.
enum ChapterEditingPolicy {
    static func canEdit(_ chapter: Chapter?) -> Bool {
        guard let chapter else { return false }
        return chapter.status != "finalized"
    }
}
