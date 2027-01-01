import Foundation
import SwiftUI

@MainActor
final class ChapterEditorStore: ObservableObject {
    @Published var currentChapter: Chapter?
    @Published private(set) var isLoading = false
    @Published private(set) var isSaving = false
    @Published private(set) var writingPhase: ChapterWritingPhase = .idle
    @Published private(set) var saveState: ChapterSaveState = .synced
    @Published private(set) var pollingConnectionInterrupted = false
    /// A stopped monitor is deliberately separate from a failed server job.
    /// It carries a safe reason and enables a read-only refresh without
    /// inventing a terminal outcome.
    @Published private(set) var taskMonitoringMessage: String?
    /// Latest deterministic validation explanation. It never represents a
    /// model edit; failed candidates remain backend-only audit records.
    @Published private(set) var currentValidationReason: String?
    @Published private(set) var readerBackground: ReaderBackground?
    @Published private(set) var readerBackgroundLoading = false
    @Published private(set) var readerBackgroundError: String?
    @Published private(set) var taskKind: String?
    @Published private var activeJobID: String?
    @Published private(set) var checkerResult: CheckerResult?
    @Published private(set) var checkerAppliesToVisibleDraft = false
    @Published private(set) var checkerRefreshing = false
    /// A length-only deterministic preflight can be consciously accepted;
    /// character/empty-body failures never set this value.
    @Published private(set) var preflightAcceptanceMessage: String?
    /// Local-only previous result, retained after edits strictly as stale
    /// context. It can never unlock acceptance or be sent back to Backend.
    @Published private(set) var staleCheckedSnapshot: CheckedDraftSnapshot?
    @Published private(set) var restoredLocalDraft = false
    /// Names the last preflight/job failure reported as unauthorized-but-present.
    /// Backend-declared Checker object identity. This is never inferred from
    /// parent_job_id because visible prose may have originated from Writer.
    @Published private(set) var checkerTarget: String?
    @Published private var draftUndo: DraftUndo?

    private struct DraftUndo {
        let chapterID: String
        let editorID: UUID
        let previousText: String
        let editedText: String
    }

    private let session: AppSession
    let sync: ClientSyncStore
    private let cache = ChapterDraftCache()
    private var pollingTask: Task<Void, Never>?
    private var pollingChapterId: String?
    private var pollingMonitorID: UUID?
    private var pollingErrorNotified = false
    private var actionOperationID: UUID?
    private var actionBookContextID: UUID?
    private var actionEditorContextID: UUID?
    private var taskRefreshRequestID: UUID?
    private var jobObservationID: UUID?
    private var chapterLoadRequestID: UUID?
    private var saveRequestID: UUID?
    private var readerBackgroundReadID: UUID?
    private var hasViewedReaderBackground = false
    /// Most recently observed durable task identity for this chapter. A
    /// configuration rejection can occur before a new JobRun exists, so it
    /// records which older terminal run it supersedes.
    private var latestTaskJobID: String?
    private var protectsPreJobCheckerFailure = false
    private var supersededCheckerJobID: String?
    private var localEditRevision: UInt64 = 0
    private var editorContextID = UUID()
    var editingSessionID: UUID { editorContextID }
    private var chapterRefreshRequestID: UUID?
    private var visibleReviewFailureNotice: (id: UUID, chapterID: String, draft: String)?

    init(session: AppSession, sync: ClientSyncStore = ClientSyncStore()) {
        self.session = session
        self.sync = sync
    }

    var draftCharCount: Int {
        currentChapter?.draftText.filter { !$0.isWhitespace }.count ?? 0
    }

    var requiresShortDraftConfirmation: Bool {
        let count = draftCharCount
        return count > 0 && count < 4_000
    }

    private var editableDraft: Chapter? {
        guard let chapter = currentChapter, ChapterEditingPolicy.canEdit(chapter),
              chapter.bookId == session.currentBook?.id, !isLoading,
              !ChapterEditingPolicy.blocksMutation(
                phase: writingPhase, saving: isSaving, checking: checkerRefreshing
              ) else { return nil }
        return chapter
    }

    var canUndoDraftEdit: Bool {
        guard let chapter = editableDraft, let draftUndo else { return false }
        return draftUndo.editorID == editorContextID && draftUndo.chapterID == chapter.id
            && draftUndo.editedText == chapter.draftText
    }

    func beginDraftEdit() -> V31DraftEdit? {
        guard let chapter = editableDraft else { return nil }
        return V31DraftEdit(chapterID: chapter.id, editorID: editorContextID,
                            localRevision: localEditRevision, originalText: chapter.draftText)
    }

    @discardableResult
    func applyDraftEdit(_ text: String, basedOn edit: V31DraftEdit) -> Bool {
        guard let chapter = editableDraft, edit.editorID == editorContextID,
              edit.chapterID == chapter.id, edit.localRevision == localEditRevision,
              edit.originalText == chapter.draftText,
              text.contains(where: { !$0.isWhitespace }) else { return false }
        guard text != chapter.draftText else { return true }
        guard persistBodyEdit(text, replacing: chapter) else { return false }
        if chapter.draftText.contains(where: { !$0.isWhitespace }) {
            draftUndo = DraftUndo(chapterID: chapter.id, editorID: editorContextID,
                                  previousText: chapter.draftText, editedText: text)
        }
        return true
    }

    @discardableResult
    func deleteDraftParagraphs(_ ids: Set<Int>, basedOn edit: V31DraftEdit) -> Bool {
        guard let text = edit.removingParagraphs(ids) else { return false }
        return applyDraftEdit(text, basedOn: edit)
    }

    @discardableResult
    func undoDraftEdit() -> Bool {
        guard canUndoDraftEdit, let chapter = editableDraft, let draftUndo else { return false }
        return persistBodyEdit(draftUndo.previousText, replacing: chapter)
    }

    private func persistBodyEdit(_ text: String, replacing chapter: Chapter) -> Bool {
        var edited = chapter
        edited.draftText = text
        guard persistDirtyChapter(edited) else {
            session.notices.publish("本机未能保存正文修改，请保留编辑内容并重试。", critical: true, tone: .error)
            return false
        }
        editString(\Chapter.draftText, value: text)
        saveState = .localDraft
        if sync.cache.isDeleted(kind: .chapter, id: chapter.id) { sync.refreshRetainedChapterDraftAvailability() }
        return true
    }

    var canRefreshReaderBackground: Bool {
        currentChapter != nil && sync.networkActionsAvailable && !isLoading && !isSaving
            && !writingPhase.isActive && !checkerRefreshing
    }

    var canCancelJob: Bool {
        writingPhase.isGenerating && activeJobID != nil
    }

    var staleCheckerChangedRanges: [Range<String.Index>] {
        guard let chapter = currentChapter,
              let snapshot = staleCheckedSnapshot,
              snapshot.chapterID == chapter.id,
              CheckerSnapshotPresentationPolicy.shouldShowStaleSnapshot(
                hasConcreteSnapshot: snapshot.checkerResult.hasConcreteVerdict,
                checkerAppliesToVisibleDraft: checkerAppliesToVisibleDraft,
                currentCheckerResult: checkerResult
              ) else { return [] }
        return CheckedDraftSentenceDiff.changedRanges(previous: snapshot.draftText, current: chapter.draftText)
    }

    var hasStaleCheckedSnapshot: Bool {
        CheckerSnapshotPresentationPolicy.shouldShowStaleSnapshot(
            hasConcreteSnapshot: staleCheckedSnapshot?.checkerResult.hasConcreteVerdict == true,
            checkerAppliesToVisibleDraft: checkerAppliesToVisibleDraft,
            currentCheckerResult: checkerResult
        )
    }

    var presentationState: ChapterEditorPresentationState {
        ChapterEditorPresentationState.make(
            phase: writingPhase,
            chapterStatus: currentChapter?.status,
            checkerVerdict: checkerAppliesToVisibleDraft ? checkerResult?.displayVerdict : nil,
            validationReason: currentValidationReason,
            saveState: saveState,
            connectionInterrupted: pollingConnectionInterrupted
        )
    }

    private func beginAction() -> UUID {
        let operationID = UUID()
        actionOperationID = operationID
        chapterRefreshRequestID = nil
        actionBookContextID = session.bookContextID
        actionEditorContextID = editorContextID
        taskRefreshRequestID = nil
        jobObservationID = nil
        chapterLoadRequestID = nil
        isLoading = false
        return operationID
    }

    private func actionIsCurrent(_ operationID: UUID, chapterID: String, revision: UInt64) -> Bool {
        actionContextIsCurrent(operationID, chapterID: chapterID) && localEditRevision == revision
    }

    private func actionContextIsCurrent(_ operationID: UUID, chapterID: String) -> Bool {
        actionOperationID == operationID
            && actionBookContextID == session.bookContextID
            && actionEditorContextID == editorContextID
            && currentChapter?.id == chapterID
            && currentChapter?.bookId == session.currentBook?.id
    }

    private func invalidateInFlightOperations() {
        actionOperationID = nil
        actionBookContextID = nil
        actionEditorContextID = nil
        taskRefreshRequestID = nil
        jobObservationID = nil
    }

    @discardableResult
    func resetBookContext() -> Bool {
        guard persistLocalDraftIfNeeded() else { return false }
        clearEditorContext()
        return true
    }

    private func clearEditorContext() {
        editorContextID = UUID()
        draftUndo = nil
        chapterRefreshRequestID = nil
        if let pollingChapterId { stopPolling(for: pollingChapterId) }
        invalidateInFlightOperations()
        chapterLoadRequestID = nil
        saveRequestID = nil
        localEditRevision &+= 1
        currentChapter = nil
        isLoading = false
        isSaving = false
        writingPhase = .idle
        saveState = .synced
        pollingConnectionInterrupted = false
        taskMonitoringMessage = nil
        currentValidationReason = nil
        clearReaderBackground()
        activeJobID = nil
        taskKind = nil
        checkerResult = nil
        checkerAppliesToVisibleDraft = false
        checkerRefreshing = false
        preflightAcceptanceMessage = nil
        staleCheckedSnapshot = nil
        restoredLocalDraft = false
        checkerTarget = nil
        latestTaskJobID = nil
        protectsPreJobCheckerFailure = false
        supersededCheckerJobID = nil
    }

    /// All observers share one ordering domain, including polling and foreground reads.
    private func observedJobStatus(chapterId: String) async throws -> WriteJobStatus {
        let requestID = UUID()
        let revision = localEditRevision
        let bookContext = session.bookContextID
        let editorContext = editorContextID
        jobObservationID = requestID
        let status = try await session.api.jobStatus(chapterId: chapterId)
        guard jobObservationID == requestID, editorContextID == editorContext,
              currentChapter?.id == chapterId, !sync.cache.isDeleted(kind: .chapter, id: chapterId),
              session.bookContextID == bookContext, currentChapter?.bookId == session.currentBook?.id,
              localEditRevision == revision else { throw CancellationError() }
        return status
    }

