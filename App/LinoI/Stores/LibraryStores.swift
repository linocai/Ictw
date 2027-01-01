import Foundation
import SwiftUI

enum ExportSelection: Equatable, Sendable {
    case project, settings
    case prose(scope: ExportScope, currentChapterID: String?, includeWorldview: Bool, includeCharacters: Bool)

    static var allProse: Self { .prose(scope: .all, currentChapterID: nil, includeWorldview: true, includeCharacters: true) }
}

struct ExportReceipt: Sendable {
    let bookID: String
    let selection: ExportSelection
    fileprivate let fingerprint: Data
}

private struct ExportPreparationError: LocalizedError {
    let message: String
    var errorDescription: String? { message }
}

@MainActor
final class BookshelfStore: ObservableObject {
    @Published private(set) var books: [Book] = []
    @Published private(set) var isLoading = false

    private let session: AppSession
    let sync: ClientSyncStore
    private var openRequestID: UUID?
    private var loadRequestID: UUID?
    private let draftCache = ChapterDraftCache()

    init(session: AppSession, sync: ClientSyncStore = ClientSyncStore()) {
        self.session = session
        self.sync = sync
        books = sync.visibleBooks()
    }

    /// `true` only means the shelf was actually read from the configured
    /// backend. A warm cache, an empty shelf, or a skipped no-token load must
    /// never be used as proof that a new connection succeeded.
    @discardableResult
    func load() async -> Bool {
        // Cold start is local-first: a Ningbo outage must not turn a book the
        // author already opened into an empty shelf.
        if books.isEmpty { books = sync.visibleBooks() }
        guard !session.token.isEmpty else { sync.markOffline(); return false }
        let requestID = UUID()
        loadRequestID = requestID
        isLoading = true
        defer { if loadRequestID == requestID { isLoading = false } }
        do {
            await sync.flush(using: session.api)
            guard loadRequestID == requestID, !Task.isCancelled else { return false }
            let readID = sync.cache.beginListRead(.books)
            let values: [Book] = try await session.api.request("/books")
            sync.cache.saveBooks(values, ifCurrent: readID)
            sync.markOnline()
            guard loadRequestID == requestID, !Task.isCancelled else { return false }
            books = sync.visibleBooks()
            return true
        } catch {
            if case APIError.transport = error { sync.markOffline() }
            session.notices.publish(error)
            return false
        }
    }

    @discardableResult
    func createBook(title: String, world: String = "") async -> Book? {
        let contextID = session.bookContextID
        do {
            let payload = BookPayload(title: title, world_setting: world)
            let book: Book = try await session.api.request("/books", method: "POST", body: payload)
            sync.upsertBook(book)
            books = sync.visibleBooks()
            sync.markOnline()
            if session.bookContextID == contextID { session.currentBook = book }
            return book
        } catch {
            session.notices.publish(error)
            return nil
        }
    }

    func open(_ book: Book) async {
        let requestID = UUID()
        openRequestID = requestID
        session.currentBook = sync.overlayBook(book)
        let contextID = session.bookContextID
        do {
            let current: Book = try await session.api.request("/books/\(book.id)")
            guard current.id == book.id else { return }
            guard openRequestID == requestID, session.bookContextID == contextID,
                  session.currentBook?.id == book.id, !Task.isCancelled else { return }
            sync.upsertBook(current)
            sync.markOnline()
            session.currentBook = sync.visibleBooks().first { $0.id == book.id } ?? sync.overlayBook(current)
        } catch {
            if case APIError.transport = error { sync.markOffline() }
            session.notices.publish(error)
        }
    }

    func upsert(_ book: Book) {
        sync.upsertBook(book)
        books = sync.visibleBooks()
    }

    func delete(_ book: Book) async {
        do {
            try await session.api.rawRequest("/books/\(book.id)", method: "DELETE", ifMatch: book.contentRevision)
            sync.confirmResourceDeletion(kind: .book, id: book.id)
            books = sync.visibleBooks()
            sync.markOnline()
            if session.currentBook?.id == book.id {
                session.closeBook()
            }
        } catch {
            if let conflict = error as? APIError,
               case .writeConflict = conflict {
                await sync.recordWriteConflict(
                    kind: .book, id: book.id, path: "/books/\(book.id)", method: "DELETE",
                    baseRevision: book.contentRevision, payload: EmptyMutationPayload(), baseSnapshot: book,
                    error: conflict, api: session.api
                )
            } else if case APIError.transport = error { sync.markOffline() }
            session.notices.publish(error)
        }
    }

