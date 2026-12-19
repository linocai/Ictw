import Foundation

private struct CachedChapterTaskOutcome: Codable {
    enum Kind: String, Codable {
        case failed
        case cancelled
    }

    let formatVersion: Int?
    let kind: Kind
    let inputFingerprint: String?
    /// v1.5 review compatibility only. Records using the old body-only
    /// fingerprint are deliberately ignored because they can outlive edits to
    /// the Bible, target count, selected characters, or a cross-device success.
    let contentFingerprint: String?
    let message: String
    let code: String?
    let stageRawValue: Int?
    let validationReason: String?
    let pendingExemptionNames: [String]?
    let jobID: String?
    /// The target is persisted only for an explicit visible-prose Checker
    /// task.  Cache recovery must never infer it from the job kind.
    let checkerTarget: String?
    /// A configuration refusal can happen before the server creates a JobRun.
    /// This marker prevents an older terminal JobRun from overwriting the
    /// newer local recovery instruction after refresh or cold load.
    let isPreJobCheckerFailure: Bool?
    let supersededJobID: String?
    /// Retry may fail while resolving configuration before it creates a new
    /// JobRun, so this opaque server handle must survive the local recovery.
    let candidateCheckerRetrySourceJobID: String?
    let checkerRetryRequestID: String?
}

struct ChapterTaskOutcome: Equatable, Sendable {
    let phase: ChapterWritingPhase
    let validationReason: String?
    let pendingExemptionNames: [String]
    let jobID: String?
    let checkerTarget: String?
    let isPreJobCheckerFailure: Bool
    let supersededJobID: String?
    let candidateCheckerRetrySourceJobID: String?
    let checkerRetryRequestID: String?
}

/// Keeps an unsuccessful task explanation available after a client restart.
/// It is cleared as soon as the user changes inputs or starts a new task, and
/// is restored only while every chapter-side task input still matches the
/// failed attempt. No prompt/body content is stored, only a one-way fingerprint
/// plus already-safe presentation details.
enum ChapterTaskOutcomeStore {
    private static let keyPrefix = "linoi.chapter-task-outcome"
    private static let currentFormatVersion = 3

    static func load(
        chapter: Chapter,
        defaults: UserDefaults? = nil
    ) -> ChapterTaskOutcome? {
        let defaults = defaults ?? DebugRuntimeConfiguration.defaults ?? .standard
        guard let data = defaults.data(forKey: key(chapterID: chapter.id)),
              let record = try? JSONDecoder().decode(CachedChapterTaskOutcome.self, from: data) else {
            return nil
        }
        guard record.formatVersion == currentFormatVersion,
              record.inputFingerprint == taskInputFingerprint(chapter) else {
            clear(chapterID: chapter.id, defaults: defaults)
            return nil
        }
        let stage = record.stageRawValue.flatMap(ChapterGenerationStage.init(rawValue:))
        // Finalized chapters normally present server archive state.  The one
        // exception is a failed visible-prose Checker task: it neither alters
        // the archive nor the accepted prose, and losing its explicit target
        // would turn its recovery action into “start next chapter”.
        let isVisibleCheckerFailure = record.checkerTarget == "visible_draft"
            && stage == .bibleChecking
        if chapter.status == "finalized" && !isVisibleCheckerFailure {
            clear(chapterID: chapter.id, defaults: defaults)
            return nil
        }
        let phase: ChapterWritingPhase
        switch record.kind {
        case .failed:
            phase = .failed(code: record.code, message: record.message, stage: stage)
        case .cancelled:
            phase = .cancelled(message: record.message, stage: stage)
        }
        return ChapterTaskOutcome(
            phase: phase,
            validationReason: record.validationReason,
            pendingExemptionNames: record.pendingExemptionNames ?? [],
            jobID: record.jobID,
            checkerTarget: record.checkerTarget,
            isPreJobCheckerFailure: record.isPreJobCheckerFailure ?? false,
            supersededJobID: record.supersededJobID,
            candidateCheckerRetrySourceJobID: record.candidateCheckerRetrySourceJobID,
            checkerRetryRequestID: record.checkerRetryRequestID
        )
    }