    func load(_ summary: ChapterSummary, replacingLocalPayload: Data? = nil) async {
        guard session.currentBook?.id == summary.bookId,
              !sync.cache.isDeleted(kind: .chapter, id: summary.id) else { return }
        editorContextID = UUID()
        chapterRefreshRequestID = nil
        let bookContext = session.bookContextID
        // Only an explicit conflict decision can discard a different local
        // payload. Edits made since that decision must survive the refresh.
        let replacesLocal: Bool
        if let expectedData = replacingLocalPayload, let expected = Self.payloadObject(expectedData),
           let current = currentChapter, current.id == summary.id {
            replacesLocal = Self.chapterPayload(current) == expected
        } else {
            replacesLocal = false
        }
        guard persistLocalDraftIfNeeded() else { return }
        draftUndo = nil
        let requestID = UUID()
        let startingRevision = localEditRevision
        chapterLoadRequestID = requestID
        if currentChapter?.id != summary.id {
            invalidateInFlightOperations()
            if let pollingChapterId, pollingChapterId != summary.id {
                stopPolling(for: pollingChapterId)
            }
        }
        isLoading = true
        restoredLocalDraft = false
        pollingConnectionInterrupted = false
        taskMonitoringMessage = nil
        clearReaderBackground()
        activeJobID = nil
        taskKind = nil
        checkerResult = nil
        checkerTarget = nil
        checkerAppliesToVisibleDraft = false
        checkerRefreshing = false
        preflightAcceptanceMessage = nil
        staleCheckedSnapshot = nil
        latestTaskJobID = nil
        protectsPreJobCheckerFailure = false
        supersededCheckerJobID = nil
        defer {
            if chapterLoadRequestID == requestID { isLoading = false }
        }
        // Offline-first reading. A local snapshot is safe to render because it
        // is explicitly labelled by `sync.state`; a later refresh never
        // replaces an unsent local draft.
        let cached = sync.cache.chapter(id: summary.id)
        if let compared = sync.conflict(for: .chapter, id: summary.id)?.serverChapter,
           compared.id == summary.id, compared.bookId == summary.bookId,
           compared.status == "finalized", compared.contentRevision >= (cached?.contentRevision ?? 0) {
            presentFinalizedChapter(compared, local: cache.load(chapterId: compared.id), baseline: cached)
        } else if let cached {
            let local = cache.load(chapterId: cached.id)
            if cached.status == "finalized" {
                presentFinalizedChapter(cached, local: local, baseline: cached)
            } else if let local, local.shouldRestore(over: cached) || (local.dirty && local.baseRevision != nil) {
                restoreLocalDraft(local, over: cached)
            } else {
                currentChapter = sync.overlayChapter(cached)
                saveState = sync.state(for: .chapter, id: cached.id) == .synced ? .synced : .localDraft
            }
        } else if currentChapter?.id != summary.id {
            currentChapter = nil
            saveState = .synced
        }
        do {
            await sync.flush(using: session.api)
            guard chapterLoadRequestID == requestID, localEditRevision == startingRevision,
                  session.bookContextID == bookContext, session.currentBook?.id == summary.bookId,
                  !Task.isCancelled else { return }
            var remote: Chapter = try await session.api.request("/chapters/\(summary.id)")
            guard chapterLoadRequestID == requestID, localEditRevision == startingRevision,
                  session.bookContextID == bookContext, session.currentBook?.id == summary.bookId,
                  remote.id == summary.id, remote.bookId == summary.bookId,
                  !sync.cache.isDeleted(kind: .chapter, id: remote.id), !Task.isCancelled else { return }
            if let newer = sync.cache.chapter(id: remote.id), newer.contentRevision > remote.contentRevision { remote = newer }
            if let pollingChapterId, pollingChapterId != remote.id {
                stopPolling(for: pollingChapterId)
            }
            // Capture the public baseline before applying a local draft. The
            // base revision, not either device's clock, decides whether this
            // draft can be safely restored onto the response.
            let local = cache.load(chapterId: remote.id)
            let remoteMatchesLocal = local.map {
                Self.chapterPayload($0.apply(to: remote)) == Self.chapterPayload(remote)
            } ?? false
            if remote.status == "finalized" {
                let baseline = sync.cache.chapter(id: remote.id)
                sync.cache.saveChapter(remote)
                presentFinalizedChapter(remote, local: replacesLocal ? nil : local, baseline: baseline)
                if saveState == .synced { cache.saveClean(remote) }
            } else if let local, !replacesLocal, !remoteMatchesLocal,
               local.shouldRestore(over: remote) || (local.dirty && local.baseRevision != nil) {
                // A completed job can advance the server while the author is
                // editing. Keep both the dirty copy and its old If-Match base;
                // an explicit save will enter the existing conflict workflow.
                // Do not clean it merely because a cold read sees a new revision.
                if local.shouldRestore(over: remote) { sync.cache.saveChapter(remote) }
                restoreLocalDraft(local, over: remote)
            } else {
                sync.cache.saveChapter(remote)
                let visible = sync.overlayChapter(remote)
                currentChapter = visible
                if Self.chapterPayload(visible) != Self.chapterPayload(remote) {
                    _ = persistDirtyChapter(visible)
                    saveState = .localDraft
                } else {
                    cache.saveClean(remote)
                    saveState = .synced
                }
            }
            sync.markOnline()
            staleCheckedSnapshot = cache.loadCheckedSnapshot(chapterId: remote.id)
            currentValidationReason = nil
            if pollingChapterId != remote.id {
                writingPhase = .idle
            }
            if remote.status == "finalized", hasLocalInputDivergence {
                stopPolling(for: remote.id)
                writingPhase = .idle
                return
            }

            // A Checker profile can fail before /check/start creates a new
            // JobRun. Restore that newer local instruction before asking the
            // server about an older terminal run, otherwise the old failure
            // would repaint the same unchanged prose after every cold load.
            if let outcome = ChapterTaskOutcomeStore.load(chapter: remote),
               outcome.isPreJobCheckerFailure, outcome.checkerTarget == "visible_draft" {
                writingPhase = outcome.phase
                currentValidationReason = outcome.validationReason
                checkerTarget = outcome.checkerTarget
                protectsPreJobCheckerFailure = true
                supersededCheckerJobID = outcome.supersededJobID
                latestTaskJobID = outcome.jobID ?? outcome.supersededJobID
            }

            let reconciledServerJob = await reconcileLatestJobOnLoad(chapterId: remote.id)
            guard chapterLoadRequestID == requestID, localEditRevision == startingRevision,
                  session.bookContextID == bookContext, session.currentBook?.id == summary.bookId,
                  currentChapter?.id == remote.id, !Task.isCancelled else { return }
            if !reconciledServerJob {
                resumePollingIfNeeded()
            }
            if !writingPhase.isActive,
               writingPhase == .idle,
               let chapter = currentChapter,
               let outcome = ChapterTaskOutcomeStore.load(chapter: chapter),
               outcome.checkerTarget != "generated_candidate" {
                writingPhase = outcome.phase
                currentValidationReason = outcome.validationReason
                checkerTarget = outcome.checkerTarget
                protectsPreJobCheckerFailure = outcome.isPreJobCheckerFailure
                supersededCheckerJobID = outcome.supersededJobID
            }
        } catch {
            guard chapterLoadRequestID == requestID, localEditRevision == startingRevision,
                  session.bookContextID == bookContext, session.currentBook?.id == summary.bookId,
                  !Task.isCancelled else { return }
            if case APIError.transport = error { sync.markOffline() }
            session.notices.publish(error)
        }
    }

    private func presentFinalizedChapter(_ server: Chapter, local: LocalChapterDraft?, baseline: Chapter?) {
        currentChapter = server
        let hasColdEdits = local.map { draft in
            draft.dirty && Self.chapterPayload(draft.apply(to: server)) != Self.chapterPayload(server)
        } ?? false
        if hasColdEdits, let local { sync.recordColdChapterConflict(local, server: server, baseline: baseline) }
        if hasColdEdits || hasUnresolvedChapterSync(server.id) {
            saveState = .remoteSaveFailed(
                message: "服务器已定稿，本机草稿仍保留。请在“同步与冲突”查看。",
                localDraftPreserved: true
            )
        } else {
            saveState = .synced
        }
    }

    private func hasUnresolvedChapterSync(_ chapterID: String) -> Bool {
        sync.conflict(for: .chapter, id: chapterID) != nil
            || sync.pendingMutations.contains { $0.resourceKind == .chapter && $0.resourceID == chapterID }
    }

    private func restoreLocalDraft(_ local: LocalChapterDraft, over remote: Chapter) {
        var preserved = local.apply(to: remote)
        if let base = local.baseRevision, base != remote.contentRevision {
            preserved.contentRevision = base
            saveState = .remoteSaveFailed(
                message: "服务器章节已更新，本机修改已保留；请保存后比较冲突。",
                localDraftPreserved: true
            )
        } else {
            saveState = .restoredLocalDraft
        }
        currentChapter = preserved
        restoredLocalDraft = true
    }

    private static func payloadObject(_ data: Data) -> [String: JSONValue]? {
        guard var payload = try? JSONDecoder.lino.decode([String: JSONValue].self, from: data) else { return nil }
        if payload["author_note"] == nil { payload["author_note"] = payload["chapter_style"] }
        let chapterFields: Set<String> = ["title", "user_prompt", "author_note", "draft_text", "character_links"]
        return payload.filter { chapterFields.contains($0.key) }
    }

    private static func chapterPayload(_ chapter: Chapter) -> [String: JSONValue]? {
        guard let data = try? JSONEncoder.lino.encode(ChapterPatchPayload(chapter)) else { return nil }
        return payloadObject(data)
    }

    /// The author has explicitly chosen the compared server version. Adopt
    /// that already-read snapshot now so a failed follow-up GET cannot revive
    /// the discarded draft. A newer local edit is outside this authorization.
    func applyServerConflictDecision(_ conflict: ContentConflict) {
        guard conflict.resourceKind == .chapter,
              sync.conflict(for: .chapter, id: conflict.resourceID) == nil,
              let expected = Self.payloadObject(conflict.localPayload),
              let server = try? JSONDecoder.lino.decode(Chapter.self, from: conflict.serverSnapshot),
              server.id == conflict.resourceID else { return }
        let latest = sync.cache.chapter(id: server.id).flatMap { $0.contentRevision > server.contentRevision ? $0 : nil } ?? server
        let local = cache.load(chapterId: server.id)
        let localMatches = local.map {
            $0.dirty && Self.chapterPayload($0.apply(to: latest)) == expected
        } ?? false
        if let current = currentChapter, current.id == server.id {
            guard local?.dirty != true || localMatches,
                  Self.chapterPayload(current) == expected || (current.status == "finalized" && localMatches) else { return }
            draftUndo = nil
            localEditRevision &+= 1
            invalidateInFlightOperations()
            chapterLoadRequestID = nil
            isLoading = false
            adoptRemoteChapter(latest)
            discardObsoleteTaskOutcome(chapterID: server.id)
        } else {
            guard localMatches else { return }
            sync.cache.saveChapter(latest)
            cache.saveClean(latest)
        }
    }

    /// A resolved conflict can belong to a chapter that is not on screen.
    /// Retire only the exact compared draft, never later edits of that chapter.
    func discardInactiveDraft(after conflict: ContentConflict) {
        guard conflict.resourceKind == .chapter, currentChapter?.id != conflict.resourceID,
              let baseline = sync.cache.chapter(id: conflict.resourceID),
              let local = cache.load(chapterId: conflict.resourceID), local.dirty,
              let expected = Self.payloadObject(conflict.localPayload),
              Self.chapterPayload(local.apply(to: baseline)) == expected else { return }
        cache.saveClean(baseline)
    }