    /// One shared preflight protects cold chapter drafts, offline mutations
    /// and conflicts. It does not write business data or call any model.
    func prepareExport(bookID: String, selection: ExportSelection) throws -> ExportReceipt {
        let fingerprint = try exportFingerprint(bookID: bookID, selection: selection)
        return ExportReceipt(bookID: bookID, selection: selection, fingerprint: fingerprint)
    }

    func validateExport(_ receipt: ExportReceipt) throws {
        let current = try exportFingerprint(bookID: receipt.bookID, selection: receipt.selection)
        guard current == receipt.fingerprint else {
            throw ExportPreparationError(message: "准备导出期间，本书内容已改变。请保留当前页面，保存或同步最新修改后重新导出。")
        }
    }

    private func exportFingerprint(bookID: String, selection: ExportSelection) throws -> Data {
        guard sync.networkActionsAvailable else { throw ExportPreparationError(message: "离线时不能创建导出文件，请恢复网络并同步本机修改后重试。") }
        guard !sync.hasPersistentSyncFailure else { throw ExportPreparationError(message: "本机待同步内容尚未安全保存，请先处理同步中心提示，再导出。") }
        guard !sync.cache.isDeleted(kind: .book, id: bookID) else { throw ExportPreparationError(message: "该书已删除，不能继续导出旧文件。") }
        let book = sync.cache.books().first { $0.id == bookID } ?? (session.currentBook?.id == bookID ? session.currentBook : nil)
        let title = book?.title ?? bookID
        let summaries = sync.cache.chapters(bookID: bookID)
        let summaryByID = Dictionary(uniqueKeysWithValues: summaries.map { ($0.id, $0) })
        let scope: ExportScope
        let currentID: String?
        let includesWorld: Bool
        let includesCharacters: Bool
        let project: Bool
        switch selection {
        case .settings: scope = .all; currentID = nil; includesWorld = true; includesCharacters = true; project = false
        case .project: scope = .all; currentID = nil; includesWorld = true; includesCharacters = true; project = true
        case let .prose(value, chapterID, world, characters):
            scope = value; currentID = chapterID; includesWorld = world; includesCharacters = characters; project = false
        }
        if scope == .current, currentID == nil { throw ExportPreparationError(message: "尚未选择本章，请先打开需要导出的章节。") }
        func ownsChapter(_ id: String) -> Bool { summaryByID[id] != nil || sync.cache.chapter(id: id)?.bookId == bookID }
        func includesChapter(_ id: String) -> Bool {
            if selection == .settings { return false }
            if scope == .current { return id == currentID }
            if scope == .all { return true }
            return (summaryByID[id]?.status ?? sync.cache.chapter(id: id)?.status) == "finalized"
        }
        if scope == .current, let currentID, !ownsChapter(currentID) {
            throw ExportPreparationError(message: "本章的书籍归属尚未确认，请先打开该章并刷新，再导出。")
        }
        func label(_ id: String) -> String {
            if let row = summaryByID[id] { return "第 \(row.index) 章《\(row.title.isEmpty ? "未命名" : row.title)》" }
            if let row = sync.cache.chapter(id: id) { return "第 \(row.index) 章《\(row.title.isEmpty ? "未命名" : row.title)》" }
            return "章节 \(id)"
        }
        let drafts: [LocalChapterDraft]
        do { drafts = selection == .settings ? [] : try draftCache.allDrafts() }
        catch { throw ExportPreparationError(message: "本机草稿缓存无法完整读取，暂不能确认完整导出。请先检查本机草稿保存提示后重试。") }
        var relevantDrafts: [LocalChapterDraft] = []
        for draft in drafts {
            let owner = draft.bookID ?? sync.cache.chapter(id: draft.chapterId)?.bookId
                ?? (summaryByID[draft.chapterId] != nil ? bookID : nil)
            if draft.dirty, owner == nil {
                if sync.cache.isDeleted(kind: .chapter, id: draft.chapterId) {
                    throw ExportPreparationError(message: "有一份已删章节的本机保留稿无法确认原书信息，请到“同步中心 → 本机保留稿”查看并复制，另存后明确移除此副本，再重新导出。")
                }
                throw ExportPreparationError(message: "有一份旧本机草稿（\(draft.title.isEmpty ? draft.chapterId : draft.title)）尚无法确认所属书籍，请先打开该章并保存，再导出。")
            }
            guard owner == bookID else { continue }
            if draft.dirty, scope == .accepted, summaryByID[draft.chapterId] == nil, sync.cache.chapter(id: draft.chapterId) == nil {
                if sync.cache.isDeleted(kind: .chapter, id: draft.chapterId) {
                    throw ExportPreparationError(message: "《\(title)》有一份已删章节的本机保留稿，请到“同步中心 → 本机保留稿”查看并复制，另存后明确移除此副本，再重新导出。")
                }
                throw ExportPreparationError(message: "《\(title)》有一份本机稿无法确认是否属于已接受章节，请先打开该章保存并刷新章节列表，再导出。")
            }
            guard includesChapter(draft.chapterId) else { continue }
            relevantDrafts.append(draft)
            guard draft.dirty else { continue }
            let remote = sync.cache.chapter(id: draft.chapterId)
            let matches = remote.map { value in
                draft.title == value.title && draft.userPrompt == value.userPrompt && draft.authorNote == value.authorNote
                    && draft.targetWordCount == value.targetWordCount && draft.draftText == value.draftText
                    && draft.characterLinks == value.characterLinks
            } ?? false
            if !matches {
                let deleted = sync.cache.isDeleted(kind: .chapter, id: draft.chapterId)
                let draftLabel = deleted
                    ? (draft.chapterIndex.map { "第 \($0) 章" } ?? "原章节") + "《\(draft.title.isEmpty ? "标题不可用" : draft.title)》"
                    : label(draft.chapterId)
                let action = deleted
                    ? "原章节已删除，请到“同步中心 → 本机保留稿”查看并复制，另存到新章节后明确移除此副本"
                    : "请先打开该章，使用“保存到服务器”，再同步或处理冲突"
                throw ExportPreparationError(message: "《\(title)》\(draftLabel)有尚未进入服务器的本机稿；\(action)，然后重新导出。")
            }
        }
        let characters = sync.cache.characters(bookID: bookID)
        let characterIDs = Set(characters.map(\.id))
        let eventIDs = Set(characters.flatMap { $0.events.map(\.id) })
        var characterOwners: [String: String] = [:]
        var eventOwners: [String: String] = [:]
        for cachedBook in sync.cache.books() {
            for character in sync.cache.characters(bookID: cachedBook.id) {
                characterOwners[character.id] = cachedBook.id
                for event in character.events { eventOwners[event.id] = cachedBook.id }
            }
        }
        let draftOwners = Dictionary(drafts.compactMap { value in value.bookID.map { (value.chapterId, $0) } }, uniquingKeysWith: { first, _ in first })
        func unknownOwnership(_ identity: SyncResourceIdentity) -> ExportPreparationError {
            ExportPreparationError(message: "一项本机\(identity.kind == .chapter ? "章节" : "人物")修改（\(identity.id)）尚无法确认所属书籍，暂不能确认完整导出。请先打开对应对象并保存或在同步中心处理，再导出。")
        }
        func relevant(_ identity: SyncResourceIdentity, payload: Data, base: Data) throws -> Bool {
            let object = (try? JSONSerialization.jsonObject(with: base) as? [String: Any]) ?? [:]
            let patch = (try? JSONSerialization.jsonObject(with: payload) as? [String: Any]) ?? [:]
            let owner = patch["book_id"] as? String ?? object["book_id"] as? String
            let characterID = patch["character_id"] as? String ?? object["character_id"] as? String
            switch identity.kind {
            case .book: return identity.id == bookID // The title is part of every exported file.
            case .chapter:
                if selection == .settings { return false }
                if scope == .current, identity.id != currentID { return false }
                let resolvedOwner = owner ?? sync.cache.chapter(id: identity.id)?.bookId ?? draftOwners[identity.id]
                    ?? (summaryByID[identity.id] != nil ? bookID : nil)
                guard let resolvedOwner else { throw unknownOwnership(identity) }
                guard resolvedOwner == bookID else { return false }
                if scope == .accepted, summaryByID[identity.id] == nil, sync.cache.chapter(id: identity.id) == nil {
                    throw unknownOwnership(identity)
                }
                return includesChapter(identity.id)
            case .character:
                guard includesCharacters else { return false }
                guard let resolvedOwner = owner ?? characterOwners[identity.id] ?? (characterIDs.contains(identity.id) ? bookID : nil) else { throw unknownOwnership(identity) }
                return resolvedOwner == bookID
            case .characterEvent:
                guard includesCharacters else { return false }
                let parentOwner = characterID.flatMap { characterOwners[$0] }
                guard let resolvedOwner = owner ?? eventOwners[identity.id] ?? parentOwner
                    ?? (eventIDs.contains(identity.id) ? bookID : nil) else { throw unknownOwnership(identity) }
                return resolvedOwner == bookID
            case .agentPersona, .modelBinding: return project && (identity.bookID == bookID || !identity.isResolved)
            case .llmProfile: return false // Global credentials are never in a project package.
            }
        }
        let pending = try sync.pendingMutations.filter { try relevant($0.identity, payload: $0.payload, base: $0.baseSnapshot) }
        let conflicts = try sync.conflicts.filter { try relevant($0.identity, payload: $0.localPayload, base: $0.baseSnapshot) }
        if let item = conflicts.first { throw ExportPreparationError(message: "《\(title)》\(item.resourceLabel)有待处理冲突，请先在同步中心比较并处理，再导出。") }
        if let item = pending.first { throw ExportPreparationError(message: "\(sync.resourceLabel(for: item))尚未同步到服务器，请先在同步中心同步或处理失败，再导出。") }
        // Capture only the requested scope. An unrelated unaccepted chapter
        // or another book must not invalidate a current-chapter export.
        let rows = summaries.filter { includesChapter($0.id) }.sorted { $0.id < $1.id }
        let encoder = JSONEncoder.lino
        encoder.outputFormatting = [.sortedKeys]
        let frozenDrafts = try encoder.encode(relevantDrafts.sorted { $0.chapterId < $1.chapterId }.map { value in
            var content = value
            // A same-content clean-cache refresh is not a new author edit.
            content.updatedAt = Date(timeIntervalSince1970: 0)
            return content
        })
        let frozenRows = try encoder.encode(rows)
        let frozenBook = try encoder.encode(book)
        let frozenCharacters = includesCharacters ? try encoder.encode(characters) : Data()
        // includesWorld is retained in selection even though book title/world
        // share one conditional write; any pending book write blocks safely.
        _ = includesWorld
        return try encoder.encode([frozenBook, frozenRows, frozenDrafts, frozenCharacters])
    }

