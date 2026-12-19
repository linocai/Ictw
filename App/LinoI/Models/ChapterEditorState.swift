import Foundation

enum ChapterRecoveryAction: Equatable, Sendable {
    case retryGeneration
    case retryExtraction

    var title: String {
        switch self {
        case .retryGeneration: return "重新生成"
        case .retryExtraction: return "重新提取"
        }
    }
}

/// Honest save states: "saved locally" is deliberately different from
/// "synced to the server". A failed remote save can therefore reassure the
/// user that the recoverable local copy still exists without claiming the
/// server accepted it.
enum ChapterSaveState: Equatable, Sendable {
    case synced
    case unsaved
    case savingLocally
    case localDraft
    case localSaveFailed(message: String)
    case restoredLocalDraft
    case savingRemotely
    case remoteSaveFailed(message: String, localDraftPreserved: Bool)

    var label: String {
        switch self {
        case .synced: return "已与服务器同步"
        case .unsaved: return "更改尚未保存"
        case .savingLocally: return "正在保存到本机"
        case .localDraft: return "已保存到本机，尚未同步"
        case .localSaveFailed: return "本机草稿保存失败"
        case .restoredLocalDraft: return "已恢复本机草稿，尚未同步"
        case .savingRemotely: return "正在保存到服务器"
        case .remoteSaveFailed(_, let localDraftPreserved):
            return localDraftPreserved
                ? "服务器保存失败，本机草稿仍在"
                : "服务器与本机草稿保存均失败"
        }
    }

    var failureMessage: String? {
        switch self {
        case .localSaveFailed(let message):
            return message
        case .remoteSaveFailed(let message, _):
            return message
        default:
            return nil
        }
    }

    var needsRetry: Bool {
        failureMessage != nil
    }
}

/// Text changes stay in memory so SwiftUI/IME composition never competes with
/// synchronous JSON encoding and atomic disk writes. Only transition points
/// flush an unsaved snapshot to the local recovery cache.
enum ChapterLocalDraftPersistencePolicy {
    static func needsPersistence(_ state: ChapterSaveState) -> Bool {
        switch state {
        case .unsaved, .localSaveFailed:
            return true
        case .remoteSaveFailed(_, let localDraftPreserved):
            return !localDraftPreserved
        case .synced, .savingLocally, .localDraft, .restoredLocalDraft, .savingRemotely:
            return false
        }
    }
}

/// Async UI results belong to a single visit, even when the author leaves
/// and comes back to the same chapter before the request completes.
struct ChapterInteractionContext: Equatable, Sendable, Identifiable {
    var id: UUID { navigationID }
    let bookID: String
    let bookContextID: UUID
    let chapterID: String
    let navigationID: UUID
    let editorContextID: UUID

    func owns(bookID: String?, bookContextID: UUID, chapterID: String?,
              navigationID: UUID, editorContextID: UUID) -> Bool {
        self.bookID == bookID && self.bookContextID == bookContextID
            && self.chapterID == chapterID && self.navigationID == navigationID
            && self.editorContextID == editorContextID
    }

    func addingCharacter(_ character: Character, to chapter: Chapter) -> [ChapterLink]? {
        guard chapter.id == chapterID, chapter.bookId == bookID,
              character.bookId == bookID, ChapterEditingPolicy.canEdit(chapter) else { return nil }
        let link = ChapterLink(characterId: character.id)
        return chapter.characterLinks.contains(link) ? chapter.characterLinks : chapter.characterLinks + [link]
    }
}

/// The single presentation snapshot consumed by both frontends. It is a pure
/// derivation of server-backed chapter/job state plus the explicit local
/// cache/connection state, which makes contradictory UI states testable.
struct ChapterEditorPresentationState: Equatable, Sendable {
    var steps: [ChapterGenerationStep]
    var headline: String?
    var validationReason: String?
    var failureCode: String?
    var recoveryAction: ChapterRecoveryAction?
    var saveState: ChapterSaveState
    var connectionInterrupted: Bool