    func editString(_ keyPath: WritableKeyPath<Chapter, String>, value: String) {
        guard var chapter = currentChapter else { return }
        guard ChapterEditingPolicy.canEdit(chapter) else { return }
        guard chapter[keyPath: keyPath] != value else { return }
        if keyPath == \Chapter.draftText { draftUndo = nil }
        chapter[keyPath: keyPath] = value
        currentChapter = chapter
        localEditRevision &+= 1
        if keyPath == \Chapter.title || keyPath == \Chapter.userPrompt || keyPath == \Chapter.authorNote {
            markReaderBackgroundStale()
        }
        if keyPath == \Chapter.title || keyPath == \Chapter.userPrompt || keyPath == \Chapter.authorNote
            || keyPath == \Chapter.draftText {
            markCheckerStale()
        }
        preflightAcceptanceMessage = nil
        clearTaskOutcome(chapterID: chapter.id)
        if saveState != .unsaved {
            saveState = .unsaved
        }
    }

    func setCharacterLinks(_ links: [ChapterLink]) {
        guard var chapter = currentChapter else { return }
        guard ChapterEditingPolicy.canEdit(chapter) else { return }
        guard chapter.characterLinks != links else { return }
        chapter.characterLinks = links
        currentChapter = chapter
        localEditRevision &+= 1
        markReaderBackgroundStale()
        markCheckerStale()
        preflightAcceptanceMessage = nil
        clearTaskOutcome(chapterID: chapter.id)
        if saveState != .unsaved {
            saveState = .unsaved
        }
    }

    /// Flushes the in-memory chapter only at an explicit lifecycle or
    /// navigation boundary. This is synchronous on purpose: once this method
    /// returns, a transition may safely replace or suspend the editor.
    @discardableResult
    func persistLocalDraftIfNeeded() -> Bool {
        guard let chapter = currentChapter else { return true }
        guard ChapterLocalDraftPersistencePolicy.needsPersistence(saveState) else { return true }
        saveState = .savingLocally
        let saved = persistDirtyChapter(chapter)
        saveState = saved
            ? .localDraft
            : .localSaveFailed(message: "无法写入本机草稿缓存，请立即复制正文后重试。")
        if sync.cache.isDeleted(kind: .chapter, id: chapter.id) { sync.refreshRetainedChapterDraftAvailability() }
        return saved
    }

    private func localBookTitle(for chapter: Chapter) -> String? {
        sync.visibleBooks().first { $0.id == chapter.bookId }?.title
            ?? (session.currentBook?.id == chapter.bookId ? session.currentBook?.title : nil)
    }

    private func persistDirtyChapter(_ chapter: Chapter, bookTitle: String? = nil) -> Bool {
        cache.saveDirty(chapter, bookTitle: bookTitle ?? localBookTitle(for: chapter),
                        baseline: sync.cache.chapter(id: chapter.id))
    }

    /// Completing recovery must also retire the matching in-memory draft;
    /// otherwise the next navigation would recreate the file just removed.
    func removeRetainedChapterDraft(_ draft: RetainedChapterDraft) throws {
        let isCurrent = currentChapter?.id == draft.chapterID
        if isCurrent, let current = currentChapter, !draft.matchesVisibleInputs(current) {
            let saved = persistDirtyChapter(current)
            sync.refreshRetainedChapterDraftAvailability()
            throw RetainedDraftError(message: saved
                ? "当前编辑器还有更新的输入，已继续保留在本机。未移除副本；请刷新、核对并另存最新稿件后再试。"
                : "当前编辑器还有更新的输入，且无法写入本机缓存。未移除副本；请立即复制当前稿件后重试。")
        }
        try sync.removeRetainedChapterDraft(draft)
        if isCurrent { clearEditorContext() }
    }

    func save() async -> Chapter? {
        guard let chapter = currentChapter else { return nil }
        guard !sync.cache.isDeleted(kind: .chapter, id: chapter.id) else {
            let saved = persistDirtyChapter(chapter)
            sync.refreshRetainedChapterDraftAvailability()
            session.notices.publish(saved
                ? "原章节已删除；新增输入仅在本机保留。请到“同步中心 → 本机保留稿”查看并复制，手动另存到新章节。"
                : "原章节已删除，且新增输入未能写入本机缓存。请立即复制当前稿件；原ID不能继续保存。", critical: true, tone: .error)
            return nil
        }
        let bookContext = session.bookContextID
        // Persist the exact outgoing snapshot before the network request. If
        // PATCH fails, the UI can truthfully promise the local draft survived.
        let localSnapshotSaved = persistDirtyChapter(chapter)
        let payload = ChapterPatchPayload(chapter)
        let baseChapter = sync.cache.chapter(id: chapter.id) ?? chapter
        let base = ChapterPatchPayload(baseChapter)
        let receipt = sync.beginDirectMutation(kind: .chapter, id: chapter.id, path: "/chapters/\(chapter.id)", method: "PATCH", baseRevision: chapter.contentRevision, payload: payload, baseSnapshot: base)
        let startingRevision = localEditRevision
        let requestID = UUID()
        saveRequestID = requestID
        isSaving = true
        saveState = .savingRemotely
        defer {
            sync.finishDirectMutation(receipt)
            if saveRequestID == requestID { isSaving = false }
        }
        do {
            let saved: Chapter = try await session.api.request("/chapters/\(chapter.id)", method: "PATCH", body: payload, ifMatch: chapter.contentRevision)
            guard !sync.cache.isDeleted(kind: .chapter, id: chapter.id) else { return nil }
            sync.cache.saveChapter(saved)
            sync.acknowledge(receipt, response: saved)
            sync.markOnline()
            guard currentChapter?.id == chapter.id, saveRequestID == requestID,
                  session.bookContextID == bookContext, session.currentBook?.id == chapter.bookId else { return saved }
            // Keystrokes landing during the round trip must survive it. The
            // response reflects the text we sent, so adopting it wholesale
            // would silently roll the editor back and then mark it synced.
            // ChapterRefreshReconciler is not usable here: saveState is
            // `.savingRemotely` for the whole call, which it always reads as
            // divergence. The edit counter is the only signal that matters.
            guard localEditRevision == startingRevision else {
                if currentChapter?.contentRevision == chapter.contentRevision {
                    currentChapter?.contentRevision = saved.contentRevision
                }
                saveState = .unsaved
                return saved
            }
            currentChapter = saved
            cache.saveClean(saved)
            restoredLocalDraft = false
            saveState = .synced
            return saved
        } catch {
            if let conflict = error as? APIError, case .writeConflict = conflict {
                await sync.recordWriteConflict(kind: .chapter, id: chapter.id, path: "/chapters/\(chapter.id)", method: "PATCH", baseRevision: chapter.contentRevision, payload: payload, baseSnapshot: base, receipt: receipt, error: conflict, api: session.api)
                guard currentChapter?.id == chapter.id, saveRequestID == requestID, localEditRevision == startingRevision,
                      session.bookContextID == bookContext, session.currentBook?.id == chapter.bookId else { return nil }
                if sync.conflict(for: .chapter, id: chapter.id) == nil {
                    saveState = .localDraft
                    return nil
                }
                saveState = .remoteSaveFailed(message: "章节已在另一设备更新；本机内容已保留，等待比较。", localDraftPreserved: localSnapshotSaved)
                session.notices.publish("章节已在另一设备更新；本机内容已保留。")
                return nil
            }
            let presented = LinoErrorPresenter.present(error: error)
            let queued = sync.enqueueDirectFailure(
                error, kind: .chapter, id: chapter.id, path: "/chapters/\(chapter.id)", method: "PATCH",
                baseRevision: chapter.contentRevision, payload: payload, baseSnapshot: base, receipt: receipt
            )
            guard currentChapter?.id == chapter.id, saveRequestID == requestID, localEditRevision == startingRevision,
                  session.bookContextID == bookContext, session.currentBook?.id == chapter.bookId else { return nil }
            switch (localSnapshotSaved, queued) {
            case (false, false):
                saveState = .localSaveFailed(message: "正文和待同步副本都未能安全写入本机，请立即复制正文后重试。")
                session.notices.publish("正文和待同步副本都未能安全写入本机，请立即复制正文后重试。", critical: true)
            case (true, false):
                saveState = .remoteSaveFailed(
                    message: "本机草稿已保存，但未能进入自动同步队列：\(presented.message)",
                    localDraftPreserved: true
                )
                session.notices.publish("本机草稿已保存，但未能进入自动同步队列：\(presented.message)", critical: true, tone: .error)
            case (false, true):
                saveState = .remoteSaveFailed(
                    message: "本机草稿缓存未写入，但待同步副本已保存：\(presented.message)",
                    localDraftPreserved: true
                )
            case (true, true):
                if case APIError.transport = error {
                    saveState = .localDraft
                } else {
                    saveState = .remoteSaveFailed(message: presented.message, localDraftPreserved: true)
                }
            }
            return nil
        }
    }

    func importDraft(_ text: String) async -> Chapter? {
        guard let chapter = currentChapter else { return nil }
        let operationID = beginAction()
        let revision = localEditRevision
        do {
            let imported: Chapter = try await session.api.request("/chapters/\(chapter.id)/import", method: "POST", body: ChapterImportPayload(draft_text: text), ifMatch: chapter.contentRevision)
            sync.cache.saveChapter(imported)
            guard actionIsCurrent(operationID, chapterID: chapter.id, revision: revision) else { return imported }
            draftUndo = nil
            currentChapter = imported
            checkerResult = nil
                checkerAppliesToVisibleDraft = false
            preflightAcceptanceMessage = nil
            cache.saveClean(imported)
            ChapterTaskOutcomeStore.clear(chapterID: imported.id)
            writingPhase = .idle
            restoredLocalDraft = false
            saveState = .synced
            return imported
        } catch {
            session.notices.publish(error)
            return nil
        }
    }

    /// Saves current edits, then starts (or restarts) the background write
    /// job and returns immediately once it has been accepted by the server.
    /// Progress is observed via `writingPhase`/`currentChapter`, updated by
    /// the polling task started here.
    func generate(continuationIsCurrent: @MainActor () -> Bool = { true }) async -> Chapter? {
        guard !Task.isCancelled, continuationIsCurrent(),
              let chapter = currentChapter, !writingPhase.isActive, !isSaving, !checkerRefreshing else { return nil }
        guard chapter.status != "finalized" else {
            session.notices.publish("请先重新编辑本章，再生成正文。")
            return nil
        }
        let operationID = beginAction()
        let startingRevision = localEditRevision
        let replace = !chapter.draftText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || chapter.status == "writing"
        currentValidationReason = nil
        preflightAcceptanceMessage = nil
        guard let saved = await save(),
              !Task.isCancelled, continuationIsCurrent(),
              actionIsCurrent(operationID, chapterID: chapter.id, revision: startingRevision) else { return nil }
        return await startWrite(chapter: saved, operationID: operationID,
                                revision: startingRevision, replaceDraft: replace)
    }

