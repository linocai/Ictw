import Foundation

struct PreviousChapterContext: Decodable, Hashable, Sendable {
    struct Source: Decodable, Hashable, Sendable, Identifiable {
        var id: String
        var text: String
        var kind: String
        var labels: [String]
        var participantIDs: [String]
        enum CodingKeys: String, CodingKey {
            case id, text, kind, labels
            case participantIDs = "participant_ids"
        }
        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            id = try c.decode(String.self, forKey: .id)
            text = try c.decode(String.self, forKey: .text)
            kind = try c.decode(String.self, forKey: .kind)
            labels = try c.decodeIfPresent([String].self, forKey: .labels) ?? []
            participantIDs = try c.decodeIfPresent([String].self, forKey: .participantIDs) ?? []
        }
    }
    var chapterID: String?
    var chapterIndex: Int?
    var title: String
    var mode: String
    var contractVersion: String?
    var sources: [Source]
    var previousEnding: String
    var limitations: [ProductionReadiness.Limitation]

    enum CodingKeys: String, CodingKey {
        case title, mode, sources, limitations, index
        case chapterID = "chapter_id"
        case chapterIndex = "chapter_index"
        case contractVersion = "contract_version"
        case previousEnding = "previous_ending"
    }
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        chapterID = try c.decodeIfPresent(String.self, forKey: .chapterID)
        chapterIndex = try c.decodeIfPresent(Int.self, forKey: .chapterIndex)
            ?? c.decodeIfPresent(Int.self, forKey: .index)
        title = try c.decodeIfPresent(String.self, forKey: .title) ?? ""
        mode = try c.decodeIfPresent(String.self, forKey: .mode) ?? "unavailable"
        contractVersion = try c.decodeIfPresent(String.self, forKey: .contractVersion)
        sources = try c.decodeIfPresent([Source].self, forKey: .sources) ?? []
        previousEnding = try c.decodeIfPresent(String.self, forKey: .previousEnding) ?? ""
        limitations = try c.decodeIfPresent([ProductionReadiness.Limitation].self, forKey: .limitations) ?? []
    }
}

struct MemoryContext: Decodable, Hashable, Sendable {
    struct Source: Decodable, Hashable, Sendable, Identifiable {
        var id: String
        var chapterIndex: Int?
        var kind: String?
        var excerpt: String?
        enum CodingKeys: String, CodingKey { case id, excerpt, kind; case chapterIndex = "chapter_index"; case memoryType = "memory_type"; case sourceExcerpt = "source_excerpt" }
        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            id = try container.decode(String.self, forKey: .id)
            chapterIndex = try container.decodeIfPresent(Int.self, forKey: .chapterIndex)
            kind = try container.decodeIfPresent(String.self, forKey: .kind) ?? container.decodeIfPresent(String.self, forKey: .memoryType)
            excerpt = try container.decodeIfPresent(String.self, forKey: .excerpt) ?? container.decodeIfPresent(String.self, forKey: .sourceExcerpt)
        }
    }
    struct Conflict: Decodable, Hashable, Sendable, Identifiable {
        var id: String { (memoryEvidence ?? "") + "|" + (bibleEvidence ?? "") }
        var memoryEvidence: String?
        var bibleEvidence: String?
        var reason: String?
        enum CodingKeys: String, CodingKey { case reason, text; case memoryEvidence = "memory_evidence"; case bibleEvidence = "bible_evidence" }
        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            let text = try container.decodeIfPresent(String.self, forKey: .text)
            memoryEvidence = try container.decodeIfPresent(String.self, forKey: .memoryEvidence) ?? text
            bibleEvidence = try container.decodeIfPresent(String.self, forKey: .bibleEvidence)
            reason = try container.decodeIfPresent(String.self, forKey: .reason)
        }
    }
    var brief: String
    var previousTail: String
    var sources: [Source]
    var conflicts: [Conflict]
    var characterCount: Int?
    var previousChapterContext: PreviousChapterContext?
    enum CodingKeys: String, CodingKey { case brief, sources, conflicts, memoryBrief = "memory_brief"; case previousTail = "previous_tail"; case previousEnding = "previous_ending"; case characterCount = "character_count"; case memoryCount = "memory_non_whitespace_count"; case previousChapterContext = "previous_chapter_context" }
    init(from decoder: Decoder) throws {
        struct Brief: Decodable { let text: String }
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let briefs = try container.decodeIfPresent([Brief].self, forKey: .memoryBrief) ?? []
        brief = try container.decodeIfPresent(String.self, forKey: .brief) ?? briefs.map(\.text).joined(separator: "\n")
        previousTail = try container.decodeIfPresent(String.self, forKey: .previousTail) ?? container.decodeIfPresent(String.self, forKey: .previousEnding) ?? ""
        sources = try container.decodeIfPresent([Source].self, forKey: .sources) ?? []
        conflicts = try container.decodeIfPresent([Conflict].self, forKey: .conflicts) ?? []
        characterCount = try container.decodeIfPresent(Int.self, forKey: .characterCount) ?? container.decodeIfPresent(Int.self, forKey: .memoryCount)
        previousChapterContext = try container.decodeIfPresent(PreviousChapterContext.self, forKey: .previousChapterContext)
    }
}