    func exportProject(_ book: Book) async -> Data? {
        do {
            let receipt = try prepareExport(bookID: book.id, selection: .project)
            let data = try await session.api.exportProject(bookID: book.id)
            try validateExport(receipt)
            sync.markOnline()
            return data
        } catch {
            if case APIError.transport = error { sync.markOffline() }
            session.notices.publish(error)
            return nil
        }
    }

    func exportData(_ book: Book, selection: ExportSelection = .allProse) async -> BookExportData? {
        do {
            let receipt = try prepareExport(bookID: book.id, selection: selection)
            let data = try await session.api.exportData(bookID: book.id)
            guard data.bookID == book.id else { throw ExportPreparationError(message: "服务器返回了另一书籍的导出内容，请重试。") }
            try validateExport(receipt)
            sync.markOnline()
            return data
        } catch {
            if case APIError.transport = error { sync.markOffline() }
            session.notices.publish(error)
            return nil
        }
    }

    @discardableResult
    func importProject(_ data: Data) async -> ProjectImportResult? {
        guard sync.networkActionsAvailable else {
            session.notices.publish("离线时不能导入项目包，请恢复网络后重试。")
            return nil
        }
        do {
            let result = try await session.api.importProject(data)
            // Import is explicitly a new book; fetch its public form rather
            // than constructing a partial local Book from the response.
            let book: Book = try await session.api.request("/books/\(result.bookID)")
            upsert(book)
            sync.markOnline()
            return result
        } catch {
            if case APIError.transport = error { sync.markOffline() }
            session.notices.publish(error)
            return nil
        }
    }
}