    /// Finalizes the draft after confirmation of the current server revision.
    func accept(overrideChecker: Bool = false, allowShortDraft: Bool = false) async -> Chapter? {
        guard let chapter = editableDraft, chapter.draftText.contains(where: { !$0.isWhitespace }) else { return nil }
        let operationID = beginAction()
        let startingRevision = localEditRevision
        guard let saved = await save(),
              actionIsCurrent(operationID, chapterID: chapter.id, revision: startingRevision) else { return nil }
        let noticeLocation = noticeLocation(for: saved)
        currentValidationReason = nil
        preflightAcceptanceMessage = nil
        ChapterTaskOutcomeStore.clear(chapterID: saved.id)
        writingPhase = .accepting
        do {
            let status = try await session.api.accept(
                chapterId: saved.id, contentRevision: saved.contentRevision,
                overrideChecker: overrideChecker, allowShortDraft: allowShortDraft
            )
            guard actionIsCurrent(operationID, chapterID: saved.id, revision: startingRevision) else { return nil }
            applyJobStatus(status, chapterId: saved.id)
            if !Self.isTerminalPhase(status.phase) {
                pollJob(chapterId: saved.id)
            }
            return currentChapter
        } catch {
            _ = await recordActionRevisionConflictIfNeeded(error, chapter: saved)
            if await adoptRunningJobIfNeeded(
                error, chapterId: saved.id, operationID: operationID, revision: startingRevision
            ) {
                return currentChapter
            }
            if Self.acceptanceResultMayBeUnknown(error) {
                switch await reconcileAcceptanceAfterUncertainResult(
                    chapterId: saved.id, operationID: operationID, revision: startingRevision
                ) {
                case .observed:
                    return actionIsCurrent(operationID, chapterID: saved.id, revision: startingRevision)
                        ? currentChapter
                        : nil
                case .unknown(let observationError):
                    markAcceptanceResultUnknown(
                        observationError,
                        originalError: error,
                        chapter: saved,
                        operationID: operationID,
                        revision: startingRevision,
                        noticeLocation: noticeLocation
                    )
                    return nil
                }
            }
            if let message = Self.preflightAcceptanceOverrideMessage(from: error) {
                _ = publishStartFailure(
                    error,
                    chapter: saved,
                    operationID: operationID,
                    noticeLocation: noticeLocation,
                    action: "接受正文"
                )
                // The server has explicitly rejected this first attempt, so
                // it is safe to leave the request phase. Only the narrow
                // server-approved length rules expose a second, confirmed
                // accept; character and empty-body failures remain blockers.
                guard actionIsCurrent(operationID, chapterID: saved.id, revision: startingRevision) else {
                    return nil
                }
                // A short-draft acknowledgement follows a successful Checker
                // result. It is an independent author confirmation, never a
                // failed recheck, so preserve that result for the dialog and
                // the second request.
                if !Self.isShortDraftConfirmationRequired(error) {
                    checkerResult = nil
                    checkerAppliesToVisibleDraft = false
                }
                preflightAcceptanceMessage = message
                writingPhase = .idle
                return nil
            }
            if LinoErrorPresenter.code(for: error) == "checker_override_required",
               actionIsCurrent(operationID, chapterID: saved.id, revision: startingRevision) {
                markCheckerStale()
            }
            applyStartFailure(
                error,
                chapter: saved,
                intendedStage: .acceptance,
                operationID: operationID,
                revision: startingRevision,
                noticeLocation: noticeLocation,
                action: "接受正文"
            )
            return nil
        }
    }

    /// Loading the background is read-only. The explicit refresh action below
    /// uses the same chapter revision and polling domain as writing and review.
    func loadReaderBackground() async {
        guard sync.networkActionsAvailable, let chapter = currentChapter,
              chapter.bookId == session.currentBook?.id else { return }
        let context = editorContextID
        let bookContext = session.bookContextID
        let revision = localEditRevision
        let requestID = UUID()
        hasViewedReaderBackground = true
        readerBackgroundReadID = requestID
        readerBackgroundLoading = true
        defer {
            if readerBackgroundReadID == requestID {
                readerBackgroundLoading = taskKind == "reader" && writingPhase.isActive
            }
        }
        func ownsResponse() -> Bool {
            !Task.isCancelled && readerBackgroundReadID == requestID && context == editorContextID
                && bookContext == session.bookContextID && localEditRevision == revision
                && chapter.id == currentChapter?.id && chapter.bookId == session.currentBook?.id
        }
        do {
            var background = try await session.api.readerBackground(chapterId: chapter.id)
            guard ownsResponse() else { return }
            if let currentChapter, let baseline = sync.cache.chapter(id: chapter.id),
               Self.readerInputsChanged(from: baseline, to: currentChapter) {
                background.stale = background.text != nil
            }
            readerBackground = background
            if taskKind != "reader" || !writingPhase.isFailed { readerBackgroundError = nil }
            sync.markOnline()
        } catch {
            guard ownsResponse() else { return }
            readerBackgroundError = LinoErrorPresenter.present(error: error).message
        }
    }

    func refreshReaderBackground() async {
        guard canRefreshReaderBackground, let chapter = currentChapter else { return }
        let operationID = beginAction()
        let revision = localEditRevision
        let input: Chapter
        if chapter.status == "finalized" {
            guard !hasLocalInputDivergence else { return }
            input = chapter
        } else {
            guard let saved = await save() else { return }
            input = saved
        }
        guard actionIsCurrent(operationID, chapterID: input.id, revision: revision) else { return }
        readerBackgroundReadID = nil
        readerBackgroundError = nil
        readerBackgroundLoading = true
        hasViewedReaderBackground = true
        taskKind = "reader"
        writingPhase = .selectingMemory
        do {
            let status = try await session.api.refreshReaderBackground(
                chapterId: input.id, contentRevision: input.contentRevision
            )
            guard actionContextIsCurrent(operationID, chapterID: input.id) else { return }
            applyJobStatus(status, chapterId: input.id)
            if Self.isActiveJobPhase(status.phase) { pollJob(chapterId: input.id) }
        } catch {
            _ = await recordActionRevisionConflictIfNeeded(error, chapter: input)
            if await adoptRunningJobIfNeeded(error, chapterId: input.id, operationID: operationID, revision: revision) { return }
            guard actionContextIsCurrent(operationID, chapterID: input.id) else { return }
            if Self.acceptanceResultMayBeUnknown(error) {
                _ = await refreshTaskStatus()
                if activeJobID != nil || writingPhase == .idle { return }
            }
            guard actionContextIsCurrent(operationID, chapterID: input.id) else { return }
            readerBackgroundLoading = false
            guard actionIsCurrent(operationID, chapterID: input.id, revision: revision) else {
                writingPhase = .idle
                return
            }
            readerBackgroundError = LinoErrorPresenter.present(error: error).message
            applyStartFailure(
                error, chapter: input, intendedStage: .memorySelection, operationID: operationID,
                revision: revision, noticeLocation: noticeLocation(for: input), action: "刷新前文背景"
            )
        }
    }

    private func clearReaderBackground() {
        readerBackgroundReadID = nil
        hasViewedReaderBackground = false
        readerBackground = nil
        readerBackgroundLoading = false
        readerBackgroundError = nil
    }

    private func markReaderBackgroundStale() {
        if readerBackground?.text != nil { readerBackground?.stale = true }
    }

    private static func readerInputsChanged(from previous: Chapter, to current: Chapter) -> Bool {
        previous.title != current.title || previous.userPrompt != current.userPrompt
            || previous.authorNote != current.authorNote
            || previous.characterLinks.map(\.characterId).sorted() != current.characterLinks.map(\.characterId).sorted()
    }

    func refreshTaskStatus() async -> Chapter? {
        guard let chapter = currentChapter else { return nil }
        let chapterID = chapter.id
        let editorContext = editorContextID
        let bookContext = session.bookContextID
        let requestID = UUID()
        let startingRevision = localEditRevision
        let noticeLocation = noticeLocation(for: chapter)
        taskRefreshRequestID = requestID
        do {
            let remote: Chapter = try await session.api.request("/chapters/\(chapterID)")
            guard taskRefreshRequestID == requestID, editorContextID == editorContext,
                  session.bookContextID == bookContext, remote.bookId == chapter.bookId,
                  !sync.cache.isDeleted(kind: .chapter, id: chapterID),
                  remote.contentRevision >= (currentChapter?.contentRevision ?? 0),
                  currentChapter?.id == chapterID,
                  localEditRevision == startingRevision else { return nil }
            if !hasLocalInputDivergence {
                adoptRemoteChapter(remote)
            }
            let status = try await observedJobStatus(chapterId: chapterID)
            guard taskRefreshRequestID == requestID, editorContextID == editorContext,
                  session.bookContextID == bookContext, remote.bookId == chapter.bookId,
                  !sync.cache.isDeleted(kind: .chapter, id: chapterID),
                  remote.contentRevision >= (currentChapter?.contentRevision ?? 0),
                  currentChapter?.id == chapterID,
                  localEditRevision == startingRevision else { return nil }
            if shouldDeferCheckerStatus(status) {
                sync.markOnline()
                return currentChapter
            }
            switch ChapterJobReconciler.decide(
                status: status,
                chapter: remote,
                hasLocalInputDivergence: hasLocalInputDivergence
            ) {
            case .active:
                applyJobStatus(status, chapterId: chapterID)
                pollJob(chapterId: chapterID)
            case .currentTerminal:
                applyJobStatus(status, chapterId: chapterID)
            case .obsoleteTerminal:
                // A remote input update makes any terminal Checker result
                // unusable, even when this client still holds an old passed
                // badge. Clear all check-specific recovery state together.
                discardObsoleteTaskOutcome(chapterID: chapterID)
            case .unverifiedTerminal, .none:
                if !writingPhase.isFailed { writingPhase = .idle }
                pollingConnectionInterrupted = false
                taskMonitoringMessage = nil
            }
            sync.markOnline()
            return currentChapter
        } catch {
            if error is CancellationError { return nil }
            let presented = LinoErrorPresenter.present(error: error)
            session.notices.publish(
                noticeLocation + "任务状态暂时无法更新：\(presented.message)",
                critical: presented.critical,
                tone: .error,
                deduplicationKey: ChapterTaskMonitoringNoticeKey.refresh(
                    chapterID: chapterID,
                    requestID: requestID
                )
            )
            guard taskRefreshRequestID == requestID, editorContextID == editorContext,
                  session.bookContextID == bookContext,
                  !sync.cache.isDeleted(kind: .chapter, id: chapterID),
                  currentChapter?.id == chapterID,
                  localEditRevision == startingRevision else { return nil }
            pollingConnectionInterrupted = true
            taskMonitoringMessage = presented.message
            return nil
        }
    }

