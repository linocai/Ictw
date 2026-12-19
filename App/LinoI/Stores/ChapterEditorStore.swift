import Foundation
import SwiftUI

@MainActor
final class ChapterEditorStore: ObservableObject {
    enum ProductionContextAction: String, Sendable {
        case write, check, archiveRetry
        var title: String {
            switch self {
            case .write: "开始写作"
            case .check: "复查正文"
            case .archiveRetry: "重新整理记忆"
            }
        }
    }

    struct PendingProductionContext: Identifiable, Sendable {
        let action: ProductionContextAction
        let chapterID: String
        let readiness: ProductionReadiness
        var id: String { "\(action.rawValue)|\(chapterID)|\(readiness.contextToken)" }
    }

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
    @Published private(set) var memoryContext: MemoryContext?
    @Published private(set) var checkerResult: CheckerResult?
    /// Checker metadata for the latest rejected backend-only candidate. This
    /// is intentionally separate from `checkerResult`, which always belongs
    /// to the text currently visible in the editor.
    @Published private(set) var failedCandidateCheckerResult: CheckerResult?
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
    /// Non-empty exactly when the editor should offer "本章豁免并重试".
    @Published private(set) var pendingExemptionNames: [String] = []
    @Published private(set) var pendingProductionContext: PendingProductionContext?
    /// Only the opaque server job ID is retained for the candidate retry.
    @Published private(set) var candidateCheckerRetrySourceJobID: String?
    /// Backend-declared Checker object identity. This is never inferred from
    /// parent_job_id because visible prose may have originated from Writer.
    @Published private(set) var checkerTarget: String?

    private let session: AppSession
    let sync: ClientSyncStore
    private let cache = ChapterDraftCache()
    private var pollingTask: Task<Void, Never>?
    private var pollingChapterId: String?
    private var pollingMonitorID: UUID?
    private var pollingErrorNotified = false
    private var actionOperationID: UUID?
    private var actionBookContextID: UUID?
    private var taskRefreshRequestID: UUID?
    private var jobObservationID: UUID?
    private var chapterLoadRequestID: UUID?
    private var saveRequestID: UUID?
    private var checkerRetryRequestID: String?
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

    init(session: AppSession, sync: ClientSyncStore = ClientSyncStore()) {
        self.session = session
        self.sync = sync
    }

    var draftCharCount: Int {
        currentChapter?.draftText.filter { !$0.isWhitespace }.count ?? 0
    }

    /// Identity choices are valid only when they were returned for the text
    /// presently on screen. Hidden generated candidates never reach this
    /// property, so a clarification card cannot reveal or act on them.
    var visibleIdentityIssues: [CheckerIdentityIssue] {
        guard checkerAppliesToVisibleDraft else { return [] }
        return checkerResult?.identityIssues ?? []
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
        taskRefreshRequestID = nil
        jobObservationID = nil
        chapterLoadRequestID = nil
        isLoading = false
        return operationID
    }

    private func actionIsCurrent(_ operationID: UUID, chapterID: String, revision: UInt64) -> Bool {
        actionOperationID == operationID
            && actionBookContextID == session.bookContextID
            && currentChapter?.id == chapterID
            && currentChapter?.bookId == session.currentBook?.id
            && localEditRevision == revision
    }

