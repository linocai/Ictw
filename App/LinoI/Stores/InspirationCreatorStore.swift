import Foundation
import SwiftUI

@MainActor
final class InspirationCreatorStore: ObservableObject {
    @Published private(set) var activeChapterID: String?
    @Published private(set) var snapshot: InspirationSnapshot?
    @Published private(set) var cards: [InspirationCard] = []
    @Published private(set) var isLoading = false
    @Published private(set) var errorMessage: String?
    @Published private(set) var adoptedCardIDs: Set<String> = []
    @Published var pacingBoundary = ""

    private let session: AppSession
    private var requestTask: Task<Void, Never>?
    private var requestToken = UUID()
    private var undo: InspirationUndo?

    init(session: AppSession) {
        self.session = session
    }

    func generate(for chapter: Chapter) {
        clearIfChapterChanged(to: chapter.id)
        requestTask?.cancel()
        let normalizedBoundary = InspirationDraftPolicy.normalizedPacingBoundary(pacingBoundary)
        pacingBoundary = normalizedBoundary
        let frozen = InspirationSnapshot(chapter, pacingBoundary: normalizedBoundary)
        let token = UUID()
        let noticeLocation = session.currentBook.map { "《\($0.title)》第 \(chapter.index) 章\n" } ?? ""
        requestToken = token
        snapshot = frozen
        cards = []
        adoptedCardIDs = []
        errorMessage = nil
        isLoading = true
        let payload = InspirationRequestPayload(
            title: frozen.title,
            bible: frozen.bible,
            selectedCharacterIds: frozen.selectedCharacterIDs,
            pacingBoundary: frozen.pacingBoundary
        )
        requestTask = Task { [weak self] in
            guard let self else { return }
            do {
                let response: InspirationResponse = try await session.api.request(
                    "/chapters/\(frozen.chapterID)/inspirations",
                    method: "POST",
                    body: payload,
                    timeout: APIClient.inspirationRequestTimeout
                )
                guard !Task.isCancelled, requestToken == token, activeChapterID == frozen.chapterID else { return }
                cards = response.cards
                isLoading = false
            } catch {
                // Moving to another chapter only clears that chapter's local
                // panel. It must not silence a real failure from the request
                // the author already started; only explicit stop/cancellation
                // suppresses this completion notice.
                guard !Task.isCancelled else { return }
                let message = InspirationErrorCopy.message(for: error)
                let presented = LinoErrorPresenter.present(error: error)
                session.notices.publish(
                    noticeLocation + "灵感生成未完成：\(message)",
                    critical: presented.critical,
                    tone: .error,
                    deduplicationKey: "inspiration:\(frozen.chapterID):\(token.uuidString)"
                )
                guard requestToken == token, activeChapterID == frozen.chapterID else { return }
                errorMessage = message
                isLoading = false
            }
        }
    }

    func stop() {
        requestToken = UUID()
        requestTask?.cancel()
        requestTask = nil
        isLoading = false
        cards = []
        errorMessage = nil
        snapshot = nil
        adoptedCardIDs = []
    }

    func clearIfChapterChanged(to chapterID: String?) {
        guard activeChapterID != chapterID else { return }
        // Navigation does not cancel an author-initiated request. Its result
        // may no longer belong in this panel, but a failure must still reach
        // the global notice history with the frozen chapter location.
        requestToken = UUID()
        activeChapterID = chapterID
        snapshot = nil
        cards = []
        isLoading = false
        errorMessage = nil
        adoptedCardIDs = []
        undo = nil
        pacingBoundary = ""
    }

    func isStale(comparedTo chapter: Chapter?) -> Bool {
        InspirationDraftPolicy.isStale(
            snapshot: snapshot,
            current: chapter,
            pacingBoundary: pacingBoundary
        )
    }

    func recordAdoption(card: InspirationCard, chapterID: String, before: String, after: String) {
        undo = InspirationUndo(chapterID: chapterID, before: before, after: after)
        adoptedCardIDs.insert(card.id)
    }

    func canUndo(chapterID: String, currentBible: String) -> Bool {
        undo?.canApply(chapterID: chapterID, currentBible: currentBible) == true
    }

    func consumeUndo(chapterID: String, currentBible: String) -> String? {
        guard let undo, undo.canApply(chapterID: chapterID, currentBible: currentBible) else { return nil }
        self.undo = nil
        adoptedCardIDs.removeAll()
        return undo.before
    }
}
