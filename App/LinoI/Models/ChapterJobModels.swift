import Foundation

struct ReaderBackground: Decodable, Equatable, Sendable {
    var text: String?
    var stale: Bool
}

struct Violation: Codable, Hashable, Sendable {
    var code: String
    var message: String
    var names: [String]?
    var currentChars: Int?

    enum CodingKeys: String, CodingKey {
        case code, message, names
        case currentChars = "current_chars"
    }
}

/// Safe context attached to a terminal job, including upstream status.
struct JobErrorContext: Codable, Hashable, Sendable {
    var agentRole: String?
    var modelName: String?
    var upstreamReason: String?
    var finishReason: String?
    var blockReason: String?
    var httpStatus: Int?
    /// The safe server phase that was active when a service restart
    /// interrupted a job. It is optional for rolling compatibility with old
    /// servers, and intentionally takes precedence over the broad agent role
    /// when the UI tells the author where the interruption happened.
    var interruptedPhase: String? = nil
    var reasonCode: String? = nil
    var failureStage: String? = nil
    var manuscriptState: String? = nil
    var requestID: String? = nil

    enum CodingKeys: String, CodingKey {
        case agentRole = "agent_role"
        case modelName = "model_name"
        case upstreamReason = "upstream_reason"
        case finishReason = "finish_reason"
        case blockReason = "block_reason"
        case httpStatus = "http_status"
        case interruptedPhase = "interrupted_phase"
        case reasonCode = "reason_code"
        case failureStage = "failure_stage"
        case manuscriptState = "manuscript_state"
        case requestID = "request_id"
    }
}

/// Snapshot for the current write, review, or background task.
struct WriteJobStatus: Decodable, Sendable {
    var chapterId: String
    var jobId: String?
    var outcomeCurrent: Bool?
    var kind: String
    var phase: String
    var attempt: Int?
    var errorCode: String?
    var errorMessage: String? = nil
    var errorContext: JobErrorContext? = nil
    var violations: [Violation]?
    var chapter: Chapter?
    var visibleCheckerResult: CheckerResult? = nil
    private var legacyRejectedReview: RejectedReview?
    /// Where the check attached, at the server's discretion.
    var checkerTarget: String? = nil

    private struct RejectedReview: Decodable, Sendable {
        struct Issue: Decodable, Sendable { let reason: String }
        var issues: [Issue]?
    }

    enum CodingKeys: String, CodingKey {
        case chapterId = "chapter_id"
        case jobId = "job_id"
        case outcomeCurrent = "outcome_current"
        case kind, phase, attempt
        case errorCode = "error_code"
        case errorMessage = "error_message"
        case errorContext = "error_context"
        case violations, chapter
        case legacyRejectedReview = "checker_result"
        case visibleCheckerResult = "visible_checker_result"
        case checkerTarget = "checker_target"
    }

    init(
        chapterId: String, jobId: String? = nil, outcomeCurrent: Bool? = nil,
        kind: String, phase: String, attempt: Int? = nil, errorCode: String? = nil,
        errorMessage: String? = nil, errorContext: JobErrorContext? = nil, violations: [Violation]? = nil,
        chapter: Chapter? = nil, visibleCheckerResult: CheckerResult? = nil, checkerTarget: String? = nil
    ) {
        self.chapterId = chapterId; self.jobId = jobId; self.outcomeCurrent = outcomeCurrent
        self.kind = kind; self.phase = phase; self.attempt = attempt; self.errorCode = errorCode
        self.errorMessage = errorMessage; self.errorContext = errorContext; self.violations = violations
        self.chapter = chapter; self.visibleCheckerResult = visibleCheckerResult; self.checkerTarget = checkerTarget
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        chapterId = try c.decode(String.self, forKey: .chapterId)
        jobId = try c.decodeIfPresent(String.self, forKey: .jobId)
        outcomeCurrent = try c.decodeIfPresent(Bool.self, forKey: .outcomeCurrent)
        kind = try c.decodeIfPresent(String.self, forKey: .kind) ?? "write"
        phase = try c.decodeIfPresent(String.self, forKey: .phase) ?? "idle"
        attempt = try c.decodeIfPresent(Int.self, forKey: .attempt)
        errorCode = try c.decodeIfPresent(String.self, forKey: .errorCode)
        errorMessage = try c.decodeIfPresent(String.self, forKey: .errorMessage)
        errorContext = try c.decodeIfPresent(JobErrorContext.self, forKey: .errorContext)
        violations = try c.decodeIfPresent([Violation].self, forKey: .violations)
        chapter = try c.decodeIfPresent(Chapter.self, forKey: .chapter)
        visibleCheckerResult = try c.decodeIfPresent(CheckerResult.self, forKey: .visibleCheckerResult)
        checkerTarget = try c.decodeIfPresent(String.self, forKey: .checkerTarget)
        if errorCode == "checker_rejected" {
            legacyRejectedReview = try? c.decodeIfPresent(RejectedReview.self, forKey: .legacyRejectedReview)
        }
    }