/// Persist the local draft before either client clears book-scoped state.
@MainActor
enum BookNavigation {
    static func prepare(
        editor: ChapterEditorStore, workspace: WorkspaceStore,
        characters: CharactersStore, inspiration: InspirationCreatorStore
    ) -> Bool {
        guard editor.resetBookContext() else { return false }
        workspace.resetBookContext()
        characters.resetBookContext()
        inspiration.clearIfChapterChanged(to: nil)
        return true
    }
}

@MainActor
final class WorkspaceStore: ObservableObject {
    @Published private(set) var chapters: [ChapterSummary] = []
    @Published private(set) var isLoading = false
    /// Bound to `V2IOSRootView`'s `NavigationStack(path:)` so a freshly created
    /// chapter can be pushed onto the stack programmatically.
    @Published var chapterPath: [ChapterSummary] = [] {
        didSet {
            if oldValue.map(\.id) != chapterPath.map(\.id) { chapterNavigationID = UUID() }
        }
    }
    private(set) var chapterNavigationID = UUID()

    private let session: AppSession
    let sync: ClientSyncStore
    private var activeBookID: String?
    private var contextID = UUID()
    private var listRequestID: UUID?

    init(session: AppSession, sync: ClientSyncStore = ClientSyncStore()) {
        self.session = session
        self.sync = sync
    }

