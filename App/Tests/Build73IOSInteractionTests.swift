import Foundation
import Combine

extension String { var v2IOSTrimmed: String { trimmingCharacters(in: .whitespacesAndNewlines) } }
@MainActor final class ClientSyncStore { var networkActionsAvailable = true }
@MainActor final class AppSession {
    struct Book { var id = "book-a" }
    var currentBook: Book? = Book()
    var bookContextID = UUID()
}
@MainActor final class WorkspaceStore {
    struct Route { var id: String }
    var chapterPath = [Route(id: "chapter-a")]
    var chapterNavigationID = UUID()
    var refreshed: [String] = []
    func upsert(_ chapter: Chapter) {}
    func refreshChapters(bookId: String) async { refreshed.append(bookId) }
}
@MainActor final class ChapterEditorStore {
    let sync = ClientSyncStore()
    var currentChapter: Chapter? = try! makeChapter()
    var editingSessionID = UUID()
    var writingPhase: ChapterWritingPhase = .idle
    var isSaving = false
    var checkerRefreshing = false
    var rewriteRequests = 0
    var reopenRequests = 0
    var saveRequests = 0
    private var operation: CheckedContinuation<Void, Never>?
    func generate(continuationIsCurrent: @MainActor () -> Bool) async -> Chapter? {
        rewriteRequests += 1
        await withCheckedContinuation { operation = $0 }
        return continuationIsCurrent() ? currentChapter : nil
    }
    func reopen() async -> Chapter? { reopenRequests += 1; return currentChapter }
    func save() async {
        saveRequests += 1; isSaving = true
        await withCheckedContinuation { operation = $0 }
        isSaving = false
    }
    func finishOperation() { let held = operation; operation = nil; held?.resume() }
}

// The runner inserts the shipping coordinator verbatim. Stub transports hold
// its actual async callbacks while navigation and editor ownership change.
// BUILD73:COORDINATOR