    static func make(
        phase: ChapterWritingPhase,
        chapterStatus: String?,
        checkerVerdict: String?,
        validationReason: String?,
        saveState: ChapterSaveState,
        connectionInterrupted: Bool
    ) -> ChapterEditorPresentationState {
        var states = Dictionary(
            uniqueKeysWithValues: ChapterGenerationStage.displayedCases.map { ($0, ChapterGenerationStepState.pending) }
        )

        func complete(before stage: ChapterGenerationStage) {
            for candidate in ChapterGenerationStage.displayedCases where candidate.rawValue < stage.rawValue {
                states[candidate] = .completed
            }
        }

        var failureCode: String?
        switch phase {
        case .selectingMemory:
            states[.memorySelection] = .active
        case .writing, .writingAttempt:
            complete(before: .drafting)
            states[.drafting] = .active
        case .validating:
            complete(before: .deterministicValidation)
            states[.deterministicValidation] = .active
        case .checking, .legacyRevising:
            complete(before: .bibleChecking)
            states[.bibleChecking] = .active
        case .extracting:
            complete(before: .extraction)
            states[.extraction] = .active
        case .accepting:
            complete(before: .acceptance)
            states[.acceptance] = .active
        case .failed(let code, _, let stage):
            if let stage {
                complete(before: stage)
                states[stage] = .failed
            }
            failureCode = code
        case .cancelled(_, let stage):
            if let stage {
                complete(before: stage)
                states[stage] = .cancelled
            }
        case .idle:
            switch chapterStatus {
            case "finalized":
                for stage in ChapterGenerationStage.displayedCases {
                    states[stage] = .completed
                }
            case "draft_ready":
                states[.memorySelection] = .completed
                states[.drafting] = .completed
                states[.deterministicValidation] = .completed
                switch checkerVerdict {
                case "passed":
                    states[.bibleChecking] = .completed
                case "suspect", "violation":
                    states[.bibleChecking] = .failed
                default:
                    states[.bibleChecking] = .pending
                }
            case "extracting":
                complete(before: .extraction)
                states[.extraction] = .active
            case "writing":
                complete(before: .drafting)
                states[.drafting] = .active
            default:
                break
            }
        }

        let recoveryAction: ChapterRecoveryAction?
        if case .failed(_, _, let stage) = phase {
            let requiresUserChange: Set<String> = [
                "unauthorized",
                "not_configured",
                "bad_url",
                "bible_empty",
                "chapter_finalized",
                "unselected_characters_in_bible",
                "ambiguous_character_name",
                "llm_content_blocked",
                "writer_minimum_failed",
            ]
            if stage == .acceptance || (failureCode.map(requiresUserChange.contains) ?? false) {
                recoveryAction = nil
            } else {
                recoveryAction = stage == .extraction ? .retryExtraction : .retryGeneration
            }
        } else {
            recoveryAction = nil
        }

        return ChapterEditorPresentationState(
            steps: ChapterGenerationStage.displayedCases.map {
                ChapterGenerationStep(stage: $0, state: states[$0] ?? .pending)
            },
            headline: phase.label,
            validationReason: validationReason,
            failureCode: failureCode,
            recoveryAction: recoveryAction,
            saveState: saveState,
            connectionInterrupted: connectionInterrupted
        )
    }
}

/// A server refresh may replace editor state only if no local input changed
/// while the request was in flight. This keeps a late failure reconciliation
/// from undoing a newly selected character or edited Bible/body.
enum ChapterRefreshReconciler {
    static func shouldReplaceLocal(
        startingRevision: UInt64,
        currentRevision: UInt64,
        hasLocalInputDivergence: Bool
    ) -> Bool {
        startingRevision == currentRevision && !hasLocalInputDivergence
    }
}

enum VisibleDraftActionPolicy {
    static func canAccept(
        hasDraft: Bool,
        phase: ChapterWritingPhase,
        checkerApplies: Bool,
        checkerPassed: Bool
    ) -> Bool {
        guard hasDraft, !phase.isActive else { return false }
        if phase.isFailed, phase.currentStage == .extraction {
            return true
        }
        return checkerApplies && checkerPassed
    }

    static func canCheck(hasDraft: Bool, phase: ChapterWritingPhase) -> Bool {
        hasDraft && !phase.isActive
    }
}

enum CheckerOverrideActionPolicy {
    static func shouldOffer(
        hasDraft: Bool,
        phase: ChapterWritingPhase,
        checkerAllowsAcceptance: Bool
    ) -> Bool {
        guard hasDraft, !phase.isActive, !checkerAllowsAcceptance else { return false }
        return !(phase.isFailed && phase.currentStage == .extraction)
    }
}