    /// Opens a book's chapter list. Clearing `chapterPath` is part of the
    /// contract here: it unwinds any pushed chapter destination, which is what
    /// makes this the right call after the visible chapter has been deleted.
    func load(bookId: String) async {
        guard session.currentBook?.id == bookId else { return }
        activeBookID = bookId
        contextID = UUID()
        chapterPath = []
        chapters = sync.cache.chapters(bookID: bookId)
        await refreshChapters(bookId: bookId)
    }

    func resetBookContext() {
        contextID = UUID()
        listRequestID = nil
        activeBookID = nil
        chapters = []
        chapterPath = []
        isLoading = false
    }

    private func ownsBook(_ bookID: String, context: UUID, sessionContext: UUID) -> Bool {
        contextID == context && session.bookContextID == sessionContext
            && session.currentBook?.id == bookID && (activeBookID == nil || activeBookID == bookID)
    }

    /// Re-reads the chapter list **without** touching `chapterPath`. Callers
    /// that only need the rail's rows and staleness markers brought up to date
    /// must use this: `load(bookId:)` would additionally pop the author out of
    /// the chapter they are standing in, which turns "refresh the markers I
    /// just promised you" or "your delete was rejected" into a loss of place.
    func refreshChapters(bookId: String) async {
        guard session.currentBook?.id == bookId else { return }
        if activeBookID != bookId {
            activeBookID = bookId
            contextID = UUID()
            chapters = sync.cache.chapters(bookID: bookId)
        }
        let context = contextID
        let sessionContext = session.bookContextID
        let requestID = UUID()
        listRequestID = requestID
        isLoading = true
        defer { if listRequestID == requestID { isLoading = false } }
        let api = session.api
        func ownsListRequest() -> Bool {
            ownsBook(bookId, context: context, sessionContext: sessionContext)
                && listRequestID == requestID && !Task.isCancelled
        }
        do {
            await sync.flush(using: api)
            guard ownsListRequest() else { return }
            let previous = sync.cache.chapters(bookID: bookId)
            let readID = sync.cache.beginListRead(.chapters(bookId))
            let values: [ChapterSummary] = try await api.request("/books/\(bookId)/chapters")
            guard values.allSatisfy({ $0.bookId == bookId }) else { return }
            let accepted = sync.cache.saveChapters(values, bookID: bookId, ifCurrent: readID)
            sync.markOnline()
            guard ownsListRequest() else { return }
            chapters = sync.cache.chapters(bookID: bookId)
            guard accepted else { return }
            let listedIDs = Set(values.map(\.id))
            for draft in sync.unlistedChapterDrafts(excluding: listedIDs) {
                let knownChapter = sync.cache.chapter(id: draft.chapterId)
                let formerRow = previous.first { $0.id == draft.chapterId }
                let owner = draft.bookID ?? knownChapter?.bookId ?? formerRow?.bookId
                guard owner == bookId, ownsListRequest() else { continue }
                do {
                    let _: Chapter = try await api.request("/chapters/\(draft.chapterId)")
                } catch APIError.sopFailure(let failure) where failure.statusCode == 404 && failure.message == "chapter not found" {
                    guard ownsListRequest() else { return }
                    sync.retainMissingChapterDraft(chapterID: draft.chapterId, bookID: bookId,
                                                   bookTitle: session.currentBook?.title,
                                                   index: draft.chapterIndex ?? knownChapter?.index ?? formerRow?.index)
                } catch {
                    // A failed or inconclusive detail read leaves the draft as it was.
                }
            }
        } catch {
            if case APIError.transport = error { sync.markOffline() }
            session.notices.publish(error)
        }
    }

