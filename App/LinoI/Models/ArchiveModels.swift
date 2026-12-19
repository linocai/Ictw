import Foundation

struct ChapterArchiveFact: Codable, Identifiable, Hashable, Sendable {
    let id: String
    var type: String
    var importance: Int
    var text: String
    var participantIds: [String]
    var startId: String
    var endId: String

    enum CodingKeys: String, CodingKey {
        case id, type, importance, text
        case participantIds = "participant_ids"
        case startId = "start_id"
        case endId = "end_id"
    }
}

/// A bounded public explanation of a state slot that could not be safely
/// projected. It deliberately contains identifiers and author-facing copy,
/// never hidden model output or a rejected candidate.
struct ChapterArchiveDiagnostic: Codable, Hashable, Sendable, Identifiable {
    var id: String { "\(code)|\(scope)|\(slot)|\(message)" }
    var code: String
    var severity: String
    var characterId: String?
    var characterName: String?
    var otherCharacterId: String?
    var otherCharacterName: String?
    var scope: String
    var slot: String
    var factRefs: [String]
    var spanIds: [String]
    var variants: [Variant]
    var message: String
    var recovery: String

    struct Variant: Codable, Hashable, Sendable {
        var operation: String
        var value: String
    }

    enum CodingKeys: String, CodingKey {
        case code, severity, scope, slot, variants, message, recovery
        case characterId = "character_id"
        case characterName = "character_name"
        case otherCharacterId = "other_character_id"
        case otherCharacterName = "other_character_name"
        case factRefs = "fact_refs"
        case spanIds = "span_ids"
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        code = try c.decodeIfPresent(String.self, forKey: .code) ?? "archive_attention"
        severity = try c.decodeIfPresent(String.self, forKey: .severity) ?? "warning"
        characterId = try c.decodeIfPresent(String.self, forKey: .characterId)
        characterName = try c.decodeIfPresent(String.self, forKey: .characterName)
        otherCharacterId = try c.decodeIfPresent(String.self, forKey: .otherCharacterId)
        otherCharacterName = try c.decodeIfPresent(String.self, forKey: .otherCharacterName)
        scope = try c.decodeIfPresent(String.self, forKey: .scope) ?? "chapter"
        slot = try c.decodeIfPresent(String.self, forKey: .slot) ?? ""
        factRefs = try c.decodeIfPresent([String].self, forKey: .factRefs) ?? []
        spanIds = try c.decodeIfPresent([String].self, forKey: .spanIds) ?? []
        variants = try c.decodeIfPresent([Variant].self, forKey: .variants) ?? []
        message = try c.decodeIfPresent(String.self, forKey: .message) ?? "这部分状态暂时无法确定。"
        if code == "archive_validation_failed" {
            message = LinoErrorPresenter.archiveValidationReason(message)
        }
        recovery = try c.decodeIfPresent(String.self, forKey: .recovery) ?? "可重新整理这一章的记忆。"
    }
}

struct ChapterArchiveLatestAttempt: Codable, Hashable, Sendable {
    var jobId: String?
    var revisionId: String?
    var revision: Int?
    var status: String
    var errorCode: String?
    var errorMessage: String?
    var errorContext: JobErrorContext?
    var finishedAt: String?

    enum CodingKeys: String, CodingKey {
        case revision, status
        case jobId = "job_id"
        case revisionId = "revision_id"
        case errorCode = "error_code"
        case errorMessage = "error_message"
        case errorContext = "error_context"
        case finishedAt = "finished_at"
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        jobId = try c.decodeIfPresent(String.self, forKey: .jobId)
        revisionId = try c.decodeIfPresent(String.self, forKey: .revisionId)
        revision = try c.decodeIfPresent(Int.self, forKey: .revision)
        status = try c.decode(String.self, forKey: .status)
        errorCode = try c.decodeIfPresent(String.self, forKey: .errorCode)
        errorMessage = try c.decodeIfPresent(String.self, forKey: .errorMessage)
        errorContext = try c.decodeIfPresent(JobErrorContext.self, forKey: .errorContext)
        if errorCode == "archive_validation_failed" {
            errorMessage = LinoErrorPresenter.archiveValidationReason(errorMessage)
        }
        finishedAt = try c.decodeIfPresent(String.self, forKey: .finishedAt)
    }
}