    func rerunChecker() async -> CheckerResult? {
        guard !writingPhase.isActive, !checkerRefreshing else { return nil }
        let operationID = beginAction()
        let startingRevision = localEditRevision
        checkerRefreshing = true
        defer {
            if actionOperationID == operationID {
                checkerRefreshing = false
            }
        }
        // The editor keeps keystrokes in memory until an explicit transition.
        // Checker must therefore flush that exact text first; otherwise the
        // backend checks the previous server draft while the UI incorrectly
        // presents the result as belonging to the edited text.
        guard let current = currentChapter else { return nil }
        let chapter: Chapter
        if current.status == "finalized" {
            // Accepted prose is immutable. A manual check reads the exact
            // server revision, so it must not send an unrelated PATCH first.
            guard !hasLocalInputDivergence else {
                session.notices.publish("本机仍有未处理的章节修改，暂时不能复查已接受正文。", tone: .error)
                return nil
            }
            chapter = current
        } else {
            guard let saved = await save() else { return nil }
            chapter = saved
        }
        guard actionIsCurrent(operationID, chapterID: chapter.id, revision: startingRevision) else { return nil }
        let noticeLocation = noticeLocation(for: chapter)
        clearPreJobCheckerFailure(chapterID: chapter.id)
        do {
            let status = try await session.api.startChecker(
                chapterId: chapter.id, contentRevision: chapter.contentRevision
            )
            guard actionContextIsCurrent(operationID, chapterID: chapter.id) else {
                if status.phase == "failed" || status.phase == "cancelled" {
                    let presented = LinoErrorPresenter.present(jobFailure: status, chapter: chapter)
                    session.notices.publish(
                        noticeLocation + presented.message,
                        critical: presented.critical,
                        tone: .error,
                        deduplicationKey: "manual-check-terminal-after-leave:\(chapter.id):\(status.jobId ?? operationID.uuidString)"
                    )
                }
                return nil
            }
            clearPreJobCheckerFailure(chapterID: chapter.id)
            applyJobStatus(status, chapterId: chapter.id)
            if !Self.isTerminalPhase(status.phase) { pollJob(chapterId: chapter.id) }
            return checkerResult
        } catch {
            if await recoverCheckerStartOutcomeIfUnknown(
                error, chapterId: chapter.id, operationID: operationID, revision: startingRevision
            ) {
                return checkerResult
            }
            if await adoptRunningJobIfNeeded(
                error, chapterId: chapter.id, operationID: operationID, revision: startingRevision
            ) {
                return checkerResult
            }
            let code = LinoErrorPresenter.code(for: error)
            if actionIsCurrent(operationID, chapterID: chapter.id, revision: startingRevision),
               LinoErrorPresenter.requiresModelSettings(code) || code == "reader_background_required" {
                // /check/start can reject before the Backend creates a JobRun
                // (for example while resolving the Checker profile). Preserve
                // the target explicitly so the recovery card leads to settings
                // instead of silently falling back to Writer work.
                checkerTarget = "visible_draft"
                applyStartFailure(
                    error,
                    chapter: chapter,
                    intendedStage: .bibleChecking,
                    operationID: operationID,
                    revision: startingRevision,
                    noticeLocation: noticeLocation,
                    action: "手动复查"
                )
                return nil
            }
            _ = await recordActionRevisionConflictIfNeeded(error, chapter: chapter)
            let presented = LinoErrorPresenter.present(error: error)
            session.notices.publish(
                noticeLocation + "手动复查未完成：\(presented.message)",
                critical: presented.critical,
                tone: .error,
                deduplicationKey: "manual-check-start:\(chapter.id):\(operationID.uuidString)"
            )
            if actionIsCurrent(operationID, chapterID: chapter.id, revision: startingRevision),
               let message = Self.preflightAcceptanceOverrideMessage(from: error) {
                checkerResult = nil
                checkerAppliesToVisibleDraft = false
                preflightAcceptanceMessage = message
            }
            return nil
        }
    }

    private func markCheckerStale() {
        if checkerAppliesToVisibleDraft {
            checkerAppliesToVisibleDraft = false
        }
        guard var result = checkerResult else { return }
        guard result.status != "stale" || result.verdict != nil else { return }
        result.status = "stale"
        result.verdict = nil
        checkerResult = result
    }

    private func saveCheckedSnapshotIfCurrent(_ result: CheckerResult?, chapter: Chapter?) {
        guard let result, result.hasConcreteVerdict, let chapter else { return }
        let snapshot = CheckedDraftSnapshot(chapter: chapter, checkerResult: result)
        if cache.saveCheckedSnapshot(snapshot) { staleCheckedSnapshot = snapshot }
    }

    func reopen() async -> Chapter? {
        guard let chapter = currentChapter, chapter.status == "finalized",
              !ChapterEditingPolicy.blocksMutation(phase: writingPhase, saving: isSaving, checking: checkerRefreshing) else { return nil }
        guard !hasLocalInputDivergence, !hasUnresolvedChapterSync(chapter.id) else {
            session.notices.publish("请先在“同步与冲突”处理本机草稿，再重新编辑本章。")
            return nil
        }
        let operationID = beginAction()
        let revision = localEditRevision
        do {
            let reopened: Chapter = try await session.api.request("/chapters/\(chapter.id)/reopen", method: "POST", ifMatch: chapter.contentRevision)
            guard actionIsCurrent(operationID, chapterID: chapter.id, revision: revision) else { return reopened }
            draftUndo = nil
            currentChapter = reopened
            sync.cache.saveChapter(reopened)
            checkerResult = nil
            checkerAppliesToVisibleDraft = false
            preflightAcceptanceMessage = nil
            cache.saveClean(reopened)
            ChapterTaskOutcomeStore.clear(chapterID: reopened.id)
            writingPhase = .idle
            restoredLocalDraft = false
            saveState = .synced
            return reopened
        } catch {
            _ = await recordActionRevisionConflictIfNeeded(error, chapter: chapter)
            session.notices.publish(error)
            return nil
        }
    }

    func cancelWriting() async -> Chapter? {
        guard canCancelJob, let chapter = currentChapter, let jobID = activeJobID else { return nil }
        let operationID = beginAction()
        let revision = localEditRevision
        let cancelledStage = writingPhase.currentStage ?? .drafting
        let cancelledKind = taskKind
        activeJobID = nil
        stopPolling(for: chapter.id)
        currentValidationReason = nil
        do {
            let cancelled = try await session.api.cancelWrite(chapterId: chapter.id, jobId: jobID)
            guard actionContextIsCurrent(operationID, chapterID: chapter.id) else { return nil }
            let latest = try? await observedJobStatus(chapterId: chapter.id)
            guard actionContextIsCurrent(operationID, chapterID: chapter.id) else { return nil }
            if let latest, latest.jobId != jobID || latest.phase != "cancelled" {
                applyJobStatus(latest, chapterId: chapter.id)
                if Self.isActiveJobPhase(latest.phase) { pollJob(chapterId: chapter.id) }
                return currentChapter
            }
            if actionIsCurrent(operationID, chapterID: chapter.id, revision: revision), !hasLocalInputDivergence {
                adoptRemoteChapter(cancelled)
            } else {
                _ = persistLocalDraftIfNeeded()
            }
            writingPhase = .cancelled(
                message: cancelledKind == "reader" ? "已取消背景刷新。" : "任务已取消，当前正文已保留。",
                stage: cancelledStage
            )
            readerBackgroundLoading = false
            if let currentChapter, !hasLocalInputDivergence {
                ChapterTaskOutcomeStore.save(phase: writingPhase, chapter: currentChapter,
                                             jobID: jobID, checkerTarget: checkerTarget)
            } else if currentChapter?.status == "writing" {
                setCurrentChapterStatus("draft_ready", chapterId: chapter.id)
            }
            return currentChapter
        } catch {
            session.notices.publish(error)
            if actionContextIsCurrent(operationID, chapterID: chapter.id) { _ = await refreshTaskStatus() }
            return nil
        }
    }

    func deleteCurrentChapter() async -> Bool {
        guard let chapter = currentChapter else { return false }
        let deletingId = chapter.id
        let operationID = beginAction()
        let revision = localEditRevision
        let localAtDelete = cache.load(chapterId: deletingId)?.updatedAt
        let sourceBookTitle = localBookTitle(for: chapter)
        stopPolling(for: deletingId)
        do {
            try await session.api.rawRequest("/chapters/\(deletingId)", method: "DELETE", ifMatch: chapter.contentRevision)
            sync.confirmDeletion(kind: .chapter, id: deletingId)
            let hasNewVisibleInput = currentChapter?.id == deletingId && localEditRevision != revision
            let hasNewCachedInput = cache.load(chapterId: deletingId).map { $0.dirty && $0.updatedAt != localAtDelete } ?? false
            let newInputSaved: Bool
            if hasNewVisibleInput, let current = currentChapter {
                newInputSaved = persistDirtyChapter(current, bookTitle: sourceBookTitle)
            } else if hasNewCachedInput {
                // The author may have navigated elsewhere while DELETE ran.
                // Freeze only source metadata; keep the cached author content.
                _ = cache.retainSource(chapterID: deletingId, bookID: chapter.bookId,
                    bookTitle: sourceBookTitle, chapterIndex: chapter.index)
                newInputSaved = true
            } else { newInputSaved = false }
            if hasNewVisibleInput || hasNewCachedInput {
                let message = newInputSaved
                    ? "原章节已删除；删除期间的新修改仅在本机保留。请到“同步中心 → 本机保留稿”查看并复制，手动另存到新章节。"
                    : "原章节已删除，但删除期间的新修改未能写入本机缓存。请立即复制当前稿件后重试。"
                session.notices.publish(message, critical: true, tone: .error)
                if currentChapter?.id == deletingId {
                    saveState = .remoteSaveFailed(message: message, localDraftPreserved: newInputSaved)
                }
            } else { cache.remove(chapterId: deletingId) }
            sync.refreshRetainedChapterDraftAvailability()
            sync.cache.removeChapter(id: deletingId, bookID: chapter.bookId)
            ChapterTaskOutcomeStore.clear(chapterID: deletingId)
            if actionIsCurrent(operationID, chapterID: deletingId, revision: revision) { clearEditorContext() }
            return true
        } catch {
            session.notices.publish(error)
            if actionIsCurrent(operationID, chapterID: deletingId, revision: revision) { resumePollingIfNeeded() }
            return false
        }
    }

    /// Called when the app returns to the foreground. Resumes polling if the
    /// current chapter's server-side status still shows a job in flight.
    func handleScenePhaseActive() {
        Task { [weak self] in await self?.refreshActiveJobIfNeeded() }
    }

    /// Both platforms reconcile background checks without relying on chapter
    /// status: a Checker does not change draft_ready/finalized. Existing
    /// currentness and local-input guards also apply on foreground activation.
    func refreshActiveJobIfNeeded() async {
        guard let chapter = currentChapter else { return }
        guard !writingPhase.isActive else { return }
        do {
            let status = try await observedJobStatus(chapterId: chapter.id)
            guard let current = currentChapter, current.id == chapter.id else { return }
            // The failed local start can be newer than this persisted job.
            // In that case even an obsolete decision must not discard the
            // settings/recovery instruction before a distinct job is seen.
            if shouldDeferCheckerStatus(status) { return }
            switch ChapterJobReconciler.decide(
                status: status,
                chapter: current,
                hasLocalInputDivergence: hasLocalInputDivergence
            ) {
            case .active:
                applyJobStatus(status, chapterId: chapter.id)
                pollJob(chapterId: chapter.id)
            case .currentTerminal:
                applyJobStatus(status, chapterId: chapter.id, announceFailure: false)
            case .obsoleteTerminal:
                discardObsoleteTaskOutcome(chapterID: chapter.id)
            case .none, .unverifiedTerminal:
                break
            }
        } catch {
            // No active job or a transient error — stay quiet.
        }
    }

    private func startWrite(chapter: Chapter, operationID: UUID, revision startingRevision: UInt64,
                            replaceDraft: Bool) async -> Chapter? {
        guard actionIsCurrent(operationID, chapterID: chapter.id, revision: startingRevision),
              currentChapter?.contentRevision == chapter.contentRevision else { return nil }
        let noticeLocation = noticeLocation(for: chapter)
        ChapterTaskOutcomeStore.clear(chapterID: chapter.id)
        taskKind = "write"
        activeJobID = nil
        writingPhase = .selectingMemory
        do {
            let status = try await session.api.startWrite(
                chapterId: chapter.id, replaceDraft: replaceDraft,
                contentRevision: chapter.contentRevision
            )
            guard actionContextIsCurrent(operationID, chapterID: chapter.id) else { return nil }
            applyJobStatus(status, chapterId: chapter.id)
            if !Self.isTerminalPhase(status.phase) {
                pollJob(chapterId: chapter.id)
            }
            return currentChapter
        } catch {
            _ = await recordActionRevisionConflictIfNeeded(error, chapter: chapter)
            if await adoptRunningJobIfNeeded(
                error, chapterId: chapter.id, operationID: operationID, revision: startingRevision
            ) {
                return currentChapter
            }
            applyStartFailure(
                error,
                chapter: chapter,
                intendedStage: .memorySelection,
                operationID: operationID,
                revision: startingRevision,
                noticeLocation: noticeLocation,
                action: "开始写作"
            )
            return nil
        }
    }