func makeChapter() throws -> Chapter {
    let object: [String: Any] = ["id": "chapter-a", "book_id": "book-a", "index": 1, "title": "Title",
        "user_prompt": "Intent", "draft_text": "Author draft", "summary": "", "source": "manual",
        "updated_at": "2026-10-01T00:00:00Z", "status": "draft_ready", "character_links": []]
    return try JSONDecoder().decode(Chapter.self, from: JSONSerialization.data(withJSONObject: object))
}
@main struct Build73IOSInteractionTests {
    @MainActor static func main() async throws {
        var checks = 0
        func expect(_ result: @autoclosure () -> Bool, _ reason: String) throws {
            checks += 1
            if !result() { throw Failure(reason: reason) }
        }
        func settle() async { for _ in 0..<25 { await Task.yield() } }
        let session = AppSession(), workspace = WorkspaceStore(), editor = ChapterEditorStore()
        let actions = V2IOSChapterActionCoordinator()
        func start(_ reopen: Bool = false) {
            actions.requestConfirmation(reopen: reopen, chapter: editor.currentChapter!, editor: editor, session: session, workspace: workspace)
        }
        func confirm(_ reopen: Bool = false) {
            actions.confirm(reopen: reopen, editor: editor, session: session, workspace: workspace)
        }
        start()
        try expect(actions.showingRewrite && editor.rewriteRequests == 0, "Confirmation must precede generation")
        confirm(); confirm(); await settle()
        try expect(editor.rewriteRequests == 1 && actions.running, "Rapid confirmation must issue one generation")
        editor.finishOperation(); await settle()
        editor.currentChapter?.status = "finalized"
        start()
        try expect(!actions.busy, "Finalized work must first reopen")
        start(true); confirm(true); await settle()
        try expect(editor.reopenRequests == 1, "Reopen must reach the store")
        editor.currentChapter?.status = "draft_ready"
        for change in 0..<8 {
            start()
            switch change {
            case 0: session.bookContextID = UUID()
            case 1: editor.editingSessionID = UUID()
            case 2: workspace.chapterNavigationID = UUID()
            case 3: editor.currentChapter?.userPrompt += "修改"
            case 4: editor.currentChapter?.draftText += "删改"
            case 5: editor.writingPhase = .accepting
            case 6: editor.sync.networkActionsAvailable = false
            default: actions.invalidate()
            }
            confirm(); await settle()
            try expect(!actions.busy && editor.rewriteRequests == 1, "Stale confirmation must not overwrite new work")
            editor.sync.networkActionsAvailable = true
            editor.writingPhase = .idle
        }
        start(); confirm(); workspace.chapterNavigationID = UUID(); await settle()
        try expect(editor.rewriteRequests == 1, "Navigation before dispatch cancels old actions")
        let beforeSave = editor.saveRequests
        actions.run(editor: editor) { await editor.save() }
        actions.run(editor: editor) { await editor.save() }
        await settle()
        try expect(editor.saveRequests == beforeSave + 1 && actions.running, "Explicit save double taps must issue one actual callback")
        start(); await settle()
        try expect(!actions.showingRewrite, "An active save cannot offer regeneration")
        editor.finishOperation(); await settle()
        actions.run(editor: editor) { await editor.save() }
        editor.editingSessionID = UUID(); await settle()
        try expect(editor.saveRequests == beforeSave + 1 && !actions.busy, "Navigation before dispatch must cancel the queued old action")

        let phases: [ChapterWritingPhase] = [.idle, .accepting, .writing, .failed(code: nil, message: "unknown", stage: nil),
            .failed(code: "checker_unavailable", message: "failed", stage: .bibleChecking)]
        for (index, phase) in phases.enumerated() {
            try expect(V2IOSChapterInteractionPolicy.blocksChapterMutation(phase: phase, saving: false, checking: false) == [false,true,true,true,false][index],
                "Only confirmed idle/failure states may save or rewrite")
        }
        try expect(V2IOSChapterInteractionPolicy.blocksChapterMutation(phase: .idle, saving: true, checking: false), "Saving must block model/accept actions")
        try expect(V2IOSChapterInteractionPolicy.blocksChapterMutation(phase: .idle, saving: false, checking: true), "Checking must block competing save/rewrite")
        for primary in [V2DeskPrimaryAction.generate, .retryGeneration, .rerunChecker, .openReaderBackground, .accept] {
            try expect(V2IOSChapterInteractionPolicy.mergesPrimaryIntoRewrite(primary, hasDraft: true) == (primary == .generate || primary == .retryGeneration),
                "Only generation with visible prose may merge into rewrite")
            try expect(!V2IOSChapterInteractionPolicy.mergesPrimaryIntoRewrite(primary, hasDraft: false), "An empty chapter must keep its original primary action")
        }
        for state in [ChapterSaveState.unsaved, .localDraft, .restoredLocalDraft, .remoteSaveFailed(message: "failed", localDraftPreserved: false)] {
            try expect(V2IOSChapterInteractionPolicy.saveTitle(state: state, online: true) == "保存", "Unsynced inputs need explicit online saving")
            try expect(V2IOSChapterInteractionPolicy.saveTitle(state: state, online: false) == "保存到本机", "Offline saving must be clearly local")
        }
        for state in [ChapterSaveState.synced, .savingLocally, .savingRemotely] {
            try expect(V2IOSChapterInteractionPolicy.saveTitle(state: state, online: true) == nil, "Synced/saving states cannot invite duplicate saving")
        }
        func snapshot(_ phase: ChapterWritingPhase, interrupted: Bool = false, target: String? = nil) -> V2DeskSnapshot {
            V2DeskPresentation.make(V2DeskEditorSource(chapter: editor.currentChapter, writingPhase: phase,
                checkerResult: nil, checkerAppliesToVisibleDraft: false, checkerRefreshing: false,
                staleCheckedSnapshot: nil, saveState: .synced, connectionInterrupted: interrupted,
                checkerTarget: target, isLastChapterInBook: true))
        }
        let unknownAccept = snapshot(.accepting, interrupted: true)
        try expect(unknownAccept.primaryAction == .none && unknownAccept.taskBanner?.action == .refreshTaskStatus,
            "Unknown acceptance must retain read-only refresh, never reopen or duplicate accept")
        try expect(snapshot(.writing).primaryAction == .cancelGeneration, "Writing must retain cancellation")
        try expect(snapshot(.failed(code: "checker_unavailable", message: "failed", stage: .bibleChecking), target: "visible_draft").primaryAction == .rerunChecker,
            "Visible checker failure must keep rechecking current prose as primary")
        try expect(snapshot(.failed(code: "reader_background_required", message: "failed", stage: .bibleChecking), target: "visible_draft").primaryAction == .openReaderBackground,
            "Missing Reader context must lead to the background view")
        print("Build73 actual iOS coordinator and policies: \(checks) checks passed")
    }
    struct Failure: Error { let reason: String }
}