/// Public references point to facts[].id, not Extractor's temporary F1 labels.
struct ChapterContinuity: Codable, Hashable, Sendable {
    var completedFactRefs: [String]
    var knownFactRefs: [String]
    var lastLandingFactRefs: [String]
    var openFactRefs: [String]

    enum CodingKeys: String, CodingKey {
        case completedFactRefs = "completed_fact_refs"
        case knownFactRefs = "known_fact_refs"
        case lastLandingFactRefs = "last_landing_fact_refs"
        case openFactRefs = "open_fact_refs"
    }
}

struct ChapterArchive: Codable, Hashable, Sendable {
    var status: String
    var archiveSchema: String
    var revisionId: String?
    var revision: Int?
    var summary: String
    var facts: [ChapterArchiveFact]
    var stateDeltaCount: Int
    var errorCode: String?
    var errorMessage: String?
    var canRetry: Bool
    var latestAttemptStatus: String?
    var inactivePreview: ChapterArchiveInactivePreview?
    /// Effective memory and the most recent attempt are separate facts. A
    /// later failed attempt must not erase older usable facts.
    var effectiveStatus: String = "none"
    var stateStatus: String = "none"
    var stateUncertainties: [ChapterArchiveDiagnostic] = []
    var diagnostics: [ChapterArchiveDiagnostic] = []
    var latestAttempt: ChapterArchiveLatestAttempt?
    var contractVersion: String?
    var continuity: ChapterContinuity?

    enum CodingKeys: String, CodingKey {
        case status, summary, facts, revision
        case archiveSchema = "schema"
        case revisionId = "revision_id"
        case stateDeltaCount = "state_delta_count"
        case errorCode = "error_code"
        case errorMessage = "error_message"
        case canRetry = "can_retry"
        case latestAttemptStatus = "latest_attempt_status"
        case inactivePreview = "inactive_preview"
        case effectiveStatus = "effective_status"
        case stateStatus = "state_status"
        case stateUncertainties = "state_uncertainties"
        case diagnostics
        case latestAttempt = "latest_attempt"
        case contractVersion = "contract_version"
        case continuity
    }

    init(
        status: String, archiveSchema: String, revisionId: String?, revision: Int?,
        summary: String, facts: [ChapterArchiveFact], stateDeltaCount: Int,
        errorCode: String?, errorMessage: String?, canRetry: Bool,
        latestAttemptStatus: String?, inactivePreview: ChapterArchiveInactivePreview?,
        effectiveStatus: String = "none", stateStatus: String = "none",
        stateUncertainties: [ChapterArchiveDiagnostic] = [],
        diagnostics: [ChapterArchiveDiagnostic] = [],
        latestAttempt: ChapterArchiveLatestAttempt? = nil,
        contractVersion: String? = nil, continuity: ChapterContinuity? = nil
    ) {
        self.status = status; self.archiveSchema = archiveSchema
        self.revisionId = revisionId; self.revision = revision
        self.summary = summary; self.facts = facts; self.stateDeltaCount = stateDeltaCount
        self.errorCode = errorCode; self.errorMessage = errorMessage; self.canRetry = canRetry
        self.latestAttemptStatus = latestAttemptStatus; self.inactivePreview = inactivePreview
        self.effectiveStatus = effectiveStatus; self.stateStatus = stateStatus
        self.stateUncertainties = stateUncertainties; self.diagnostics = diagnostics
        self.latestAttempt = latestAttempt
        self.contractVersion = contractVersion; self.continuity = continuity
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        status = try c.decodeIfPresent(String.self, forKey: .status) ?? "stale"
        archiveSchema = try c.decodeIfPresent(String.self, forKey: .archiveSchema) ?? "none"
        revisionId = try c.decodeIfPresent(String.self, forKey: .revisionId)
        revision = try c.decodeIfPresent(Int.self, forKey: .revision)
        summary = try c.decodeIfPresent(String.self, forKey: .summary) ?? ""
        facts = try c.decodeIfPresent([ChapterArchiveFact].self, forKey: .facts) ?? []
        stateDeltaCount = try c.decodeIfPresent(Int.self, forKey: .stateDeltaCount) ?? 0
        errorCode = try c.decodeIfPresent(String.self, forKey: .errorCode)
        errorMessage = try c.decodeIfPresent(String.self, forKey: .errorMessage)
        if errorCode == "archive_validation_failed" {
            errorMessage = LinoErrorPresenter.archiveValidationReason(errorMessage)
        }
        canRetry = try c.decodeIfPresent(Bool.self, forKey: .canRetry) ?? false
        latestAttemptStatus = try c.decodeIfPresent(String.self, forKey: .latestAttemptStatus)
        inactivePreview = try c.decodeIfPresent(ChapterArchiveInactivePreview.self, forKey: .inactivePreview)
        effectiveStatus = try c.decodeIfPresent(String.self, forKey: .effectiveStatus) ?? (status == "complete" ? "full" : "none")
        stateStatus = try c.decodeIfPresent(String.self, forKey: .stateStatus) ?? (status == "complete" ? "complete" : "none")
        stateUncertainties = try c.decodeIfPresent([ChapterArchiveDiagnostic].self, forKey: .stateUncertainties) ?? []
        diagnostics = try c.decodeIfPresent([ChapterArchiveDiagnostic].self, forKey: .diagnostics) ?? []
        latestAttempt = try c.decodeIfPresent(ChapterArchiveLatestAttempt.self, forKey: .latestAttempt)
        contractVersion = try c.decodeIfPresent(String.self, forKey: .contractVersion)
        continuity = try c.decodeIfPresent(ChapterContinuity.self, forKey: .continuity)
    }
}