    /// Creates an actual new chapter at the end of the book. Chapter-to-chapter reading must
    /// use `replaceCurrentDestination(with:)` instead; it never creates data.
    @discardableResult
    func createChapter(replacingCurrentDestination: Bool = false) async -> ChapterSummary? {
        guard let book = session.currentBook else { return nil }
        let context = contextID
        let sessionContext = session.bookContextID
        let navigation = chapterNavigationID
        do {
            let payload = ChapterCreatePayload(title: "新章节", user_prompt: "")
            let chapter: Chapter = try await session.api.request("/books/\(book.id)/chapters", method: "POST", body: payload)
            guard chapter.bookId == book.id else { throw APIError.http(409, "返回的章节不属于当前书籍。") }
            sync.cache.saveChapter(chapter)
            cacheSummary(summary(for: chapter))
            sync.markOnline()
            guard ownsBook(book.id, context: context, sessionContext: sessionContext) else { return nil }
            // POST has committed. A failed list refresh must not prompt the
            // author to create a duplicate or pop a newer navigation.
            chapters = sync.cache.chapters(bookID: book.id)
            await refreshChapters(bookId: book.id)
            guard ownsBook(book.id, context: context, sessionContext: sessionContext),
                  chapterNavigationID == navigation, !Task.isCancelled,
                  let created = chapters.first(where: { $0.id == chapter.id }) else { return nil }
            replaceCurrentDestination(with: created, orAppend: !replacingCurrentDestination)
            return created
        } catch {
            session.notices.publish(error)
            return nil
        }
    }

    /// Replaces the visible chapter destination so continuous reading remains
    /// one navigation level deep. The rail and legacy callers can still append
    /// their first destination through the default behavior.
    func replaceCurrentDestination(with summary: ChapterSummary, orAppend: Bool = true) {
        guard session.currentBook?.id == summary.bookId else { return }
        guard !chapterPath.isEmpty else {
            if orAppend { chapterPath.append(summary) }
            return
        }
        chapterPath[chapterPath.count - 1] = summary
    }

    @discardableResult
    func saveBook(title: String, world: String) async -> Bool {
        guard let book = session.currentBook else { return false }
        return await saveBook(title: title, world: world, bookID: book.id,
                              bookContextID: session.bookContextID, expectedRevision: book.contentRevision) != nil
    }