    /// Resumes polling for `currentChapter` if its server status indicates an
    /// in-flight job (used on chapter load, cold start resume, and scene
    /// activation). Cancels any stale poll for a different chapter first.
    private func resumePollingIfNeeded() {
        guard let chapter = currentChapter else { return }
        if let pollingChapterId, pollingChapterId != chapter.id {
            stopPolling(for: pollingChapterId)
        }
        switch chapter.status {
        case "writing":
            if pollingChapterId != chapter.id {
                writingPhase = .writing
                pollJob(chapterId: chapter.id)
            }
        default:
            if pollingChapterId != chapter.id {
                writingPhase = .idle
            }
        }
    }

    private func pollJob(chapterId: String) {
        pollingTask?.cancel()
        let monitorID = UUID()
        let location = currentChapter.map { noticeLocation(for: $0) } ?? ""
        pollingChapterId = chapterId
        pollingMonitorID = monitorID
        pollingErrorNotified = false
        pollingConnectionInterrupted = false
        taskMonitoringMessage = nil
        pollingTask = Task { [weak self] in
            await self?.runPolling(chapterId: chapterId, monitorID: monitorID, noticeLocation: location)
        }
    }

    private func stopPolling(for chapterId: String) {
        guard pollingChapterId == chapterId else { return }
        pollingTask?.cancel()
        pollingTask = nil
        pollingChapterId = nil
        pollingMonitorID = nil
        pollingConnectionInterrupted = false
        taskMonitoringMessage = nil
    }

    private func runPolling(chapterId: String, monitorID: UUID, noticeLocation: String) async {
        var consecutiveTransientFailures = 0
        while !Task.isCancelled {
            var delayNanoseconds = ChapterTaskPollingPolicy.normalDelayNanoseconds
            do {
                let status = try await observedJobStatus(chapterId: chapterId)
                guard !Task.isCancelled,
                      pollingChapterId == chapterId,
                      pollingMonitorID == monitorID else { return }
                pollingErrorNotified = false
                consecutiveTransientFailures = 0
                pollingConnectionInterrupted = false
                taskMonitoringMessage = nil
                applyJobStatus(status, chapterId: chapterId)
                if Self.isTerminalPhase(status.phase) {
                    pollingChapterId = nil
                    pollingMonitorID = nil
                    return
                }
            } catch {
                if error is CancellationError {
                    if Task.isCancelled { return }
                    try? await Task.sleep(nanoseconds: ChapterTaskPollingPolicy.normalDelayNanoseconds)
                    continue
                }
                guard !Task.isCancelled,
                      pollingChapterId == chapterId,
                      pollingMonitorID == monitorID else { return }
                let presented = LinoErrorPresenter.present(error: error)
                if Self.shouldRetryPolling(after: error) {
                    consecutiveTransientFailures += 1
                    pollingConnectionInterrupted = true
                    taskMonitoringMessage = presented.message
                    if !pollingErrorNotified {
                        pollingErrorNotified = true
                        session.notices.publish(
                            noticeLocation + "\(LinoErrorPresenter.connectionInterrupted)\n\(presented.message)",
                            tone: .error,
                            deduplicationKey: ChapterTaskMonitoringNoticeKey.transient(
                                chapterID: chapterId,
                                monitorID: monitorID
                            )
                        )
                    }
                    guard let retryDelay = ChapterTaskPollingPolicy.retryDelayNanoseconds(
                        afterConsecutiveFailures: consecutiveTransientFailures
                    ) else {
                        pollingTask = nil
                        pollingChapterId = nil
                        pollingMonitorID = nil
                        session.notices.publish(
                            noticeLocation + "任务状态自动重试已停止：\(presented.message)",
                            critical: presented.critical,
                            tone: .error,
                            deduplicationKey: ChapterTaskMonitoringNoticeKey.stopped(
                                chapterID: chapterId,
                                monitorID: monitorID
                            )
                        )
                        return
                    }
                    delayNanoseconds = retryDelay
                } else {
                    // Authentication, a missing job, a deterministic 4xx, and
                    // incompatible payloads cannot become healthy by polling
                    // the same endpoint forever. The server job may still be
                    // running, so retain its last known phase and stop only
                    // this local observer.
                    pollingConnectionInterrupted = true
                    taskMonitoringMessage = presented.message
                    pollingTask = nil
                    pollingChapterId = nil
                    pollingMonitorID = nil
                    session.notices.publish(
                        noticeLocation + "任务状态暂时无法更新：\(presented.message)",
                        critical: presented.critical,
                        tone: .error,
                        deduplicationKey: ChapterTaskMonitoringNoticeKey.stopped(
                            chapterID: chapterId,
                            monitorID: monitorID
                        )
                    )
                    return
                }
            }
            do {
                try await Task.sleep(nanoseconds: delayNanoseconds)
            } catch {
                return
            }
        }
    }

    private static func isTerminalPhase(_ phase: String) -> Bool {
        switch phase {
        case "done", "failed", "cancelled": return true
        default: return false
        }
    }

    private func applyJobStatus(
        _ status: WriteJobStatus,
        chapterId: String,
        announceFailure: Bool = true
    ) {
        guard let current = currentChapter, current.id == chapterId, status.chapterId == chapterId,
              current.bookId == session.currentBook?.id,
              !sync.cache.isDeleted(kind: .chapter, id: chapterId),
              ["write", "check", "reader", "accept"].contains(status.kind),
              !shouldDeferCheckerStatus(status) else { return }

        let terminal = Self.isTerminalPhase(status.phase)
        let remote = status.chapter
        if let remote, remote.id != chapterId || remote.bookId != current.bookId
            || remote.contentRevision < current.contentRevision
            || remote.contentRevision < (sync.cache.chapter(id: chapterId)?.contentRevision ?? 0) {
            // Even an outcome that was current when returned can be old now.
            if terminal { discardObsoleteTaskOutcome(chapterID: chapterId) }
            return
        }
        if terminal, status.outcomeCurrent == false {
            discardObsoleteTaskOutcome(chapterID: chapterId)
            Task { [weak self] in await self?.refreshChapter(chapterId) }
            return
        }
        if terminal, hasLocalInputDivergence {
            if status.phase == "failed" {
                let presented = LinoErrorPresenter.present(jobFailure: status, chapter: remote ?? current)
                session.notices.publish(
                    noticeLocation(for: current) + presented.message, critical: presented.critical, tone: .error,
                    deduplicationKey: "job-failure:\(chapterId):\(status.jobId ?? presented.message)", announce: false
                )
            }
            discardObsoleteTaskOutcome(chapterID: chapterId)
            if current.status == "writing" { setCurrentChapterStatus("draft_ready", chapterId: chapterId) }
            _ = persistLocalDraftIfNeeded()
            session.notices.publish("任务已结束，你在此期间的修改已保留。请保存后复查当前正文。")
            return
        }

        jobObservationID = nil
        if let jobID = status.jobId { latestTaskJobID = jobID }
        activeJobID = Self.isActiveJobPhase(status.phase) ? status.jobId : nil
        if status.kind == "check", Self.isActiveJobPhase(status.phase) {
            clearPreJobCheckerFailure(chapterID: chapterId)
        }
        if taskKind == "reader", status.kind != "reader" { readerBackgroundLoading = false }
        taskKind = status.kind
        pollingConnectionInterrupted = false
        taskMonitoringMessage = nil

        if !hasLocalInputDivergence, let remote {
            if status.kind == "write", status.checkerTarget == "visible_draft",
               remote.contentRevision > current.contentRevision {
                draftUndo = nil
            }
            adoptRemoteChapter(remote)
        }

        if status.kind == "reader" {
            applyReaderJobStatus(status, announceFailure: announceFailure)
            return
        }
        if status.kind != "write" || status.checkerTarget == "visible_draft" {
            checkerTarget = status.checkerTarget
        }
        switch status.phase {
        case "selecting_memory", "reading":
            writingPhase = .selectingMemory
            setCurrentChapterStatus("writing", chapterId: chapterId)
        case "writing":
            if let attempt = status.attempt {
                writingPhase = .writingAttempt(min(max(attempt, 1), 2))
                if let reason = Self.validationReason(from: status.violations) { currentValidationReason = reason }
            } else {
                writingPhase = .writing
            }
            setCurrentChapterStatus("writing", chapterId: chapterId)
        case "validating":
            writingPhase = .validating
            setCurrentChapterStatus("writing", chapterId: chapterId)
            if let reason = Self.validationReason(from: status.violations) { currentValidationReason = reason }
        case "checking":
            checkerAppliesToVisibleDraft = false
            writingPhase = .checking
            if status.kind == "write", status.checkerTarget != "visible_draft" {
                setCurrentChapterStatus("writing", chapterId: chapterId)
            }
        case "done":
            applyVisibleCheckerResult(from: status)
            if status.checkerTarget == "visible_draft", status.visibleCheckerResult?.hasConcreteVerdict == true,
               let chapter = currentChapter, let notice = visibleReviewFailureNotice,
               notice.chapterID == chapter.id, notice.draft == chapter.draftText {
                session.notices.dismiss(id: notice.id)
                visibleReviewFailureNotice = nil
            }
            ChapterTaskOutcomeStore.clear(chapterID: chapterId)
            checkerTarget = nil
            writingPhase = .idle
            currentValidationReason = nil
        case "failed":
            applyVisibleCheckerResult(from: status)
            applyJobFailure(status, announce: announceFailure)
        case "cancelled":
            applyVisibleCheckerResult(from: status)
            let stage = status.checkerTarget == "visible_draft" ? .bibleChecking : (writingPhase.currentStage ?? .drafting)
            writingPhase = .cancelled(message: "任务已取消，当前正文已保留。", stage: stage)
            currentValidationReason = nil
            if let chapter = currentChapter {
                ChapterTaskOutcomeStore.save(phase: writingPhase, chapter: chapter, jobID: status.jobId,
                                             checkerTarget: status.checkerTarget)
            }
        default:
            return
        }
        if terminal, remote == nil {
            Task { [weak self] in await self?.refreshChapter(chapterId) }
        }
        if status.kind == "write", terminal || (status.phase == "checking" && remote?.contentRevision != current.contentRevision) {
            refreshViewedReaderBackground()
        }
    }

    private func applyVisibleCheckerResult(from status: WriteJobStatus) {
        // Only the current manuscript projection can attach review evidence.
        let result = status.visibleCheckerResult
        checkerResult = result
        checkerAppliesToVisibleDraft = result != nil
        saveCheckedSnapshotIfCurrent(result, chapter: currentChapter)
    }