/// Read-only readiness guard for actions that could use incomplete history.
/// The confirmation token is generated by the server and only authorizes the
/// exact current request; the client never reconstructs it or calls a model.
struct ProductionReadiness: Codable, Hashable, Sendable {
    struct Limitation: Codable, Hashable, Sendable, Identifiable {
        var chapterId: String
        var index: Int
        var title: String
        var reason: String
        var effectiveStatus: String
        var id: String { chapterId }
        enum CodingKeys: String, CodingKey {
            case index, title, reason, kind
            case chapterId = "chapter_id"
            case effectiveStatus = "effective_status"
            case chapterIndexLegacy = "chapter_index"
        }

        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            chapterId = try c.decode(String.self, forKey: .chapterId)
            index = try c.decodeIfPresent(Int.self, forKey: .index)
                ?? c.decodeIfPresent(Int.self, forKey: .chapterIndexLegacy)
                ?? 0
            title = try c.decodeIfPresent(String.self, forKey: .title) ?? "第 \(index) 章"
            reason = try c.decodeIfPresent(String.self, forKey: .reason)
                ?? c.decodeIfPresent(String.self, forKey: .kind)
                ?? "历史资料尚不完整"
            effectiveStatus = try c.decodeIfPresent(String.self, forKey: .effectiveStatus) ?? "none"
        }

        func encode(to encoder: Encoder) throws {
            var c = encoder.container(keyedBy: CodingKeys.self)
            try c.encode(chapterId, forKey: .chapterId)
            try c.encode(index, forKey: .index)
            try c.encode(title, forKey: .title)
            try c.encode(reason, forKey: .reason)
            try c.encode(effectiveStatus, forKey: .effectiveStatus)
        }
    }

    struct RecommendedRecovery: Codable, Hashable, Sendable, Identifiable {
        var chapterId: String
        var index: Int
        var title: String
        var reason: String
        var id: String { chapterId }
        enum CodingKeys: String, CodingKey {
            case index, title, reason
            case chapterId = "chapter_id"
        }
    }

    var contextToken: String
    var limitations: [Limitation]
    var recommendedRecovery: RecommendedRecovery?
    enum CodingKeys: String, CodingKey {
        case limitations
        case contextToken = "context_token"
        case recommendedRecovery = "recommended_recovery"
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        contextToken = try c.decodeIfPresent(String.self, forKey: .contextToken) ?? ""
        limitations = try c.decodeIfPresent([Limitation].self, forKey: .limitations) ?? []
        recommendedRecovery = try c.decodeIfPresent(RecommendedRecovery.self, forKey: .recommendedRecovery)
    }
}