struct CheckerIssue: Codable, Hashable, Sendable, Identifiable {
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

/// A deterministic identity choice returned only for the current visible
/// draft. The server deliberately withholds this from hidden candidates.
struct CheckerIdentityIssue: Codable, Hashable, Sendable, Identifiable {
    struct Candidate: Codable, Hashable, Sendable, Identifiable {
        var characterId: String
        var name: String
        var role: String
        var fixedProfile: String
        var id: String { characterId }
        enum CodingKeys: String, CodingKey {
            case name, role
            case characterId = "character_id"
            case fixedProfile = "fixed_profile"
        }
        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            characterId = try c.decode(String.self, forKey: .characterId)
            name = try c.decodeIfPresent(String.self, forKey: .name) ?? "未命名人物"
            role = try c.decodeIfPresent(String.self, forKey: .role) ?? ""
            fixedProfile = try c.decodeIfPresent(String.self, forKey: .fixedProfile) ?? ""
        }
    }

    var kind: String
    var name: String
    var matchId: String
    var candidates: [Candidate]
    var id: String { matchId.isEmpty ? "\(kind)|\(name)" : matchId }
    enum CodingKeys: String, CodingKey {
        case kind, name, candidates
        case matchId = "match_id"
        case nameCandidates = "name_candidates"
    }
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        kind = try c.decodeIfPresent(String.self, forKey: .kind) ?? "uncertain_character"
        name = try c.decodeIfPresent(String.self, forKey: .name) ?? ""
        matchId = try c.decodeIfPresent(String.self, forKey: .matchId) ?? ""
        // `name_candidates` is the current public contract. The old
        // `candidates` spelling is decoded only for cached v2.2 previews.
        candidates = try c.decodeIfPresent([Candidate].self, forKey: .nameCandidates)
            ?? c.decodeIfPresent([Candidate].self, forKey: .candidates)
            ?? []
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(kind, forKey: .kind)
        try c.encode(name, forKey: .name)
        try c.encode(matchId, forKey: .matchId)
        try c.encode(candidates, forKey: .nameCandidates)
    }
}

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
    var contextLimitations: [ProductionReadiness.Limitation] = []
    var identityIssues: [CheckerIdentityIssue] = []
    enum CodingKeys: String, CodingKey {
        case verdict, status, issues
        case draftFingerprint = "draft_fingerprint"
        case errorCode = "error_code"
        case errorMessage = "error_message"
        case errorContext = "error_context"
        case wasOverridden = "override"
        case checkAttemptId = "check_attempt_id"
        case inputFingerprint = "input_fingerprint"
        case contextLimitations = "context_limitations"
        case identityIssues = "identity_issues"
    }

    init(
        verdict: String? = nil, status: String? = nil, draftFingerprint: String? = nil,
        issues: [CheckerIssue]? = nil, errorCode: String? = nil,
        errorMessage: String? = nil, errorContext: JobErrorContext? = nil,
        wasOverridden: Bool? = nil, checkAttemptId: String? = nil,
        inputFingerprint: String? = nil,
        contextLimitations: [ProductionReadiness.Limitation] = [],
        identityIssues: [CheckerIdentityIssue] = []
    ) {
        self.verdict = verdict; self.status = status; self.draftFingerprint = draftFingerprint
        self.issues = issues; self.errorCode = errorCode; self.errorMessage = errorMessage
        self.errorContext = errorContext; self.wasOverridden = wasOverridden
        self.checkAttemptId = checkAttemptId; self.inputFingerprint = inputFingerprint
        self.contextLimitations = contextLimitations
        self.identityIssues = identityIssues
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
        contextLimitations = try c.decodeIfPresent([ProductionReadiness.Limitation].self, forKey: .contextLimitations) ?? []
        identityIssues = try c.decodeIfPresent([CheckerIdentityIssue].self, forKey: .identityIssues) ?? []
    }
    var displayVerdict: String { verdict ?? status ?? "unavailable" }
    var isPassed: Bool { displayVerdict == "passed" }
    /// Only these server verdicts are meaningful historical Checker evidence.
    /// Transport/unavailable/stale states must never be retained as a check.
    var hasConcreteVerdict: Bool {
        ["passed", "suspect", "violation"].contains(displayVerdict)
    }
    var isOverride: Bool { wasOverridden == true }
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

/// Chapter rails receive health as independent fields. Schema describes an
/// active memory format, not whether an archive lifecycle needs attention.

struct CheckerRunResult: Decodable, Sendable {
    var checkerResult: CheckerResult?
    var checkAttemptId: String?
    var inputFingerprint: String?
    var contextLimitations: [ProductionReadiness.Limitation] = []
    enum CodingKeys: String, CodingKey {
        case checkerResult = "checker_result"
        case checkAttemptId = "check_attempt_id"
        case inputFingerprint = "input_fingerprint"
        case contextLimitations = "context_limitations"
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        checkerResult = try c.decodeIfPresent(CheckerResult.self, forKey: .checkerResult)
        checkAttemptId = try c.decodeIfPresent(String.self, forKey: .checkAttemptId)
        inputFingerprint = try c.decodeIfPresent(String.self, forKey: .inputFingerprint)
        contextLimitations = try c.decodeIfPresent([ProductionReadiness.Limitation].self, forKey: .contextLimitations) ?? []
    }
}