    private func applyReaderJobStatus(_ status: WriteJobStatus, announceFailure: Bool) {
        readerBackgroundLoading = Self.isActiveJobPhase(status.phase)
        switch status.phase {
        case "selecting_memory", "reading":
            readerBackgroundError = nil
            writingPhase = .selectingMemory
        case "done":
            applyVisibleCheckerResult(from: status)
            readerBackgroundError = nil
            writingPhase = .idle
            refreshViewedReaderBackground()
        case "failed":
            applyVisibleCheckerResult(from: status)
            readerBackgroundError = LinoErrorPresenter.present(jobFailure: status, chapter: currentChapter).message
            applyJobFailure(status, announce: announceFailure)
        case "cancelled":
            applyVisibleCheckerResult(from: status)
            writingPhase = .cancelled(message: "已取消背景刷新。", stage: .memorySelection)
        default:
            break
        }
    }

    private func refreshViewedReaderBackground() {
        guard hasViewedReaderBackground else { return }
        let context = editorContextID
        let chapterID = currentChapter?.id
        Task { [weak self] in
            guard self?.editorContextID == context, self?.currentChapter?.id == chapterID else { return }
            await self?.loadReaderBackground()
        }
    }

    private func applyJobFailure(_ status: WriteJobStatus, announce: Bool) {
        let presented = LinoErrorPresenter.present(jobFailure: status, chapter: currentChapter)
        let stage = Self.failureStage(from: status)
        writingPhase = .failed(code: status.errorCode, message: presented.message, stage: stage)
        currentValidationReason = Self.validationReason(from: status.violations)
        if let chapter = currentChapter {
            ChapterTaskOutcomeStore.save(
                phase: writingPhase, chapter: chapter, validationReason: currentValidationReason,
                jobID: status.jobId, checkerTarget: status.checkerTarget
            )
        }
        let location = currentChapter.map(noticeLocation(for:)) ?? ""
        let noticeKey = "job-failure:\(status.chapterId):\(status.jobId ?? presented.message)"
        session.notices.publish(
            location + presented.message, critical: presented.critical, tone: .error,
            deduplicationKey: noticeKey, announce: announce
        )
        if stage == .bibleChecking, status.checkerTarget == "visible_draft", let chapter = currentChapter,
           let notice = session.notices.current, notice.deduplicationKey == noticeKey {
            visibleReviewFailureNotice = (notice.id, chapter.id, chapter.draftText)
        }
    }

    private func applyStartFailure(
        _ error: Error,
        chapter: Chapter,
        intendedStage: ChapterGenerationStage,
        operationID: UUID,
        revision: UInt64,
        noticeLocation: String,
        action: String
    ) {
        let presented = publishStartFailure(
            error,
            chapter: chapter,
            operationID: operationID,
            noticeLocation: noticeLocation,
            action: action
        )
        guard actionIsCurrent(operationID, chapterID: chapter.id, revision: revision) else { return }
        let code = LinoErrorPresenter.code(for: error)
        let isPreJobCheckerFailure = intendedStage == .bibleChecking
            && (LinoErrorPresenter.requiresModelSettings(code) || code == "reader_background_required")
        if isPreJobCheckerFailure {
            protectsPreJobCheckerFailure = true
            supersededCheckerJobID = latestTaskJobID
            stopPolling(for: chapter.id)
        }
        writingPhase = .failed(code: code, message: presented.message, stage: intendedStage)
        if let chapter = currentChapter {
            ChapterTaskOutcomeStore.save(
                phase: writingPhase,
                chapter: chapter,
                validationReason: currentValidationReason,
                checkerTarget: intendedStage == .bibleChecking ? checkerTarget : nil,
                isPreJobCheckerFailure: isPreJobCheckerFailure,
                supersededJobID: isPreJobCheckerFailure ? supersededCheckerJobID : nil
            )
        }
    }

    private func publishStartFailure(
        _ error: Error,
        chapter: Chapter,
        operationID: UUID,
        noticeLocation: String,
        action: String
    ) -> (message: String, critical: Bool) {
        let presented = LinoErrorPresenter.present(error: error)
        // An operation can be rejected after its initiating chapter has been
        // left. Its notice remains useful history, but the departed operation
        // must not change the new chapter's local state.
        session.notices.publish(
            noticeLocation + "\(action)未完成：\(presented.message)",
            critical: presented.critical,
            tone: .error,
            deduplicationKey: "start-failure:\(chapter.id):\(operationID.uuidString)"
        )
        return presented
    }

    private static func acceptanceResultMayBeUnknown(_ error: Error) -> Bool {
        if error is DecodingError { return true }
        guard let apiError = error as? APIError else { return false }
        switch apiError {
        case .transport:
            return true
        case .http(let status, _):
            return status == 408 || status == 429 || status >= 500
        case .validation(let status, _, _, _, _):
            return status == 408 || status == 429 || status >= 500
        case .sopFailure(let failure):
            return failure.statusCode == 408 || failure.statusCode == 429 || failure.statusCode >= 500
        default:
            return false
        }
    }

    private enum AcceptanceReconciliation {
        case observed
        case unknown(Error)
    }

    /// Resolves an ambiguous accept response without issuing another accept.
    /// A failed read remains explicitly unknown; it is never persisted as a
    /// rejected acceptance because the server may already have finalized the
    /// prose before the response disappeared.
    private func reconcileAcceptanceAfterUncertainResult(
        chapterId: String,
        operationID: UUID,
        revision: UInt64
    ) async -> AcceptanceReconciliation {
        do {
            let remote: Chapter = try await session.api.request("/chapters/\(chapterId)")
            guard actionIsCurrent(operationID, chapterID: chapterId, revision: revision) else {
                return .observed
            }
            if !hasLocalInputDivergence {
                currentChapter = remote
                sync.cache.saveChapter(remote)
                cache.saveClean(remote)
                saveState = .synced
            }
            let observationID = UUID()
            jobObservationID = observationID
            let observed = try? await session.api.jobStatus(chapterId: chapterId)
            guard jobObservationID == observationID else { return .observed }
            if let status = observed,
               actionIsCurrent(operationID, chapterID: chapterId, revision: revision) {
                switch ChapterJobReconciler.decide(
                    status: status,
                    chapter: remote,
                    hasLocalInputDivergence: hasLocalInputDivergence
                ) {
                case .active:
                    applyJobStatus(status, chapterId: chapterId)
                    pollJob(chapterId: chapterId)
                case .currentTerminal:
                    applyJobStatus(status, chapterId: chapterId)
                case .obsoleteTerminal, .unverifiedTerminal, .none:
                    writingPhase = .idle
                }
            } else if remote.status == "finalized" {
                writingPhase = .idle
            } else {
                writingPhase = .idle
                session.notices.publish(
                    "接受请求没有在服务器完成，正文仍可继续修改后再接受。",
                    tone: .error,
                    deduplicationKey: "accept-not-completed:\(chapterId):\(operationID.uuidString)"
                )
            }
            sync.markOnline()
            return .observed
        } catch {
            return .unknown(error)
        }
    }

    private func markAcceptanceResultUnknown(
        _ observationError: Error,
        originalError: Error,
        chapter: Chapter,
        operationID: UUID,
        revision: UInt64,
        noticeLocation: String
    ) {
        let id = (originalError as? APIError)?.serverRequestID
        let readReason: String
        if observationError is DecodingError {
            readReason = "服务器的刷新结果无法读取"
        } else if let apiError = observationError as? APIError {
            switch apiError {
            case .transport: readReason = "刷新时未能连接服务器"
            case .sopFailure(let failure):
                readReason = [401, 403].contains(failure.statusCode) ? "刷新时登录状态无效" : "刷新时服务器暂不可用"
            case .http(let status, _), .validation(let status, _, _, _, _):
                readReason = [401, 403].contains(status) ? "刷新时登录状态无效" : "刷新时服务器暂不可用"
            default: readReason = "当前无法读取服务器状态"
            }
        } else {
            readReason = "当前无法读取服务器状态"
        }
        let location = id.map { "服务端记录编号：\($0)" } ?? "未取得服务端记录编号"
        let message = "接受结果尚不能确认：\(readReason)。正文状态需刷新确认。\(location)。下一步：只刷新章节和任务状态，确认前不要重复接受。"
        session.notices.publish(
            noticeLocation + message,
            critical: true,
            tone: .error,
            deduplicationKey: "accept-unknown:\(chapter.id):\(operationID.uuidString)"
        )
        guard actionIsCurrent(operationID, chapterID: chapter.id, revision: revision) else { return }
        // Keep `.accepting`: a second accept could duplicate an operation the
        // server already started. Only the read-only refresh can resolve it.
        pollingConnectionInterrupted = true
        taskMonitoringMessage = message
    }

    private static func preflightAcceptanceOverrideMessage(from error: Error) -> String? {
        guard let apiError = error as? APIError,
              let payload = apiError.validationPayload else { return nil }
        let code = payload.code
        let violations = payload.violations
        if code == "short_draft_confirmation_required" {
            return LinoErrorPresenter.present(error: apiError).message
        }
        guard ["checker_preflight_failed", "accept_preflight_failed", "accept_override_required"].contains(code),
              ChapterPreflightOverridePolicy.permitsExplicitAcceptance(violations) else { return nil }
        return LinoErrorPresenter.present(error: apiError).message
    }

    private static func isShortDraftConfirmationRequired(_ error: Error) -> Bool {
        (error as? APIError)?.validationPayload?.code == "short_draft_confirmation_required"
    }

    private func noticeLocation(for chapter: Chapter) -> String {
        let book = session.currentBook.map { "《\($0.title)》" } ?? ""
        return "\(book)第 \(chapter.index) 章\n"
    }

    private static func shouldRetryPolling(after error: Error) -> Bool {
        if error is DecodingError { return false }
        guard let apiError = error as? APIError else { return false }
        switch apiError {
        case .transport:
            return true
        case .http(let status, _):
            return status == 408 || status == 429 || status >= 500
        case .validation(let status, _, _, _, _):
            return status == 408 || status == 429 || status >= 500
        case .sopFailure(let failure):
            return failure.statusCode == 408 || failure.statusCode == 429 || failure.statusCode >= 500
        default:
            return false
        }
    }

    @discardableResult
    private func recordActionRevisionConflictIfNeeded(_ error: Error, chapter: Chapter) async -> Bool {
        guard let apiError = error as? APIError,
              case .writeConflict = apiError else { return false }
        let snapshot = ChapterPatchPayload(chapter)
        await sync.recordWriteConflict(
            kind: .chapter, id: chapter.id,
            path: "/chapters/\(chapter.id)", method: "PATCH",
            baseRevision: chapter.contentRevision,
            payload: snapshot, baseSnapshot: snapshot,
            error: apiError, api: session.api
        )
        return true
    }

    /// A 409 `write_running` means another client (or a previous request whose
    /// response was lost) already owns the chapter job. Adopt its latest
    /// snapshot instead of turning a healthy in-flight job into a local error.
    private func adoptRunningJobIfNeeded(
        _ error: Error,
        chapterId: String,
        operationID: UUID,
        revision: UInt64
    ) async -> Bool {
        guard let code = (error as? APIError)?.validationPayload?.code,
              code == "write_running" else { return false }
        do {
            let status = try await observedJobStatus(chapterId: chapterId)
            guard actionIsCurrent(operationID, chapterID: chapterId, revision: revision) else { return true }
            applyJobStatus(status, chapterId: chapterId)
            if Self.isTerminalPhase(status.phase) {
                if status.chapter == nil {
                    await refreshChapter(chapterId)
                }
            } else if Self.isActiveJobPhase(status.phase) {
                pollJob(chapterId: chapterId)
            } else {
                // An unexpected/stale snapshot such as `idle` is not a job to
                // poll forever. Reconcile the chapter and return to rest.
                writingPhase = .idle
                await refreshChapter(chapterId)
            }
            return true
        } catch {
            if error is CancellationError { return true }
            return false
        }
    }