/// A failed/stale archive revision is intentionally display-only.  It must
/// never be rendered as active memory or used by a later writing request.
struct ChapterArchiveInactivePreview: Codable, Hashable, Sendable {
    var revisionId: String
    var revision: Int
    var status: String
    var summary: String
    var factCount: Int
    var stateDeltaCount: Int

    enum CodingKeys: String, CodingKey {
        case revision, status, summary
        case revisionId = "revision_id"
        case factCount = "fact_count"
        case stateDeltaCount = "state_delta_count"
    }
}

extension ChapterArchive {
    var hasUsableMemory: Bool { effectiveStatus == "full" || effectiveStatus == "with_state_gaps" }

    private var latestAttemptNeedsModelConfiguration: Bool {
        guard let code = latestAttempt?.errorCode else { return false }
        return [
            "not_configured",
            "bad_url",
            "unauthorized",
            "llm_profile_not_configured",
            "llm_profile_missing",
            "api_key_undecryptable",
        ].contains(code) || code.hasSuffix("_thinking_not_disableable")
    }

    /// The server's bounded recovery instruction remains available after a
    /// reload, alongside all unresolved state entries.
    var recoverySuggestion: String {
        if latestAttemptNeedsModelConfiguration {
            return "请先修复 Extractor 的模型配置，再重新整理这一章的记忆。"
        }
        let recovery = (stateUncertainties + diagnostics)
            .map(\.recovery)
            .first { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
        return recovery ?? "可重新整理这一章的记忆。"
    }

    /// Keep unknown state visibly unknown. This is deliberately a bounded
    /// summary for the author rather than a reconstructed state value.
    var attentionSummary: String? {
        var parts: [String] = []
        if !stateUncertainties.isEmpty {
            parts.append("摘要与事实仍可用；部分人物状态待整理。")
            let issue = stateUncertainties[0]
            if !issue.message.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                parts.append("原因：\(issue.message)")
            }
        }
        if latestAttempt?.status == "failed" || latestAttemptStatus == "failed" {
            parts.append("旧记忆仍可用；最近一次整理没有完成。")
            if latestAttemptNeedsModelConfiguration {
                parts.append("Extractor 的模型配置需要先处理。")
            }
            if let message = latestAttempt?.errorMessage,
               !message.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                parts.append("原因：\(message)")
            }
            if let code = latestAttempt?.errorCode,
               !code.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                parts.append("错误代码：\(code)")
            }
        }
        if parts.isEmpty, let diagnostic = diagnostics.first {
            parts.append(diagnostic.message)
        }
        if parts.isEmpty, let errorMessage,
           !errorMessage.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            parts.append(errorMessage)
        }
        guard !parts.isEmpty else { return nil }
        parts.append("恢复：\(recoverySuggestion)")
        return parts.joined(separator: " ")
    }

    /// State gaps and diagnostics can overlap. Preserve the server order but
    /// avoid rendering an identical bounded item twice.
    var attentionDiagnostics: [ChapterArchiveDiagnostic] {
        var seen = Set<String>()
        return (stateUncertainties + diagnostics).filter { seen.insert($0.id).inserted }
    }
}

enum ChapterArchiveRailState: Equatable, Sendable {
    case none
    case pending
    case attention

    static func resolve(
        status: String,
        canRetry: Bool,
        effectiveStatus: String = "none",
        latestAttemptStatus: String? = nil,
        stateUncertaintyCount: Int = 0
    ) -> Self {
        // A newer failed attempt or an explicit unknown slot needs a durable
        // rail marker even while an older active memory remains available.
        if effectiveStatus == "with_state_gaps"
            || latestAttemptStatus == "failed"
            || stateUncertaintyCount > 0 {
            return .attention
        }
        switch status {
        case "pending", "extracting": return .pending
        case "partial", "failed", "stale": return canRetry ? .attention : .none
        default: return .none
        }
    }

    var label: String? {
        switch self {
        case .none: nil
        case .pending: "归档中"
        case .attention: "归档待处理"
        }
    }
}

/// Async book-scoped configuration must never repaint a newer book after the
/// author switches books while a request is in flight.