    /// Build81 sent only safe reasons for a rejected candidate. Use those
    /// reasons without decoding any candidate text or evidence into a review.
    var specificFailureReason: String? {
        guard errorCode == "checker_rejected" else { return nil }
        let reasons = legacyRejectedReview?.issues?
            .map { $0.reason.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty } ?? []
        let uniqueReasons = reasons.reduce(into: [String]()) { result, reason in
            if !result.contains(reason) { result.append(reason) }
        }
        if !uniqueReasons.isEmpty {
            return "Checker 未通过：" + uniqueReasons.joined(separator: "；")
        }
        let message = errorMessage?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return message.isEmpty ? nil : message
    }
}

enum ChapterJobReconciliationDecision: Equatable, Sendable {
    case none
    case active
    case currentTerminal
    case obsoleteTerminal
    case unverifiedTerminal
}

/// Chooses whether a `/job` snapshot is safe to apply after loading the
/// authoritative Chapter. Old servers do not send `outcome_current`; their
/// failures remain local-cache-only rather than risking replay of stale state.
enum ChapterJobReconciler {
    static func decide(
        status: WriteJobStatus,
        chapter: Chapter,
        hasLocalInputDivergence: Bool
    ) -> ChapterJobReconciliationDecision {
        guard ["write", "check", "reader", "accept"].contains(status.kind) else { return .none }
        switch status.phase {
        case "selecting_memory", "reading", "writing", "validating", "checking":
            return .active
        case "done":
            if hasLocalInputDivergence {
                return .obsoleteTerminal
            }
            // A terminal success without the server's currentness proof can
            // be a prior cross-device result.  Never let it repaint a newer
            // manuscript or re-authorize it after inputs changed elsewhere.
            if chapter.status == "finalized",
               !(["check", "reader", "accept"].contains(status.kind) && status.outcomeCurrent == true) {
                return .obsoleteTerminal
            }
            switch status.outcomeCurrent {
            case true: return .currentTerminal
            case false: return .obsoleteTerminal
            case nil: return .unverifiedTerminal
            }
        case "failed":
            if hasLocalInputDivergence {
                return .obsoleteTerminal
            }
            // A current review or background failure can still belong to
            // finalized prose. A Writer failure cannot replace its state.
            if chapter.status == "finalized",
               !(["check", "reader"].contains(status.kind) && status.outcomeCurrent == true) {
                return .obsoleteTerminal
            }
            switch status.outcomeCurrent {
            case true: return .currentTerminal
            case false: return .obsoleteTerminal
            case nil: return .unverifiedTerminal
            }
        case "cancelled":
            if hasLocalInputDivergence
                || (chapter.status == "finalized" && !(["check", "reader"].contains(status.kind) && status.outcomeCurrent == true)) {
                return .obsoleteTerminal
            }
            switch status.outcomeCurrent {
            case true: return .currentTerminal
            case false: return .obsoleteTerminal
            case nil: return .unverifiedTerminal
            }
        case "idle":
            return .none
        default:
            return .none
        }
    }
}

/// Maps a terminal job's already-sanitised context to the exact step the
/// author needs to understand. Restart recovery deliberately favours the
/// server's `interrupted_phase`: an interrupted deterministic validation must
/// never be described as Writer work just because the originating agent was
/// Writer. Missing/unknown legacy phase stays unknown rather than guessed.
enum ChapterJobFailureStage {
    static func resolve(_ status: WriteJobStatus) -> ChapterGenerationStage? {
        if let stage = status.errorContext?.failureStage {
            switch stage {
            case "selecting_memory", "reading": return .memorySelection
            case "writing": return .drafting
            case "validating": return .deterministicValidation
            case "checking": return .bibleChecking
            case "accepting": return .acceptance
            case "preflight", "persisting", "unknown": return nil
            default: return nil
            }
        }
        switch status.errorContext?.interruptedPhase {
        case "selecting_memory", "reading": return .memorySelection
        case "writing": return .drafting
        case "validating": return .deterministicValidation
        case "checking": return .bibleChecking
        case .some: return nil
        case .none: break
        }
        if status.errorCode == "interrupted" { return nil }
        if ["writer_validation_failed", "writer_minimum_failed"].contains(status.errorCode) {
            return .deterministicValidation
        }
        switch status.errorContext?.agentRole {
        case "memory_selector", "reader": return .memorySelection
        case "writer": return .drafting
        case "checker": return .bibleChecking
        default:
            switch status.errorCode {
            case "checker_failed", "checker_rejected": return .bibleChecking
            default: return nil
            }
        }
    }
}

/// A monitor's notices are de-duplicated only for that one observation. A
/// later job for the same chapter, or a new manual refresh, must create a new
/// history entry instead of being hidden by an earlier network interruption.
enum ChapterTaskMonitoringNoticeKey {
    static func transient(chapterID: String, monitorID: UUID) -> String {
        "poll-transient:\(chapterID):\(monitorID.uuidString)"
    }