    func saveBook(title: String, world: String, bookID: String, bookContextID: UUID,
                  expectedRevision: Int) async -> Book? {
        guard !Task.isCancelled, let book = session.currentBook,
              book.id == bookID, session.bookContextID == bookContextID else { return nil }
        guard book.contentRevision == expectedRevision else {
            session.notices.publish("书籍资料已更新。当前输入仍保留，请对照最新书名和世界观后再编辑。")
            return nil
        }

        let context = contextID
        let payload = BookPayload(title: title, world_setting: world)
        let baseBook = sync.cache.books().first {
            $0.id == bookID && $0.contentRevision == expectedRevision
        } ?? book
        let base = BookPayload(title: baseBook.title, world_setting: baseBook.worldSetting)
        let path = "/books/\(bookID)"
        let receipt = sync.beginDirectMutation(kind: .book, id: bookID, path: path, method: "PATCH",
                                               baseRevision: expectedRevision, payload: payload, baseSnapshot: base)
        defer { sync.finishDirectMutation(receipt) }
        do {
            let updated: Book = try await session.api.request(path, method: "PATCH", body: payload, ifMatch: expectedRevision)
            sync.upsertBook(updated)
            sync.acknowledge(receipt, response: updated)
            sync.markOnline()
            guard ownsBook(bookID, context: context, sessionContext: bookContextID), !Task.isCancelled else { return nil }
            let latest = sync.cache.books().first {
                $0.id == bookID && $0.contentRevision >= updated.contentRevision
            } ?? updated
            if (session.currentBook?.contentRevision ?? 0) <= latest.contentRevision {
                session.currentBook = sync.overlayBook(latest)
            }
            guard updated.title == title, updated.worldSetting == world else {
                session.notices.publish("书籍资料在保存期间又有更新。当前输入仍保留，请核对最新内容。")
                return nil
            }
            return updated
        } catch {
            if let conflict = error as? APIError, case .writeConflict = conflict {
                await sync.recordWriteConflict(kind: .book, id: bookID, path: path, method: "PATCH", baseRevision: expectedRevision,
                                               payload: payload, baseSnapshot: base, receipt: receipt, error: conflict, api: session.api)
                if sync.conflict(for: .book, id: bookID) != nil { session.notices.publish(error) }
            } else if !sync.enqueueDirectFailure(
                error, kind: .book, id: bookID, path: path, method: "PATCH",
                baseRevision: expectedRevision, payload: payload, baseSnapshot: base, receipt: receipt
            ) {
                session.notices.publish("书籍修改未能安全进入同步队列，请保留当前页面后重试。", critical: true)
            }
            if ownsBook(bookID, context: context, sessionContext: bookContextID),
               session.currentBook?.contentRevision == expectedRevision {
                session.currentBook = sync.overlayBook(baseBook)
            }
            return nil
        }
    }

    func upsert(_ chapter: Chapter) {
        upsert(summary(for: chapter))
    }

    private func summary(for chapter: Chapter) -> ChapterSummary {
        ChapterSummary(
            id: chapter.id,
            bookId: chapter.bookId,
            index: chapter.index,
            title: chapter.title,
            status: chapter.status,
            source: chapter.source,
            updatedAt: chapter.updatedAt,
            contentRevision: chapter.contentRevision
        )
    }

    private func cacheSummary(_ summary: ChapterSummary, preservingInFlightRead: Bool = false) {
        var cached = sync.cache.chapters(bookID: summary.bookId)
        if let index = cached.firstIndex(where: { $0.id == summary.id }) { cached[index] = summary }
        else { cached.append(summary); cached.sort { $0.index < $1.index } }
        sync.cache.saveChapters(cached, bookID: summary.bookId, preservingInFlightRead: preservingInFlightRead)
    }

    func upsert(_ summary: ChapterSummary) {
        cacheSummary(summary, preservingInFlightRead: true)
        guard session.currentBook?.id == summary.bookId,
              activeBookID == nil || activeBookID == summary.bookId else { return }
        chapters = sync.cache.chapters(bookID: summary.bookId)
    }

    func removeChapter(id: String) {
        if let bookID = session.currentBook?.id {
            sync.cache.saveChapters(sync.cache.chapters(bookID: bookID).filter { $0.id != id }, bookID: bookID)
            chapters = sync.cache.chapters(bookID: bookID)
        } else {
            chapters.removeAll { $0.id == id }
        }
    }
}

private struct BookPayload: Encodable, Sendable {
    let title: String
    let world_setting: String
}

private struct ChapterCreatePayload: Encodable, Sendable {
    let title: String
    let user_prompt: String
}