    /// A connection drop or response decoding failure after `POST /check/start`
    /// cannot distinguish a server-side start from a local failure.  Observe
    /// the existing job exactly once; do not turn uncertainty into a second
    /// Checker request.
    private func recoverCheckerStartOutcomeIfUnknown(
        _ error: Error,
        chapterId: String,
        operationID: UUID,
        revision: UInt64
    ) async -> Bool {
        guard Self.checkerStartOutcomeMayBeUnknown(error) else { return false }
        let precedingJobID = latestTaskJobID
        var supersededJobID: String?
        do {
            let status = try await observedJobStatus(chapterId: chapterId)
            guard actionIsCurrent(operationID, chapterID: chapterId, revision: revision) else { return true }
            // Only an active, explicitly visible Checker job with a durable
            // job ID can be the post that lost its response.  A terminal
            // record (even `outcome_current`) may be an older check of the
            // same prose, and therefore cannot prove this POST succeeded.
            let isMatchingActiveChecker = status.kind == "check"
                && status.phase == "checking"
                && status.checkerTarget == "visible_draft"
                && status.outcomeCurrent == nil
                && status.jobId != nil
            if isMatchingActiveChecker {
                applyJobStatus(status, chapterId: chapterId)
                pollJob(chapterId: chapterId)
                return true
            }
            // A different durable job, absent before this action, may have
            // already completed while its POST response was lost. Never
            // freeze that new current result as the superseded old job.
            if let precedingJobID, let jobID = status.jobId,
               jobID != precedingJobID, status.kind == "check",
               status.checkerTarget == "visible_draft", status.outcomeCurrent == true,
               Self.isTerminalPhase(status.phase) {
                applyJobStatus(status, chapterId: chapterId)
                return true
            }
            supersededJobID = status.jobId
        } catch {
            if error is CancellationError { return true }
            // The monitor state below deliberately remains unresolved.  It
            // gives the author a read-only recovery action instead of posting
            // the same Checker request again after a lost response.
        }
        guard actionIsCurrent(operationID, chapterID: chapterId, revision: revision) else { return true }
        pollingConnectionInterrupted = true
        taskMonitoringMessage = "复查是否已启动暂未确认；可刷新状态，或重新复查当前正文。"
        checkerTarget = "visible_draft"
        protectsPreJobCheckerFailure = true
        supersededCheckerJobID = supersededJobID ?? latestTaskJobID
        stopPolling(for: chapterId)
        writingPhase = .failed(
            code: "checker_start_unconfirmed",
            message: taskMonitoringMessage ?? "复查是否已启动暂未确认。",
            stage: nil
        )
        if let chapter = currentChapter, chapter.id == chapterId {
            ChapterTaskOutcomeStore.save(
                phase: writingPhase,
                chapter: chapter,
                checkerTarget: checkerTarget,
                isPreJobCheckerFailure: true,
                supersededJobID: supersededCheckerJobID
            )
        }
        return true
    }

    private static func checkerStartOutcomeMayBeUnknown(_ error: Error) -> Bool {
        if error is DecodingError { return true }
        guard let apiError = error as? APIError else { return false }
        if case .transport = apiError { return true }
        return false
    }

    private static func validationReason(from violations: [Violation]?) -> String? {
        let messages = violations?
            .map { $0.message.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty } ?? []
        guard !messages.isEmpty else { return nil }
        return messages.joined(separator: "；")
    }

    private static func failureStage(from status: WriteJobStatus) -> ChapterGenerationStage? {
        ChapterJobFailureStage.resolve(status)
    }

    private static func isActiveJobPhase(_ phase: String) -> Bool {
        switch phase {
        case "selecting_memory", "reading", "writing", "validating", "checking": return true
        default: return false
        }
    }

    /// A terminal Checker row only proves the action that created that row.
    /// It cannot resolve a later start request that either failed before a
    /// JobRun was written or lost its response.  Until a new active job is
    /// observed or the author makes another explicit request, preserve the
    /// newer local recovery state through every observer entrance.
    private func shouldDeferCheckerStatus(_ status: WriteJobStatus) -> Bool {
        guard protectsPreJobCheckerFailure,
              status.kind == "check",
              status.checkerTarget == checkerTarget || status.checkerTarget == nil else {
            return false
        }
        // When the preflight saw a durable old job, its active state is just
        // as old as its terminal state. It cannot displace a newer local
        // configuration failure. A different active job confirms a later
        // request and may safely clear this local recovery state.
        if let supersededCheckerJobID {
            return status.jobId == supersededCheckerJobID
        }
        // With no job identity, only a terminal row is provably older. An
        // active visible check may be the POST whose response was lost and is
        // still allowed to establish its own durable identity.
        return Self.isTerminalPhase(status.phase)
    }

    private func clearPreJobCheckerFailure(chapterID: String) {
        protectsPreJobCheckerFailure = false
        supersededCheckerJobID = nil
        guard let chapter = currentChapter, chapter.id == chapterID,
              let outcome = ChapterTaskOutcomeStore.load(chapter: chapter),
              outcome.isPreJobCheckerFailure else { return }
        ChapterTaskOutcomeStore.clear(chapterID: chapterID)
    }

    private func setCurrentChapterStatus(_ status: String, chapterId: String) {
        guard var chapter = currentChapter, chapter.id == chapterId else { return }
        chapter.status = status
        currentChapter = chapter
    }

    /// Performs a silent one-shot `/job` reconciliation after loading the
    /// chapter. This is what recovers failures that completed while the app was
    /// terminated or on another client. A terminal snapshot is applied only
    /// when the server marks it current for the chapter version just loaded.
    private func reconcileLatestJobOnLoad(chapterId: String) async -> Bool {
        guard let chapter = currentChapter, chapter.id == chapterId else { return false }
        do {
            let status = try await observedJobStatus(chapterId: chapterId)
            guard let latestChapter = currentChapter, latestChapter.id == chapterId else { return true }
            if shouldDeferCheckerStatus(status) { return true }
            switch ChapterJobReconciler.decide(
                status: status,
                chapter: latestChapter,
                hasLocalInputDivergence: hasLocalInputDivergence
            ) {
            case .active:
                applyJobStatus(status, chapterId: chapterId)
                pollJob(chapterId: chapterId)
                return true
            case .currentTerminal:
                applyJobStatus(status, chapterId: chapterId, announceFailure: false)
                return true
            case .obsoleteTerminal:
                discardObsoleteTaskOutcome(chapterID: chapterId)
                return true
            case .unverifiedTerminal, .none:
                return false
            }
        } catch {
            if error is CancellationError { return true }
            // Loading the chapter remains useful even if this optional
            // reconciliation request fails. Active chapter.status still falls
            // back to the normal retrying poll path below.
            return false
        }
    }

    private func discardObsoleteTaskOutcome(chapterID: String) {
        ChapterTaskOutcomeStore.clear(chapterID: chapterID)
        clearPreJobCheckerFailure(chapterID: chapterID)
        writingPhase = .idle
        activeJobID = nil
        if taskKind == "reader" { readerBackgroundLoading = false }
        taskKind = nil
        currentValidationReason = nil
        checkerResult = nil
        checkerAppliesToVisibleDraft = false
        checkerTarget = nil
        preflightAcceptanceMessage = nil
        pollingConnectionInterrupted = false
        taskMonitoringMessage = nil
    }

    private var hasLocalInputDivergence: Bool {
        switch saveState {
        case .synced:
            return false
        case .unsaved, .savingLocally, .localDraft, .localSaveFailed, .restoredLocalDraft,
             .savingRemotely, .remoteSaveFailed:
            return true
        }
    }

    private func refreshChapter(_ chapterId: String) async {
        guard let starting = currentChapter, starting.id == chapterId,
              starting.bookId == session.currentBook?.id,
              !sync.cache.isDeleted(kind: .chapter, id: chapterId) else { return }
        let context = editorContextID
        let bookContext = session.bookContextID
        let startingRevision = localEditRevision
        let requestID = UUID()
        chapterRefreshRequestID = requestID
        guard let refreshed: Chapter = try? await session.api.request("/chapters/\(chapterId)") else { return }
        guard editorContextID == context, session.bookContextID == bookContext,
              chapterRefreshRequestID == requestID, !Task.isCancelled,
              let current = currentChapter, current.id == chapterId, current.bookId == starting.bookId,
              refreshed.id == chapterId, refreshed.bookId == starting.bookId,
              current.contentRevision >= starting.contentRevision,
              refreshed.contentRevision >= current.contentRevision,
              refreshed.contentRevision >= (sync.cache.chapter(id: chapterId)?.contentRevision ?? 0),
              !sync.cache.isDeleted(kind: .chapter, id: chapterId) else { return }
        guard ChapterRefreshReconciler.shouldReplaceLocal(
            startingRevision: startingRevision,
            currentRevision: localEditRevision,
            hasLocalInputDivergence: hasLocalInputDivergence
        ) else { return }
        adoptRemoteChapter(refreshed)
    }

    /// A successful chapter read is enough to make old local evidence stale.
    /// The accompanying /job read may fail, so it cannot be the only place
    /// that invalidates a pass attached to the former prose or Bible.
    private func adoptRemoteChapter(_ remote: Chapter) {
        guard !sync.cache.isDeleted(kind: .chapter, id: remote.id),
              remote.contentRevision >= (sync.cache.chapter(id: remote.id)?.contentRevision ?? 0),
              currentChapter?.id != remote.id || remote.contentRevision >= (currentChapter?.contentRevision ?? 0) else { return }
        let current = currentChapter.flatMap { $0.id == remote.id ? $0 : nil }
        let changedReaderInputs = current.map { Self.readerInputsChanged(from: $0, to: remote) } ?? false
        let changedCheckerInput = changedReaderInputs || (current.map { $0.draftText != remote.draftText } ?? false)
        if remote.status == "finalized" || current?.draftText != remote.draftText { draftUndo = nil }
        if changedReaderInputs { markReaderBackgroundStale() }
        currentChapter = remote
        sync.cache.saveChapter(remote)
        cache.saveClean(remote)
        saveState = .synced
        guard changedCheckerInput else { return }
        checkerResult = nil
        checkerAppliesToVisibleDraft = false
        checkerTarget = nil
        preflightAcceptanceMessage = nil
        clearPreJobCheckerFailure(chapterID: remote.id)
    }

    private func clearTaskOutcome(chapterID: String) {
        jobObservationID = nil
        let hadPersistedOutcome: Bool
        switch writingPhase {
        case .failed, .cancelled:
            hadPersistedOutcome = true
        default:
            hadPersistedOutcome = currentValidationReason != nil
        }
        if hadPersistedOutcome {
            ChapterTaskOutcomeStore.clear(chapterID: chapterID)
        }
        clearPreJobCheckerFailure(chapterID: chapterID)
        switch writingPhase {
        case .failed, .cancelled:
            writingPhase = .idle
            currentValidationReason = nil
        default:
            break
        }
    }
}

private struct ChapterImportPayload: Encodable, Sendable {
    let draft_text: String
}