    static func stopped(chapterID: String, monitorID: UUID) -> String {
        "poll-stopped:\(chapterID):\(monitorID.uuidString)"
    }

    static func refresh(chapterID: String, requestID: UUID) -> String {
        "task-refresh:\(chapterID):\(requestID.uuidString)"
    }
}

/// Polling is an observer, never a background loop that may retry forever.
/// A successful read resets the transient budget; after the final bounded
/// delay the author receives an explicit read-only refresh path.
enum ChapterTaskPollingPolicy {
    static let normalDelayNanoseconds: UInt64 = 2_500_000_000

    static func retryDelayNanoseconds(afterConsecutiveFailures count: Int) -> UInt64? {
        switch count {
        case 1: return 500_000_000
        case 2: return 1_500_000_000
        case 3: return 3_000_000_000
        default: return nil
        }
    }
}

/// Only the deterministic violations that the server itself permits behind an
/// explicit accept override can offer that author choice. Empty text and
/// character attribution failures stay hard blockers.
enum ChapterPreflightOverridePolicy {
    private static let lengthOnlyCodes: Set<String> = ["minimum_length", "length_truncated"]

    static func permitsExplicitAcceptance(_ violations: [Violation]) -> Bool {
        let codes = Set(violations.map(\.code))
        return !codes.isEmpty && codes.isSubset(of: lengthOnlyCodes)
    }
}

/// Shared, platform-neutral lifecycle used by both chapter editors. It keeps
/// transport/job truth out of the SwiftUI views so iOS and macOS cannot infer
/// different meanings from the same backend snapshot.
enum ChapterGenerationStage: Int, CaseIterable, Equatable, Sendable {
    case memorySelection
    case drafting
    case deterministicValidation
    case bibleChecking
    case completed = 5
    /// App-only request phase. Appended so every previously persisted raw
    /// value remains stable.
    case acceptance

    var label: String {
        switch self {
        case .memorySelection: return "整理前文背景"
        case .drafting: return "整章写作"
        case .deterministicValidation: return "确定性校验"
        case .bibleChecking: return "审稿"
        case .completed: return "完成"
        case .acceptance: return "接受正文"
        }
    }

    /// `acceptance` is a request-state label rather than a writer pipeline
    /// step. Keep the established progress strip stable while still allowing
    /// a persisted failure to name this exact action.
    static var displayedCases: [Self] { allCases.filter { $0 != .acceptance } }
}

enum ChapterGenerationStepState: Equatable, Sendable {
    case pending
    case active
    case completed
    case failed
    case cancelled
}

struct ChapterGenerationStep: Identifiable, Equatable, Sendable {
    var id: ChapterGenerationStage { stage }
    var stage: ChapterGenerationStage
    var state: ChapterGenerationStepState
}

enum ChapterWritingPhase: Equatable, Sendable {
    case idle
    case selectingMemory
    case writing
    case writingAttempt(Int)
    case validating
    case checking
    case accepting
    case failed(code: String?, message: String, stage: ChapterGenerationStage?)
    case cancelled(message: String, stage: ChapterGenerationStage?)

    var isActive: Bool {
        switch self {
        case .selectingMemory, .writing, .writingAttempt, .validating, .checking, .accepting: return true
        case .idle, .failed, .cancelled: return false
        }
    }

    /// Used by the writing and review progress presentation.
    var isGenerating: Bool {
        switch self {
        case .selectingMemory, .writing, .writingAttempt, .validating, .checking: return true
        default: return false
        }
    }

    var label: String? {
        switch self {
        case .selectingMemory: return "Reader 正在整理前文背景"
        case .writing: return "正在整章写作（第 1/2 次）"
        case .writingAttempt(let attempt): return "正在整章写作（第 \(attempt)/2 次）"
        case .validating: return "正在进行确定性校验"
        case .checking: return "正在审阅当前正文"
        case .accepting: return "正在确认接受这章正文"
        case .failed(_, let message, _), .cancelled(let message, _): return message
        case .idle: return nil
        }
    }

    /// Short state text for compact headers. Terminal details belong in the
    /// always-visible generation panel, where they can wrap without pushing
    /// the title and character count out of place.
    var compactLabel: String? {
        switch self {
        case .failed: return "生成失败"
        case .cancelled: return "已停止"
        default: return label
        }
    }

    var pillStatus: String {
        switch self {
        case .accepting: return "accepting"
        case .selectingMemory, .writing, .writingAttempt, .validating, .checking: return "writing"
        case .failed: return "failed"
        case .idle, .cancelled: return "idle"
        }
    }

    var isFailed: Bool {
        if case .failed = self { return true }
        return false
    }

    var currentStage: ChapterGenerationStage? {
        switch self {
        case .selectingMemory: return .memorySelection
        case .writing, .writingAttempt: return .drafting
        case .validating: return .deterministicValidation
        case .checking: return .bibleChecking
        case .accepting: return .acceptance
        case .failed(_, _, let stage), .cancelled(_, let stage): return stage
        case .idle: return nil
        }
    }
}