    private func invalidateInFlightOperations() {
        actionOperationID = nil
        actionBookContextID = nil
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
        memoryContext = nil
        checkerResult = nil
        failedCandidateCheckerResult = nil
        checkerAppliesToVisibleDraft = false
        checkerRefreshing = false
        preflightAcceptanceMessage = nil
        staleCheckedSnapshot = nil
        restoredLocalDraft = false
        pendingExemptionNames = []
        pendingProductionContext = nil
        candidateCheckerRetrySourceJobID = nil
        checkerTarget = nil
        latestTaskJobID = nil
        checkerRetryRequestID = nil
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
        memoryContext = nil
        checkerResult = nil
        failedCandidateCheckerResult = nil
        candidateCheckerRetrySourceJobID = nil
        checkerTarget = nil
        checkerAppliesToVisibleDraft = false
        checkerRefreshing = false
        preflightAcceptanceMessage = nil
        staleCheckedSnapshot = nil
        latestTaskJobID = nil
        checkerRetryRequestID = nil
        protectsPreJobCheckerFailure = false
        supersededCheckerJobID = nil
        defer {
            if chapterLoadRequestID == requestID { isLoading = false }
        }
        // Offline-first reading. A local snapshot is safe to render because it
        // is explicitly labelled by `sync.state`; a later refresh never
        // replaces an unsent local draft.
        if let cached = sync.cache.chapter(id: summary.id) {
            currentChapter = sync.overlayChapter(cached)
            let local = cache.load(chapterId: cached.id)
            if let local, local.shouldRestore(over: cached) || (local.dirty && local.baseRevision != nil) {
                restoreLocalDraft(local, over: cached)
            } else {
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
            if let local, !replacesLocal, !remoteMatchesLocal,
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
                    _ = cache.saveDirty(visible)
                    saveState = .localDraft
                } else {
                    cache.saveClean(remote)
                    saveState = .synced
                }
            }
            sync.markOnline()
            staleCheckedSnapshot = cache.loadCheckedSnapshot(chapterId: remote.id)
            pendingExemptionNames = []
            currentValidationReason = nil
            if pollingChapterId != remote.id {
                writingPhase = .idle
            }

            // A Checker profile can fail before /check/start creates a new
            // JobRun. Restore that newer local instruction before asking the
            // server about an older terminal run, otherwise the old failure
            // would repaint the same unchanged prose after every cold load.
            if let outcome = ChapterTaskOutcomeStore.load(chapter: remote),
               outcome.isPreJobCheckerFailure {
                writingPhase = outcome.phase
                currentValidationReason = outcome.validationReason
                pendingExemptionNames = outcome.pendingExemptionNames
                checkerTarget = outcome.checkerTarget
                candidateCheckerRetrySourceJobID = outcome.candidateCheckerRetrySourceJobID
                checkerRetryRequestID = outcome.checkerRetryRequestID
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
               let outcome = ChapterTaskOutcomeStore.load(chapter: chapter) {
                writingPhase = outcome.phase
                currentValidationReason = outcome.validationReason
                pendingExemptionNames = outcome.pendingExemptionNames
                checkerTarget = outcome.checkerTarget
                candidateCheckerRetrySourceJobID = outcome.candidateCheckerRetrySourceJobID
                checkerRetryRequestID = outcome.checkerRetryRequestID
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
        try? JSONDecoder.lino.decode([String: JSONValue].self, from: data)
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
              let expected = Self.payloadObject(conflict.localPayload),
              let server = try? JSONDecoder.lino.decode(Chapter.self, from: conflict.serverSnapshot),
              server.id == conflict.resourceID else { return }
        if let current = currentChapter, current.id == server.id {
            guard Self.chapterPayload(current) == expected else { return }
            localEditRevision &+= 1
            invalidateInFlightOperations()
            chapterLoadRequestID = nil
            isLoading = false
            adoptRemoteChapter(server)
            discardObsoleteTaskOutcome(chapterID: server.id)
        } else {
            guard let baseline = sync.cache.chapter(id: server.id),
                  let local = cache.load(chapterId: server.id), local.dirty,
                  Self.chapterPayload(local.apply(to: baseline)) == expected else { return }
            sync.cache.saveChapter(server)
            cache.saveClean(server)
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
        chapter[keyPath: keyPath] = value
        currentChapter = chapter
        localEditRevision &+= 1
        if keyPath == \Chapter.title || keyPath == \Chapter.userPrompt || keyPath == \Chapter.draftText {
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
        let saved = cache.saveDirty(chapter, bookTitle: localBookTitle(for: chapter))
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

    /// Completing recovery must also retire the matching in-memory draft;
    /// otherwise the next navigation would recreate the file just removed.
    func removeRetainedChapterDraft(_ draft: RetainedChapterDraft) throws {
        let isCurrent = currentChapter?.id == draft.chapterID
        if isCurrent, let current = currentChapter, !draft.matchesVisibleInputs(current) {
            let saved = cache.saveDirty(current, bookTitle: localBookTitle(for: current))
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
            let saved = cache.saveDirty(chapter, bookTitle: localBookTitle(for: chapter))
            sync.refreshRetainedChapterDraftAvailability()
            session.notices.publish(saved
                ? "原章节已删除；新增输入仅在本机保留。请到“同步中心 → 本机保留稿”查看并复制，手动另存到新章节。"
                : "原章节已删除，且新增输入未能写入本机缓存。请立即复制当前稿件；原ID不能继续保存。", critical: true, tone: .error)
            return nil
        }
        let bookContext = session.bookContextID
        // Persist the exact outgoing snapshot before the network request. If
        // PATCH fails, the UI can truthfully promise the local draft survived.
        let localSnapshotSaved = cache.saveDirty(chapter, bookTitle: localBookTitle(for: chapter))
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
            currentChapter = imported
            checkerResult = nil
            failedCandidateCheckerResult = nil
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
    func generate(acknowledgedContextToken: String? = nil,
                  continuationIsCurrent: @MainActor () -> Bool = { true }) async -> Chapter? {
        guard !Task.isCancelled, continuationIsCurrent(),
              let chapter = currentChapter, !writingPhase.isActive else { return nil }
        guard chapter.status != "finalized" else {
            // Kept as an internal invariant: normal UI flow reaches a
            // finalized chapter only through `rewrite()`, which reopens it
            // first. This message only fires if some other call site skips
            // that step, so it must point at the real path rather than the
            // dead-end "重新编辑本章" instruction v2.0.4 retired.
            session.notices.publish("请改用「重写本章」生成正文。")
            return nil
        }
        let operationID = beginAction()
        let startingRevision = localEditRevision
        let replace = !chapter.draftText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || chapter.status == "writing"
        pendingExemptionNames = []
        currentValidationReason = nil
        checkerResult = nil
        failedCandidateCheckerResult = nil
        candidateCheckerRetrySourceJobID = nil
        checkerAppliesToVisibleDraft = false
        preflightAcceptanceMessage = nil
        memoryContext = nil
        guard let saved = await save(),
              !Task.isCancelled, continuationIsCurrent(),
              actionIsCurrent(operationID, chapterID: chapter.id, revision: startingRevision) else { return nil }
        guard case let .proceed(token) = await productionReadiness(
            for: saved, action: .write, acknowledgedContextToken: acknowledgedContextToken,
            continuationIsCurrent: continuationIsCurrent
        ) else { return nil }
        guard !Task.isCancelled, continuationIsCurrent(),
              actionIsCurrent(operationID, chapterID: chapter.id, revision: startingRevision) else { return nil }
        return await startWrite(chapter: saved, operationID: operationID, revision: startingRevision,
                                replaceDraft: replace, acknowledgedContextToken: token)
    }

    /// Saves current edits, then starts the background Extractor job and
    /// returns immediately. Completion (chapter becomes `finalized`) is
    /// observed reactively via `currentChapter`.
    func accept(overrideChecker: Bool = false, allowShortDraft: Bool = false) async -> Chapter? {
        guard !writingPhase.isActive, let chapter = currentChapter else { return nil }
        let operationID = beginAction()
        let startingRevision = localEditRevision
        guard let saved = await save(),
              actionIsCurrent(operationID, chapterID: chapter.id, revision: startingRevision) else { return nil }
        let noticeLocation = noticeLocation(for: saved)
        pendingExemptionNames = []
        currentValidationReason = nil
        failedCandidateCheckerResult = nil
        preflightAcceptanceMessage = nil
        ChapterTaskOutcomeStore.clear(chapterID: saved.id)
        // No chapter is accepted until the server confirms it. In particular,
        // do not borrow Extractor's finalized semantics for a rejected accept
        // request: that was the root cause of the false “completed” UI.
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

    /// Retries only the memory archive for prose the server has already
    /// accepted. This never re-runs Checker or asks the user to accept again.
    func retryArchive(acknowledgedContextToken: String? = nil) async -> Chapter? {
        guard !writingPhase.isActive else { return nil }
        guard let accepted = currentChapter, accepted.status == "finalized" else { return nil }
        // Archive retry has no author-input transition. Calling `save()` here
        // would issue a chapter PATCH before the archive-only endpoint and
        // could submit a local divergence through a recovery button. Keep the
        // accepted revision authoritative and let a normal edit/reopen flow
        // resolve any divergence first.
        guard !hasLocalInputDivergence else {
            session.notices.publish("本机正文或章节输入尚未与服务器一致；请先处理该修改后再重新整理记忆。", tone: .error)
            return nil
        }
        let operationID = beginAction()
        let startingRevision = localEditRevision
        guard case let .proceed(token) = await productionReadiness(
            for: accepted, action: .archiveRetry, acknowledgedContextToken: acknowledgedContextToken
        ) else { return nil }
        guard actionIsCurrent(operationID, chapterID: accepted.id, revision: startingRevision) else { return nil }
        let noticeLocation = noticeLocation(for: accepted)
        ChapterTaskOutcomeStore.clear(chapterID: accepted.id)
        writingPhase = .extracting
        do {
            let status = try await session.api.retryArchive(
                chapterId: accepted.id, contentRevision: accepted.contentRevision,
                acknowledgedContextToken: token
            )
            guard actionIsCurrent(operationID, chapterID: accepted.id, revision: startingRevision) else { return nil }
            applyJobStatus(status, chapterId: accepted.id)
            if !Self.isTerminalPhase(status.phase) {
                pollJob(chapterId: accepted.id)
            }
            return currentChapter
        } catch {
            _ = await recordActionRevisionConflictIfNeeded(error, chapter: accepted)
            if await adoptRunningJobIfNeeded(
                error, chapterId: accepted.id, operationID: operationID, revision: startingRevision
            ) {
                return currentChapter
            }
            applyStartFailure(
                error,
                chapter: accepted,
                intendedStage: .extraction,
                operationID: operationID,
                revision: startingRevision,
                noticeLocation: noticeLocation,
                action: "重新整理记忆"
            )
            return nil
        }
    }

    /// Refreshes only public chapter/job state after a response was lost or
    /// automatic monitoring stopped. It never repeats accept/write/archive.
    @discardableResult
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

    func rerunChecker(acknowledgedContextToken: String? = nil) async -> CheckerResult? {
        guard !writingPhase.isActive else { return nil }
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
        guard case let .proceed(token) = await productionReadiness(
            for: chapter, action: .check, acknowledgedContextToken: acknowledgedContextToken
        ) else { return nil }
        guard actionIsCurrent(operationID, chapterID: chapter.id, revision: startingRevision) else { return nil }
        let noticeLocation = noticeLocation(for: chapter)
        clearPreJobCheckerFailure(chapterID: chapter.id)
        do {
            let status = try await session.api.startChecker(
                chapterId: chapter.id, contentRevision: chapter.contentRevision,
                acknowledgedContextToken: token
            )
            guard actionIsCurrent(operationID, chapterID: chapter.id, revision: startingRevision) else {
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
               LinoErrorPresenter.requiresModelSettings(code) {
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

    /// Rechecks exactly the opaque generated candidate identified by the
    /// server. The implementation deliberately does not route through
    /// `rerunChecker()`, which would save and inspect the visible old draft.
    func retryGeneratedCandidateChecker() async -> Chapter? {
        guard !writingPhase.isActive,
              let chapter = currentChapter,
              let sourceJobID = candidateCheckerRetrySourceJobID else { return nil }
        // A same-candidate retry may eventually promote server-side prose.
        // Do not let that promotion race an author's unsaved visible draft.
        guard !hasLocalInputDivergence else {
            session.notices.publish(
                "本机正文或章节输入尚未与服务器一致；请先保存或处理该修改后再重试检查生成稿。",
                tone: .error
            )
            return nil
        }
        let operationID = beginAction()
        let revision = localEditRevision
        let location = noticeLocation(for: chapter)
        clearPreJobCheckerFailure(chapterID: chapter.id)
        let requestID = checkerRetryRequestID ?? UUID().uuidString.lowercased()
        checkerRetryRequestID = requestID
        protectsPreJobCheckerFailure = true
        supersededCheckerJobID = latestTaskJobID
        ChapterTaskOutcomeStore.save(
            phase: .failed(code: "checker_start_unconfirmed", message: "复查请求待确认，可刷新或重试同一请求。", stage: .bibleChecking),
            chapter: chapter, checkerTarget: "generated_candidate", isPreJobCheckerFailure: true,
            supersededJobID: latestTaskJobID, candidateCheckerRetrySourceJobID: sourceJobID,
            checkerRetryRequestID: requestID
        )
        writingPhase = .checking
        do {
            let status = try await session.api.retryCandidateChecker(
                chapterId: chapter.id, sourceJobId: sourceJobID,
                contentRevision: chapter.contentRevision, requestID: requestID
            )
            guard actionIsCurrent(operationID, chapterID: chapter.id, revision: revision) else { return nil }
            clearPreJobCheckerFailure(chapterID: chapter.id)
            applyJobStatus(status, chapterId: chapter.id)
            if !Self.isTerminalPhase(status.phase) { pollJob(chapterId: chapter.id) }
            return currentChapter
        } catch {
            if await recoverCheckerStartOutcomeIfUnknown(
                error, chapterId: chapter.id, operationID: operationID, revision: revision,
                target: "generated_candidate"
            ) { return currentChapter }
            if await adoptRunningJobIfNeeded(
                error, chapterId: chapter.id, operationID: operationID, revision: revision
            ) { return currentChapter }
            let permanentRetryErrors = ["checker_retry_input_changed", "checker_retry_not_available", "checker_source_not_found", "checker_retry_unavailable"]
            let code = LinoErrorPresenter.code(for: error)
            if actionIsCurrent(operationID, chapterID: chapter.id, revision: revision),
               permanentRetryErrors.contains(code ?? "") {
                candidateCheckerRetrySourceJobID = nil
                checkerRetryRequestID = nil
                failedCandidateCheckerResult = nil
            }
            if actionIsCurrent(operationID, chapterID: chapter.id, revision: revision),
               LinoErrorPresenter.requiresModelSettings(code) {
                checkerTarget = "generated_candidate"
            }
            applyStartFailure(
                error, chapter: chapter, intendedStage: .bibleChecking,
                operationID: operationID, revision: revision,
                noticeLocation: location, action: "重试检查生成稿"
            )
            return nil
        }
    }

    func dismissProductionContextConfirmation() { pendingProductionContext = nil }

    func confirmProductionContextAndContinue(_ pending: PendingProductionContext) async -> Chapter? {
        guard currentChapter?.id == pending.chapterID else {
            pendingProductionContext = nil
            return nil
        }
        pendingProductionContext = nil
        switch pending.action {
        case .write:
            return await generate(acknowledgedContextToken: pending.readiness.contextToken)
        case .check:
            _ = await rerunChecker(acknowledgedContextToken: pending.readiness.contextToken)
            return currentChapter
        case .archiveRetry:
            return await retryArchive(acknowledgedContextToken: pending.readiness.contextToken)
        }
    }

    func confirmProductionContextAndContinue() async -> Chapter? {
        guard let pending = pendingProductionContext else { return nil }
        return await confirmProductionContextAndContinue(pending)
    }

    private enum ProductionReadinessGate {
        case proceed(String?)
        case confirmationRequired
    }

    private func productionReadiness(
        for chapter: Chapter,
        action: ProductionContextAction,
        acknowledgedContextToken: String?,
        continuationIsCurrent: @MainActor () -> Bool = { true }
    ) async -> ProductionReadinessGate {
        if let acknowledgedContextToken { return .proceed(acknowledgedContextToken) }
        let operationID = actionOperationID
        let revision = localEditRevision
        do {
            let readiness = try await session.api.productionReadiness(chapterId: chapter.id)
            guard !Task.isCancelled, continuationIsCurrent(),
                  currentChapter?.id == chapter.id, actionOperationID == operationID,
                  localEditRevision == revision else { return .confirmationRequired }
            guard !readiness.limitations.isEmpty else { return .proceed(nil) }
            pendingProductionContext = PendingProductionContext(
                action: action, chapterID: chapter.id, readiness: readiness
            )
            return .confirmationRequired
        } catch {
            // A pre-v2.2 Backend cannot safely stand in for this new gate.
            // Surface its capability failure and leave the requested action
            // untouched; never swap it for a different request.
            session.notices.publish(error)
            return .confirmationRequired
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

    /// Keeps legacy editor surfaces and persisted task recovery in step with
    /// the current visible Checker result. The detailed V2 card reads
    /// `visibleIdentityIssues`; this name list remains only as a safe
    /// compatibility fallback for backends that predate identity rows.
    private func updatePendingIdentityNames(
        from result: CheckerResult?,
        additionalNames: [String] = []
    ) {
        let resultNames = result?.identityIssues.map(\.name) ?? []
        pendingExemptionNames = Array(Set(resultNames + additionalNames)
            .filter { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty })
            .sorted()
    }

    /// Saves an explicit identity decision. It never restarts Writer or
    /// Checker: after the author selects a character or marks a word as an
    /// exemption, the next action remains their deliberate choice.
    func saveNameClarification(
        selectedCharacterIDs: [String] = [],
        exemptedNames: [String] = []
    ) async -> Chapter? {
        guard var chapter = currentChapter else { return nil }
        let links = Set(chapter.characterLinks.map(\.characterId)).union(selectedCharacterIDs)
        chapter.characterLinks = links.sorted().map(ChapterLink.init(characterId:))
        chapter.exemptedCharacterNames = Array(
            Set(chapter.exemptedCharacterNames).union(exemptedNames)
        ).sorted()
        currentChapter = chapter
        guard let saved = await save() else { return nil }
        pendingExemptionNames = []
        currentValidationReason = nil
        return saved
    }

    /// Compatibility entry point for the older editor surface. It now saves
    /// the explicit exemption only; automatic regeneration was the dead path
    /// that made a name decision look like a different writing action.
    func exemptAndRetry() async -> Chapter? {
        await saveNameClarification(exemptedNames: pendingExemptionNames)
    }

    func reopen() async -> Chapter? {
        guard let chapter = currentChapter else { return nil }
        let operationID = beginAction()
        let revision = localEditRevision
        return await reopen(chapter, operationID: operationID, revision: revision)
    }

    private func reopen(_ chapter: Chapter, operationID: UUID, revision: UInt64) async -> Chapter? {
        do {
            let reopened: Chapter = try await session.api.request("/chapters/\(chapter.id)/reopen", method: "POST", ifMatch: chapter.contentRevision)
            guard actionIsCurrent(operationID, chapterID: chapter.id, revision: revision) else { return reopened }
            currentChapter = reopened
            sync.cache.saveChapter(reopened)
            checkerResult = nil
            failedCandidateCheckerResult = nil
            checkerAppliesToVisibleDraft = false
            preflightAcceptanceMessage = nil
            cache.saveClean(reopened)
            ChapterTaskOutcomeStore.clear(chapterID: reopened.id)
            writingPhase = .idle
            restoredLocalDraft = false
            saveState = .synced
            return reopened
        } catch {
            session.notices.publish(error)
            return nil
        }
    }

    /// Rewrites the visible chapter: on a finalized chapter this first
    /// reopens it (archives cascade-invalidate server-side, `draftText`
    /// survives), then starts a fresh write job. `generate()` computes
    /// `replace == true` from that surviving text, so the prose is
    /// overwritten in place rather than cleared up front — the old body
    /// stays visible until a new one has passed both deterministic
    /// validation and Checker (hard rule 35).
    ///
    /// This is two network calls; a failure between them is reported
    /// honestly rather than papered over. If `generate()` fails after a
    /// successful reopen, the chapter is left exactly where the two calls put
    /// it — reopened, prose intact, archive already invalidated — with
    /// `writingPhase` carrying the failure. Nothing here rolls the status
    /// back to finalized or swallows the error.
    ///
    /// That middle state is why this returns `ChapterRewriteOutcome` rather
    /// than `Chapter?`: a reopen that landed has already destroyed archives on
    /// the server, and a caller that cannot tell it apart from "nothing
    /// happened" will leave the author looking at a chapter list that still
    /// claims those memories are good.
    func rewrite(continuationIsCurrent: @MainActor () -> Bool = { true }) async -> ChapterRewriteOutcome {
        guard !Task.isCancelled, continuationIsCurrent(),
              let chapter = currentChapter, !writingPhase.isActive else { return .notStarted }
        let context = editorContextID
        let revision = localEditRevision
        let operationID = beginAction()
        var didReopen = false
        if chapter.status == "finalized" {
            // 失败已 publish 通知，直接停：nothing was invalidated.
            guard await reopen(chapter, operationID: operationID, revision: revision) != nil else { return .notStarted }
            didReopen = true
        }
        // A successful reopen is a server fact, not permission to continue in
        // a new visit to the same chapter. Preserve the partial outcome so
        // callers refresh the archive state without saving new-session input.
        guard !Task.isCancelled, continuationIsCurrent(), editorContextID == context,
              actionIsCurrent(operationID, chapterID: chapter.id, revision: revision) else {
            return didReopen ? .reopenedButGenerateFailed : .notStarted
        }
        // generate() 内部 replace 计算为 true，正文被覆盖而非清空
        guard let rewritten = await generate(continuationIsCurrent: continuationIsCurrent) else {
            return didReopen ? .reopenedButGenerateFailed : .notStarted
        }
        return .succeeded(rewritten)
    }

    /// Read-only dry-run of which later chapters a rewrite's reopen would
    /// cascade-stale. A failure here must never block the rewrite itself —
    /// callers fall back to a conservative confirmation message when this
    /// returns `nil`, so no notice is published for it.
    func loadRewriteImpact() async -> RewriteImpactPreview? {
        guard let chapter = currentChapter else { return nil }
        return try? await session.api.rewritePreview(chapterId: chapter.id)
    }

    func cancelWriting() async -> Chapter? {
        guard let chapter = currentChapter else { return nil }
        let operationID = beginAction()
        let revision = localEditRevision
        let cancelledStage = writingPhase.currentStage ?? .drafting
        stopPolling(for: chapter.id)
        currentValidationReason = nil
        failedCandidateCheckerResult = nil
        do {
            let cancelled = try await session.api.cancelWrite(chapterId: chapter.id)
            guard actionIsCurrent(operationID, chapterID: chapter.id, revision: revision) else { return cancelled }
            currentChapter = cancelled
            cache.saveClean(cancelled)
            writingPhase = .cancelled(
                message: "已停止生成，并恢复生成前草稿。",
                stage: cancelledStage
            )
            ChapterTaskOutcomeStore.save(
                phase: writingPhase,
                chapter: cancelled,
                validationReason: currentValidationReason,
                pendingExemptionNames: pendingExemptionNames
            )
            saveState = .synced
            pendingExemptionNames = []
            return cancelled
        } catch {
            session.notices.publish(error)
            if actionIsCurrent(operationID, chapterID: chapter.id, revision: revision) { resumePollingIfNeeded() }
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
                newInputSaved = cache.saveDirty(current, bookTitle: sourceBookTitle)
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
                            replaceDraft: Bool, acknowledgedContextToken: String?) async -> Chapter? {
        guard actionIsCurrent(operationID, chapterID: chapter.id, revision: startingRevision),
              currentChapter?.contentRevision == chapter.contentRevision else { return nil }
        let noticeLocation = noticeLocation(for: chapter)
        ChapterTaskOutcomeStore.clear(chapterID: chapter.id)
        writingPhase = .selectingMemory
        do {
            let status = try await session.api.startWrite(
                chapterId: chapter.id, replaceDraft: replaceDraft,
                contentRevision: chapter.contentRevision,
                acknowledgedContextToken: acknowledgedContextToken
            )
            guard actionIsCurrent(operationID, chapterID: chapter.id, revision: startingRevision) else { return nil }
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
            if chapter.archive?.status == "pending" || chapter.archive?.status == "extracting" {
                if pollingChapterId != chapter.id {
                    writingPhase = .extracting
                    pollJob(chapterId: chapter.id)
                }
            } else if pollingChapterId != chapter.id {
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
        guard currentChapter?.id == chapterId else { return }
        // A pre-JobRun failure/unconfirmed response belongs to a newer user
        // action than an already terminal Checker record. This guard is
        // shared by foreground refresh, cold-load reconciliation, and a poll
        // that was already in flight when the newer action failed.
        guard !shouldDeferCheckerStatus(status) else { return }
        // A poll only guards edits made during that one GET. Edits between
        // polls still diverge from the job input and must survive its terminal
        // response, including the local recovery copy and its base revision.
        if Self.isTerminalPhase(status.phase), hasLocalInputDivergence {
            discardObsoleteTaskOutcome(chapterID: chapterId)
            if let remote = status.chapter {
                setCurrentChapterStatus(remote.status, chapterId: chapterId)
            } else if currentChapter?.status == "writing" {
                setCurrentChapterStatus("draft_ready", chapterId: chapterId)
            }
            _ = persistLocalDraftIfNeeded()
            session.notices.publish("任务已结束；你在此期间的修改已保留，未用任务结果覆盖。请保存后重新复查。")
            return
        }
        jobObservationID = nil
        checkerRetryRequestID = nil
        if let jobID = status.jobId { latestTaskJobID = jobID }
        if status.kind == "check", Self.isActiveJobPhase(status.phase) {
            clearPreJobCheckerFailure(chapterID: chapterId)
        }
        pollingConnectionInterrupted = false
        taskMonitoringMessage = nil
        if let context = status.memoryContext { memoryContext = context }
        switch status.phase {
        case "selecting_memory":
            failedCandidateCheckerResult = nil
            checkerAppliesToVisibleDraft = false
            writingPhase = .selectingMemory
            setCurrentChapterStatus("writing", chapterId: chapterId)
        case "writing":
            if let attempt = status.attempt {
                writingPhase = .writingAttempt(min(max(attempt, 1), 2))
                if let reason = Self.validationReason(from: status.violations) {
                    currentValidationReason = reason
                }
            } else {
                writingPhase = .writing
            }
            setCurrentChapterStatus("writing", chapterId: chapterId)
        case "validating":
            writingPhase = .validating
            setCurrentChapterStatus("writing", chapterId: chapterId)
            if let reason = Self.validationReason(from: status.violations) {
                currentValidationReason = reason
            }
        case "checking":
            checkerAppliesToVisibleDraft = false
            checkerTarget = status.checkerTarget
            writingPhase = .checking
            // A manual check can target accepted prose. It observes the
            // existing chapter and must never reopen it as Writer work.
            if status.kind != "check" {
                setCurrentChapterStatus("writing", chapterId: chapterId)
            }
        case "revising":
            writingPhase = .legacyRevising
            setCurrentChapterStatus("writing", chapterId: chapterId)
        case "extracting":
            failedCandidateCheckerResult = nil
            writingPhase = .extracting
            setCurrentChapterStatus("finalized", chapterId: chapterId)
        case "done":
            let preservesIndependentExtractorFailure = status.kind == "check"
                && status.checkerTarget == "visible_draft"
                && currentChapter?.status == "finalized"
                && writingPhase.isFailed
                && writingPhase.currentStage == .extraction
            memoryContext = status.memoryContext ?? memoryContext
            failedCandidateCheckerResult = nil
            candidateCheckerRetrySourceJobID = nil
            let visibleResult: CheckerResult?
            switch status.kind {
            case "write":
                // Writer jobs expose only an explicitly projected visible
                // result. `checker_result` can describe a hidden candidate.
                visibleResult = status.visibleCheckerResult
            case "check":
                // Manual Checker jobs only address the text the author can
                // see, so their legacy `checker_result` remains safe too.
                visibleResult = status.visibleCheckerResult
                    ?? status.checkerResult
            case "extract":
                // Extractor never changes accepted prose. Its explicit
                // visible projection is therefore the current manuscript's
                // Checker result and must survive a cold archive reload.
                // Never consult its redacted `checker_result`: that field
                // can describe a hidden candidate on other job kinds.
                visibleResult = status.visibleCheckerResult
            default:
                visibleResult = nil
            }
            if let visibleResult {
                checkerResult = visibleResult
                checkerAppliesToVisibleDraft = true
                updatePendingIdentityNames(from: visibleResult)
            } else if status.kind == "write" || status.kind == "check" {
                // A current terminal Writer/manual-Checker result with no
                // visible projection must not leave the prior manuscript's
                // pass badge attached to newly loaded prose.
                checkerResult = nil
                checkerAppliesToVisibleDraft = false
                pendingExemptionNames = []
            }
            if status.kind == "check" && status.checkerTarget == "visible_draft" {
                // A successful visible-prose check supersedes an older hidden
                // candidate retry handle; the two objects must never share a
                // recovery action.
                candidateCheckerRetrySourceJobID = nil
            }
            if let chapter = status.chapter {
                currentChapter = chapter
                if let visibleResult {
                    saveCheckedSnapshotIfCurrent(visibleResult, chapter: chapter)
                }
                sync.cache.saveChapter(chapter)
                cache.saveClean(chapter)
                saveState = .synced
            } else {
                Task { [weak self] in
                    await self?.refreshChapter(chapterId)
                }
            }
            ChapterTaskOutcomeStore.clear(chapterID: chapterId)
            checkerTarget = nil
            if !preservesIndependentExtractorFailure {
                writingPhase = .idle
            }
            if visibleResult == nil {
                pendingExemptionNames = []
            }
            currentValidationReason = nil
            taskMonitoringMessage = nil
            if let warning = status.completionWarning {
                session.notices.publish(warning)
            }
        case "failed":
            applyJobFailure(status, chapterId: chapterId, announce: announceFailure)
        case "cancelled":
            failedCandidateCheckerResult = nil
            let cancelledStage = status.kind == "check"
                ? .bibleChecking
                : (writingPhase.currentStage ?? .drafting)
            writingPhase = .cancelled(
                message: "任务已取消，当前草稿已保留。",
                stage: cancelledStage
            )
            currentValidationReason = nil
            pendingExemptionNames = []
            checkerTarget = status.kind == "check" ? status.checkerTarget : nil
            if status.kind == "write" || status.kind == "check" || status.kind == "extract" {
                let visibleResult = status.visibleCheckerResult
                checkerResult = visibleResult
                checkerAppliesToVisibleDraft = visibleResult != nil
                updatePendingIdentityNames(from: visibleResult)
                saveCheckedSnapshotIfCurrent(visibleResult, chapter: currentChapter)
            }
            if let chapter = currentChapter {
                ChapterTaskOutcomeStore.save(
                    phase: writingPhase,
                    chapter: chapter,
                    jobID: status.jobId,
                    checkerTarget: status.kind == "check" ? status.checkerTarget : nil
                )
            }
            Task { [weak self] in
                await self?.refreshChapter(chapterId)
            }
        default:
            break
        }
    }

    private func applyJobFailure(
        _ status: WriteJobStatus,
        chapterId: String,
        announce: Bool
    ) {
        let presented = LinoErrorPresenter.present(jobFailure: status, chapter: currentChapter)
        // Extractor runs only after the server accepted the manuscript. A
        // terminal Extractor failure can arrive before an intermediate
        // `extracting` snapshot, so carry that authoritative fact into the
        // local chapter before persisting its retryable outcome.
        if status.kind == "extract" {
            setCurrentChapterStatus("finalized", chapterId: chapterId)
        }
        if status.kind == "write" {
            checkerTarget = nil
            failedCandidateCheckerResult = status.failedCandidateCheckerResult
            candidateCheckerRetrySourceJobID = status.canRetryChecker
                ? (status.checkerSourceJobId ?? status.jobId)
                : nil
            checkerResult = status.visibleCheckerResult
            checkerAppliesToVisibleDraft = status.visibleCheckerResult != nil
            updatePendingIdentityNames(from: status.visibleCheckerResult)
            saveCheckedSnapshotIfCurrent(status.visibleCheckerResult, chapter: currentChapter)
        } else if status.kind == "check" {
            checkerTarget = status.checkerTarget
            let visibleResult = status.visibleCheckerResult
            failedCandidateCheckerResult = status.failedCandidateCheckerResult
            candidateCheckerRetrySourceJobID = status.canRetryChecker && status.checkerTarget == "generated_candidate"
                ? status.checkerSourceJobId : nil
            checkerResult = visibleResult
            checkerAppliesToVisibleDraft = visibleResult != nil
            updatePendingIdentityNames(from: visibleResult)
            saveCheckedSnapshotIfCurrent(visibleResult, chapter: currentChapter)
        } else if status.kind == "extract" {
            checkerTarget = nil
            // A failed archive leaves accepted prose intact. Restore only
            // the server-projected visible Checker result so its evidence
            // remains current after reopening the chapter.
            let visibleResult = status.visibleCheckerResult
            failedCandidateCheckerResult = nil
            candidateCheckerRetrySourceJobID = nil
            checkerResult = visibleResult
            checkerAppliesToVisibleDraft = visibleResult != nil
            updatePendingIdentityNames(from: visibleResult)
            saveCheckedSnapshotIfCurrent(visibleResult, chapter: currentChapter)
        }
        writingPhase = .failed(
            code: status.errorCode,
            message: presented.message,
            stage: Self.failureStage(from: status)
        )
        if let reason = Self.validationReason(from: status.violations) {
            currentValidationReason = reason
        } else if status.errorCode != "writer_minimum_failed" {
            // A provider failure is not a deterministic validation result; do
            // not leave a previous explanation on screen as though it caused it.
            currentValidationReason = nil
        }
        let violationNames = status.violations?
            .filter { ["unselected_character", "ambiguous_character", "uncertain_character"].contains($0.code) }
            .flatMap { $0.names ?? [] } ?? []
        updatePendingIdentityNames(
            from: ["write", "check", "extract"].contains(status.kind)
                ? status.visibleCheckerResult
                : nil,
            additionalNames: violationNames
        )
        if let chapter = currentChapter {
            ChapterTaskOutcomeStore.save(
                phase: writingPhase,
                chapter: chapter,
                validationReason: currentValidationReason,
                pendingExemptionNames: pendingExemptionNames,
                jobID: status.jobId,
                checkerTarget: status.kind == "check" ? status.checkerTarget : nil
            )
        }
        let location = currentChapter.map { chapter in
            let book = session.currentBook.map { "《\($0.title)》" } ?? ""
            return "\(book)第 \(chapter.index) 章\n"
        } ?? ""
        // Restored terminal outcomes go into history without replaying a
        // toast on every chapter load or window activation.
        let noticeKey = "job-failure:\(chapterId):\(status.jobId ?? presented.message)"
        session.notices.publish(
            location + presented.message, critical: presented.critical, tone: .error,
            deduplicationKey: noticeKey, announce: announce
        )
        Task { [weak self] in
            await self?.refreshChapterAfterFailure(chapterId)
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
        pendingExemptionNames = []
        let code = LinoErrorPresenter.code(for: error)
        let isPreJobCheckerFailure = intendedStage == .bibleChecking
            && LinoErrorPresenter.requiresModelSettings(code)
        if isPreJobCheckerFailure {
            protectsPreJobCheckerFailure = true
            supersededCheckerJobID = latestTaskJobID
            stopPolling(for: chapter.id)
        }
        if let payload = (error as? APIError)?.validationPayload,
           payload.code == "unselected_characters_in_bible" {
            pendingExemptionNames = payload.names
            writingPhase = .failed(code: payload.code, message: presented.message, stage: intendedStage)
        } else {
            writingPhase = .failed(code: code, message: presented.message, stage: intendedStage)
        }
        if let chapter = currentChapter {
            ChapterTaskOutcomeStore.save(
                phase: writingPhase,
                chapter: chapter,
                validationReason: currentValidationReason,
                pendingExemptionNames: pendingExemptionNames,
                checkerTarget: intendedStage == .bibleChecking ? checkerTarget : nil,
                isPreJobCheckerFailure: isPreJobCheckerFailure,
                supersededJobID: isPreJobCheckerFailure ? supersededCheckerJobID : nil,
                candidateCheckerRetrySourceJobID: isPreJobCheckerFailure
                    ? candidateCheckerRetrySourceJobID : nil,
                checkerRetryRequestID: isPreJobCheckerFailure ? checkerRetryRequestID : nil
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
                writingPhase = (remote.archive?.status == "pending" || remote.archive?.status == "extracting")
                    ? .extracting : .idle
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
              ["write_running", "archive_running"].contains(code) else { return false }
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
        revision: UInt64,
        target: String = "visible_draft"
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
                && status.checkerTarget == target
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
               status.checkerTarget == target, status.outcomeCurrent == true,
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
        checkerTarget = target
        if target != "generated_candidate" { candidateCheckerRetrySourceJobID = nil }
        if target == "generated_candidate" {
            taskMonitoringMessage = "复查是否已启动暂未确认；可刷新状态或重试同一请求，不会重复检查。"
        }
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
                supersededJobID: supersededCheckerJobID,
                candidateCheckerRetrySourceJobID: candidateCheckerRetrySourceJobID,
                checkerRetryRequestID: checkerRetryRequestID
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
        case "selecting_memory", "writing", "validating", "checking", "revising", "extracting": return true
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
              status.kind == "check" || (checkerTarget == "generated_candidate" && status.kind == "write"),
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
        currentValidationReason = nil
        pendingExemptionNames = []
        failedCandidateCheckerResult = nil
        candidateCheckerRetrySourceJobID = nil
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

    private func refreshChapterAfterFailure(_ chapterId: String) async {
        await refreshChapter(chapterId)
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
        let changedCheckerInput: Bool
        if let current = currentChapter, current.id == remote.id {
            changedCheckerInput = current.draftText != remote.draftText
                || current.title != remote.title
                || current.userPrompt != remote.userPrompt
                || current.characterLinks.map(\.characterId).sorted() != remote.characterLinks.map(\.characterId).sorted()
                || current.exemptedCharacterNames.sorted() != remote.exemptedCharacterNames.sorted()
        } else {
            changedCheckerInput = false
        }
        currentChapter = remote
        sync.cache.saveChapter(remote)
        cache.saveClean(remote)
        saveState = .synced
        guard changedCheckerInput else { return }
        checkerResult = nil
        checkerAppliesToVisibleDraft = false
        failedCandidateCheckerResult = nil
        candidateCheckerRetrySourceJobID = nil
        checkerTarget = nil
        preflightAcceptanceMessage = nil
        clearPreJobCheckerFailure(chapterID: remote.id)
    }

    private func clearTaskOutcome(chapterID: String) {
        checkerRetryRequestID = nil
        jobObservationID = nil
        let hadPersistedOutcome: Bool
        switch writingPhase {
        case .failed, .cancelled:
            hadPersistedOutcome = true
        default:
            hadPersistedOutcome = failedCandidateCheckerResult != nil
                || currentValidationReason != nil
                || !pendingExemptionNames.isEmpty
        }
        if hadPersistedOutcome {
            ChapterTaskOutcomeStore.clear(chapterID: chapterID)
        }
        clearPreJobCheckerFailure(chapterID: chapterID)
        failedCandidateCheckerResult = nil
        switch writingPhase {
        case .failed, .cancelled:
            writingPhase = .idle
            currentValidationReason = nil
            pendingExemptionNames = []
        default:
            break
        }
    }
}

struct ChapterPatchPayload: Encodable, Sendable {
    var title: String
    var user_prompt: String
    var author_note: String
    var draft_text: String
    var headline: String
    var long_summary: String
    var state_changes: [JSONValue]
    var unresolved_items: [JSONValue]
    var atomic_memories: [JSONValue]
    var character_links: [ChapterLink]
    var exempted_character_names: [String]

    init(_ chapter: Chapter) {
        title = chapter.title
        user_prompt = chapter.userPrompt
        author_note = chapter.authorNote
        draft_text = chapter.draftText
        headline = chapter.headline
        long_summary = chapter.longSummary
        state_changes = chapter.stateChanges
        unresolved_items = chapter.unresolvedItems
        atomic_memories = chapter.atomicMemories
        character_links = chapter.characterLinks
        exempted_character_names = chapter.exemptedCharacterNames
    }
}

private struct ChapterImportPayload: Encodable, Sendable {
    let draft_text: String
}
