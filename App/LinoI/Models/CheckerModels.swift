import Foundation

struct CheckerIssue: Codable, Hashable, Sendable, Identifiable {
    static let retiredProjectionSources: Set<String> = ["history", "memory", "prior_state", "chapter_state"]

    var id: String { "\(kind)|\(reason)|\(draftEvidence)|\(bibleEvidence)" }
    var kind: String
    var draftEvidence: String
    var bibleEvidence: String
    var reason: String
    var kindLabel: String { Self.label(for: kind) }

    static func label(for kind: String) -> String {
        switch kind {
        case "continuity_repeated_progress": return "重复推进"
        case "continuity_known_reset": return "已知信息倒退"
        case "continuity_timeline_conflict": return "时间承接冲突"
        case "required_order_conflict": return "指定顺序冲突"
        default: return kind
        }
    }
    /// Source metadata is available only for the current visible manuscript.
    /// Candidate-job payloads continue to decode with these fields empty.
    var sourceKind: String = ""
    var sourceId: String = ""
    var sourceEvidence: String = ""
    enum CodingKeys: String, CodingKey {
        case kind, reason
        case draftEvidence = "draft_evidence"
        case bibleEvidence = "bible_evidence"
        case sourceKind = "source_kind"
        case sourceId = "source_id"
        case sourceEvidence = "source_evidence"
    }

    init(
        kind: String, draftEvidence: String, bibleEvidence: String, reason: String,
        sourceKind: String = "", sourceId: String = "", sourceEvidence: String = ""
    ) {
        self.kind = kind
        self.draftEvidence = draftEvidence
        self.bibleEvidence = bibleEvidence
        self.reason = reason
        self.sourceKind = sourceKind
        self.sourceId = sourceId
        self.sourceEvidence = sourceEvidence
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        // Job snapshots intentionally redact rejected candidate excerpts. The
        // public conclusion remains useful with only kind/reason, and a
        // missing excerpt must never make the whole job payload undecodable.
        kind = try container.decodeIfPresent(String.self, forKey: .kind) ?? ""
        reason = try container.decodeIfPresent(String.self, forKey: .reason) ?? ""
        draftEvidence = try container.decodeIfPresent(String.self, forKey: .draftEvidence) ?? ""
        bibleEvidence = try container.decodeIfPresent(String.self, forKey: .bibleEvidence) ?? ""
        sourceKind = try container.decodeIfPresent(String.self, forKey: .sourceKind) ?? ""
        sourceId = try container.decodeIfPresent(String.self, forKey: .sourceId) ?? ""
        sourceEvidence = try container.decodeIfPresent(String.self, forKey: .sourceEvidence) ?? ""
    }
}

/// The current visible manuscript's check, including safe failure details.
struct CheckerResult: Codable, Hashable, Sendable {
    var verdict: String?
    var status: String?
    var draftFingerprint: String?
    var issues: [CheckerIssue]?
    var errorCode: String?
    /// Safe, already-sanitised detail for a manual Checker response whose
    /// status is `unavailable`. This is not a Checker verdict and must never
    /// unlock acceptance.
    var errorMessage: String?
    var errorContext: JobErrorContext?
    var wasOverridden: Bool?
    var checkAttemptId: String?
    var inputFingerprint: String?
    enum CodingKeys: String, CodingKey {
        case verdict, status, issues
        case draftFingerprint = "draft_fingerprint"
        case errorCode = "error_code"
        case errorMessage = "error_message"
        case errorContext = "error_context"
        case wasOverridden = "override"
        case checkAttemptId = "check_attempt_id"
        case inputFingerprint = "input_fingerprint"
    }

    init(
        verdict: String? = nil, status: String? = nil, draftFingerprint: String? = nil,
        issues: [CheckerIssue]? = nil, errorCode: String? = nil,
        errorMessage: String? = nil, errorContext: JobErrorContext? = nil,
        wasOverridden: Bool? = nil, checkAttemptId: String? = nil,
        inputFingerprint: String? = nil
    ) {
        self.verdict = verdict; self.status = status; self.draftFingerprint = draftFingerprint
        self.issues = issues; self.errorCode = errorCode; self.errorMessage = errorMessage
        self.errorContext = errorContext; self.wasOverridden = wasOverridden
        self.checkAttemptId = checkAttemptId; self.inputFingerprint = inputFingerprint
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        verdict = try c.decodeIfPresent(String.self, forKey: .verdict)
        status = try c.decodeIfPresent(String.self, forKey: .status)
        draftFingerprint = try c.decodeIfPresent(String.self, forKey: .draftFingerprint)
        issues = try c.decodeIfPresent([CheckerIssue].self, forKey: .issues)
        errorCode = try c.decodeIfPresent(String.self, forKey: .errorCode)
        errorMessage = try c.decodeIfPresent(String.self, forKey: .errorMessage)
        errorContext = try c.decodeIfPresent(JobErrorContext.self, forKey: .errorContext)
        wasOverridden = try c.decodeIfPresent(Bool.self, forKey: .wasOverridden)
        checkAttemptId = try c.decodeIfPresent(String.self, forKey: .checkAttemptId)
        inputFingerprint = try c.decodeIfPresent(String.self, forKey: .inputFingerprint)
    }
    var displayVerdict: String { verdict ?? status ?? "unavailable" }
    var isPassed: Bool { displayVerdict == "passed" }
    /// Only these server verdicts are meaningful historical Checker evidence.
    /// Transport/unavailable/stale states must never be retained as a check.
    var hasConcreteVerdict: Bool {
        ["passed", "suspect", "violation"].contains(displayVerdict)
    }
    var isOverride: Bool { wasOverridden == true }

    func removingRetiredProjectionSources() -> Self {
        var result = self
        result.issues = issues?.map { issue in
            guard CheckerIssue.retiredProjectionSources.contains(issue.sourceKind) else { return issue }
            var redacted = issue
            redacted.sourceKind = ""
            redacted.sourceId = ""
            redacted.sourceEvidence = ""
            return redacted
        }
        return result
    }
}

/// A Checker transport/status response is not itself evidence. This keeps a
/// historical concrete verdict visible as stale when the current response is
/// unavailable, while never allowing it to act as the current result.
enum CheckerSnapshotPresentationPolicy {
    static func shouldShowStaleSnapshot(
        hasConcreteSnapshot: Bool,
        checkerAppliesToVisibleDraft: Bool,
        currentCheckerResult: CheckerResult?
    ) -> Bool {
        guard hasConcreteSnapshot else { return false }
        return !(checkerAppliesToVisibleDraft && currentCheckerResult?.hasConcreteVerdict == true)
    }
}