    static func save(
        phase: ChapterWritingPhase,
        chapter: Chapter,
        validationReason: String? = nil,
        pendingExemptionNames: [String] = [],
        jobID: String? = nil,
        checkerTarget: String? = nil,
        isPreJobCheckerFailure: Bool = false,
        supersededJobID: String? = nil,
        candidateCheckerRetrySourceJobID: String? = nil,
        checkerRetryRequestID: String? = nil,
        defaults: UserDefaults? = nil
    ) {
        let defaults = defaults ?? DebugRuntimeConfiguration.defaults ?? .standard
        let record: CachedChapterTaskOutcome
        switch phase {
        case .failed(let code, let message, let stage):
            record = CachedChapterTaskOutcome(
                formatVersion: currentFormatVersion,
                kind: .failed,
                inputFingerprint: taskInputFingerprint(chapter),
                contentFingerprint: nil,
                message: message,
                code: code,
                stageRawValue: stage?.rawValue,
                validationReason: validationReason,
                pendingExemptionNames: pendingExemptionNames,
                jobID: jobID,
                checkerTarget: checkerTarget,
                isPreJobCheckerFailure: isPreJobCheckerFailure,
                supersededJobID: supersededJobID,
                candidateCheckerRetrySourceJobID: candidateCheckerRetrySourceJobID,
                checkerRetryRequestID: checkerRetryRequestID
            )
        case .cancelled(let message, let stage):
            record = CachedChapterTaskOutcome(
                formatVersion: currentFormatVersion,
                kind: .cancelled,
                inputFingerprint: taskInputFingerprint(chapter),
                contentFingerprint: nil,
                message: message,
                code: nil,
                stageRawValue: stage?.rawValue,
                validationReason: validationReason,
                pendingExemptionNames: pendingExemptionNames,
                jobID: jobID,
                checkerTarget: checkerTarget,
                isPreJobCheckerFailure: isPreJobCheckerFailure,
                supersededJobID: supersededJobID,
                candidateCheckerRetrySourceJobID: candidateCheckerRetrySourceJobID,
                checkerRetryRequestID: checkerRetryRequestID
            )
        default:
            return
        }
        guard let data = try? JSONEncoder().encode(record) else { return }
        defaults.set(data, forKey: key(chapterID: chapter.id))
    }

    static func clear(
        chapterID: String,
        defaults: UserDefaults? = nil
    ) {
        let defaults = defaults ?? DebugRuntimeConfiguration.defaults ?? .standard
        defaults.removeObject(forKey: key(chapterID: chapterID))
    }

    static func taskInputFingerprint(_ chapter: Chapter) -> String {
        let scalarParts = [
            chapter.title,
            chapter.userPrompt,
            chapter.draftText,
            chapter.longSummary,
            chapter.headline,
            chapter.characterLinks.map(\.characterId).sorted().joined(separator: "\u{1F}"),
            chapter.exemptedCharacterNames.sorted().joined(separator: "\u{1F}"),
        ]
        let canonical = scalarParts
            .map { "\($0.utf8.count):\($0)" }
            .joined(separator: "\u{1E}")
        return ReaderPositionStore.fingerprint(canonical)
    }

    private static func key(chapterID: String) -> String {
        "\(keyPrefix).\(chapterID)"
    }
}

private struct ReaderPositionRecord: Codable {
    let contentFingerprint: String
    let relativeOffset: Double
}

/// Persists a relative reading position only while the chapter body still
/// matches the saved content version. A revised body deliberately opens at
/// the top instead of guessing an obsolete character or array offset.
enum ReaderPositionStore {
    private static let keyPrefix = "linoi.reader-position"

    static func load(bookID: String, chapterID: String, text: String) -> Double? {
        guard
            let data = UserDefaults.standard.data(forKey: key(bookID: bookID, chapterID: chapterID)),
            let record = try? JSONDecoder().decode(ReaderPositionRecord.self, from: data),
            record.contentFingerprint == fingerprint(text),
            record.relativeOffset.isFinite
        else {
            return nil
        }
        return min(max(record.relativeOffset, 0), 1)
    }

    static func save(
        bookID: String,
        chapterID: String,
        text: String,
        relativeOffset: Double
    ) {
        guard relativeOffset.isFinite else { return }
        let record = ReaderPositionRecord(
            contentFingerprint: fingerprint(text),
            relativeOffset: min(max(relativeOffset, 0), 1)
        )
        guard let data = try? JSONEncoder().encode(record) else { return }
        UserDefaults.standard.set(data, forKey: key(bookID: bookID, chapterID: chapterID))
    }

    static func fingerprint(_ text: String) -> String {
        var hash: UInt64 = 1_469_598_103_934_665_603
        for byte in text.utf8 {
            hash ^= UInt64(byte)
            hash &*= 1_099_511_628_211
        }
        return String(hash, radix: 16)
    }

    private static func key(bookID: String, chapterID: String) -> String {
        "\(keyPrefix).\(bookID).\(chapterID)"
    }
}
