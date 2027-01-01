import Foundation

/// Optional guidance only; never inserted into or validated as the author's Bible.
enum V2BibleWritingHint {
    static let text = """
    可参考以下格式，也可以自由填写：

    一句话本章
    用一两句话说清本章发生什么。

    情节分点发展
    分点列出情节，按希望正文呈现的叙述顺序排列，不必按时间先后。

    收束边界
    本章写到哪里停，哪些发展暂不发生。
    """
}

/// The case order defines both the iOS tabs and their swipe pages.
enum V2DeskChapterFace: String, CaseIterable, Equatable, Sendable {
    case intent
    case manuscript
    case background
    case evidence

    var title: String {
        switch self {
        case .intent: "本章意图"
        case .manuscript: "正文"
        case .background: "本章背景"
        case .evidence: "证据"
        }
    }
}

/// iOS alone folds a fresh-generation action with existing prose into the
/// confirmed rewrite path. The shared Mac presentation remains unchanged.
enum V2IOSChapterInteractionPolicy {
    static func mergesPrimaryIntoRewrite(_ primary: V2DeskPrimaryAction, hasDraft: Bool) -> Bool {
        hasDraft && (primary == .generate || primary == .retryGeneration)
    }

    static func blocksChapterMutation(phase: ChapterWritingPhase, saving: Bool, checking: Bool) -> Bool {
        ChapterEditingPolicy.blocksMutation(phase: phase, saving: saving, checking: checking)
    }

    static func saveTitle(state: ChapterSaveState, online: Bool) -> String? {
        switch state {
        case .synced, .savingLocally, .savingRemotely: return nil
        default: return online ? "保存" : "保存到本机"
        }
    }
}

enum V2DeskTone: Equatable, Sendable {
    case neutral
    case accent
    case success
    case warning
    case danger
    case stale
}

/// Shape communicates the meaning even where color is unavailable.
enum V2DeskMarkerKind: Equatable, Sendable {
    case solidDot
    case hollowRing
    case striped
    case hidden
}

struct V2DeskMarker: Equatable, Sendable {
    let kind: V2DeskMarkerKind
    let tone: V2DeskTone

    static let confirmed = V2DeskMarker(kind: .solidDot, tone: .success)
    static let notYetHappened = V2DeskMarker(kind: .hollowRing, tone: .accent)
    static let unreliable = V2DeskMarker(kind: .striped, tone: .stale)
}

enum V2DeskPrimaryAction: Equatable, Sendable {
    case generate
    case cancelGeneration
    case rerunChecker
    case openReaderBackground
    case accept
    case acceptWithWarning
    /// This is a deliberate creation command at the end of the book. Reading
    /// order is modelled separately by `V2DeskReadingOrder` and must never
    /// reuse a creation action.
    case startNewChapter
    case retryGeneration
    case refreshTaskStatus
    case openSettings
    case none

    var title: String {
        switch self {
        case .generate: "生成正文"
        case .cancelGeneration: "取消任务"
        case .rerunChecker: "重新复查"
        case .openReaderBackground: "查看本章背景"
        case .accept: "接受并定稿"
        case .acceptWithWarning: "仍然定稿"
        case .startNewChapter: "开始新一章"
        case .retryGeneration: "重试"
        case .refreshTaskStatus: "刷新任务状态"
        case .openSettings: "去设置"
        case .none: ""
        }
    }

    var requiresConfirmation: Bool {
        self == .acceptWithWarning
    }

    /// Settings is local navigation. Every other action reaches the server,
    /// so offline state disables it consistently across both platforms.
    var requiresNetwork: Bool {
        switch self {
        case .openSettings, .none: false
        default: true
        }
    }
}

/// The only possible forward moves from a reader. The existing chapter cases
/// are navigation; only the final case may create a chapter.
enum V2DeskReadingNextStep: Equatable, Sendable {
    case read(ChapterSummary)
    case write(ChapterSummary)
    case startNewChapter
}

/// Pure reading-order policy shared by iOS and macOS. The caller supplies the
/// chapter list it currently has; this policy deliberately does not infer a
/// missing current chapter as permission to create a new one.
enum V2DeskReadingOrder {
    static func next(after chapterID: String, in chapters: [ChapterSummary]) -> V2DeskReadingNextStep? {
        let ordered = orderedChapters(chapters)
        guard let currentIndex = ordered.firstIndex(where: { $0.id == chapterID }) else { return nil }
        let nextIndex = ordered.index(after: currentIndex)
        guard nextIndex < ordered.endIndex else { return .startNewChapter }

        let next = ordered[nextIndex]
        return next.status == "finalized" ? .read(next) : .write(next)
    }

    /// Backward navigation always stays within existing chapters and never
    /// creates a chapter, even when the source list is stale or incomplete.
    static func previous(after chapterID: String, in chapters: [ChapterSummary]) -> ChapterSummary? {
        let ordered = orderedChapters(chapters)
        guard let currentIndex = ordered.firstIndex(where: { $0.id == chapterID }), currentIndex > ordered.startIndex else {
            return nil
        }
        return ordered[ordered.index(before: currentIndex)]
    }

    private static func orderedChapters(_ chapters: [ChapterSummary]) -> [ChapterSummary] {
        chapters.sorted {
            if $0.index != $1.index { return $0.index < $1.index }
            return $0.id < $1.id
        }
    }
}

enum V2DeskBannerKind: Equatable, Sendable {
    case writing
    case checking
    case accepting
    case proseUpdated
    case cancelled
    case generationFailed
    case checkerUnavailable
    case localSaveNeedsAttention
    case connectionInterrupted
}

struct V2DeskTaskBanner: Equatable, Sendable {
    let kind: V2DeskBannerKind
    let tone: V2DeskTone
    let text: String
    /// Banner actions are compact secondary affordances. If this equals the
    /// bottom `primaryAction`, platforms must render it in only one location.
    let action: V2DeskPrimaryAction?
    var detail: String? = nil
}

enum V2DeskCheckerVerdict: Equatable, Sendable {
    case passed
    case suspect
    case violation
    case unavailable

    init(_ raw: String?) {
        switch raw {
        case "passed": self = .passed
        case "suspect": self = .suspect
        case "violation": self = .violation
        default: self = .unavailable
        }
    }
}

enum V2DeskCheckerStatus: Equatable, Sendable {
    case unchecked, checking, passed, issues(Int), unavailable, draftChanged, inputsChanged

    var title: String {
        switch self {
        case .unchecked: "检查正文"
        case .checking: "正在检查…"
        case .passed: "检查通过"
        case .issues(let count): count > 0 ? "发现 \(count) 个疑点 · 查看" : "有审稿疑点 · 查看"
        case .unavailable: "检查未完成 · 重试"
        case .draftChanged: "正文已改 · 复查"
        case .inputsChanged: "资料已改 · 复查"
        }
    }
}

struct V2DeskEvidenceItem: Identifiable, Equatable, Sendable {
    let id: String
    let kind: String
    let draftEvidence: String
    let bibleEvidence: String
    let sourceKind: String
    let sourceEvidence: String
    let reason: String
    var kindLabel: String { CheckerIssue.label(for: kind) }

    init(_ issue: CheckerIssue) {
        id = issue.id
        kind = issue.kind
        draftEvidence = issue.draftEvidence
        bibleEvidence = issue.bibleEvidence
        sourceKind = issue.sourceKind
        sourceEvidence = issue.sourceEvidence
        reason = issue.reason
    }
}

/// Converts the public Checker source type into author-facing copy. Source
/// IDs deliberately have no presentation here: they are wire identifiers,
/// not evidence an author can act on.
enum CheckerEvidenceSourcePresentation {
    static func label(for sourceKind: String) -> String? {
        switch sourceKind {
        case "bible": return "本章意图"
        case "world", "world_setting": return "世界观"
        case "character", "character_card": return "人物卡"
        case "prior_state", "chapter_state": return "章前状态"
        case "history", "memory": return "历史记忆"
        case "draft", "manuscript": return "正文"
        case "authorization", "character_authorization": return "人物授权"
        default: return nil
        }
    }
}

enum V2DeskEvidenceState: Equatable, Sendable {
    case none
    case current(verdict: V2DeskCheckerVerdict, issues: [V2DeskEvidenceItem])
    /// A local historical snapshot can explain what changed but never enables
    /// acceptance. Sentence marking is exposed only when there is a real,
    /// deterministic local baseline.
    case stale(
        verdict: V2DeskCheckerVerdict,
        issues: [V2DeskEvidenceItem],
        canMarkChangedSentences: Bool
    )
    case unavailable

    var isCurrent: Bool {
        if case .current = self { return true }
        return false
    }
}

enum V2DeskChapterState: Equatable, Sendable {
    case empty
    case drafting
    case generating
    case checked
    case needsRecheck
    case accepted
    case failed
}

/// Secondary chapter-scope commands. Deliberately excluded from
/// `primaryAction`: v2.0.1 collapsed the primary chain to review → accept,
/// and rewrite/delete must never compete with it for that slot.
struct V2DeskChapterCommands: Equatable, Sendable {
    let canRewrite: Bool
    let canDelete: Bool
}

/// Pure last-chapter policy shared by iOS and macOS so neither platform
/// computes "is this the last chapter" on its own.
enum V2DeskChapterPosition {
    /// An empty list, or an id absent from it, always returns `false`: if it
    /// cannot be proven last, the delete command must not be offered.
    static func isLastChapter(_ chapterID: String?, in chapters: [ChapterSummary]) -> Bool {
        guard let chapterID, let maxIndex = chapters.map(\.index).max() else { return false }
        guard let chapter = chapters.first(where: { $0.id == chapterID }) else { return false }
        return chapter.index == maxIndex
    }
}

enum V2DeskRewriteConfirmation {
    static let title = "重新生成正文？"
    static let message = "新稿通过程序校验后替换当前正文。取消或生成失败时保留原稿。"
}

enum V2DeskReopenConfirmation {
    static let title = "重新编辑本章？"

    static func message(hasLaterChapters: Bool) -> String {
        let base = "保留正文并恢复为草稿。"
        return hasLaterChapters ? base + "后续章节的背景可能需要更新。" : base
    }
}

/// Confirmation copy for "删除这一章". The body is static because the outcome
/// is unconditional: every author-owned field on the chapter is removed, so
/// there is no partial-loss variant left to describe.
enum V2DeskDeleteConfirmation {
    static let title = "删除这一章？"
    static let message = "这一章的正文、Bible、标题、参考人物关联与备注会一起删除。此操作无法撤销。"
}

/// A deliberately narrow, read-only bridge. Platform views assemble it from
/// the existing ChapterEditorStore; this layer neither owns a store nor starts
/// requests, so it cannot drift from the backend task contract.
struct V2DeskEditorSource {
    let chapter: Chapter?
    let writingPhase: ChapterWritingPhase
    let checkerResult: CheckerResult?
    let checkerAppliesToVisibleDraft: Bool
    let checkerRefreshing: Bool
    let staleCheckedSnapshot: CheckedDraftSnapshot?
    let saveState: ChapterSaveState
    let connectionInterrupted: Bool
    /// A stopped or retrying local job monitor. The backend job itself is not
    /// inferred failed from this value.
    let taskMonitoringMessage: String?
    /// A `/check` preflight that contains only server-overridable length
    /// rules. It enables one explicitly confirmed accept, never a default
    /// bypass or a character-attribution override.
    let preflightAcceptanceMessage: String?
    let checkerTarget: String?
    let taskKind: String?
    let canCancelJob: Bool
    /// Computed by each platform from its own `workspace.chapters` via
    /// `V2DeskChapterPosition.isLastChapter` — never derived in here.
    ///
    /// Deliberately has no default. A default of `false` would compile at a
    /// call site that forgot it and silently withhold the delete action
    /// forever, which is exactly how the chapter actions went missing in the
    /// v2 rewrite. Every construction site must state its answer, even the
    /// ones that only read `evidence` and never look at `commands`.
    let isLastChapterInBook: Bool

    init(
        chapter: Chapter?,
        writingPhase: ChapterWritingPhase,
        checkerResult: CheckerResult?,
        checkerAppliesToVisibleDraft: Bool,
        checkerRefreshing: Bool,
        staleCheckedSnapshot: CheckedDraftSnapshot?,
        saveState: ChapterSaveState,
        connectionInterrupted: Bool,
        taskMonitoringMessage: String? = nil,
        preflightAcceptanceMessage: String? = nil,
        checkerTarget: String? = nil,
        taskKind: String? = nil,
        canCancelJob: Bool = true,
        isLastChapterInBook: Bool
    ) {
        self.chapter = chapter
        self.writingPhase = writingPhase
        self.checkerResult = checkerResult
        self.checkerAppliesToVisibleDraft = checkerAppliesToVisibleDraft
        self.checkerRefreshing = checkerRefreshing
        self.staleCheckedSnapshot = staleCheckedSnapshot
        self.saveState = saveState
        self.connectionInterrupted = connectionInterrupted
        self.taskMonitoringMessage = taskMonitoringMessage
        self.preflightAcceptanceMessage = preflightAcceptanceMessage
        self.checkerTarget = checkerTarget
        self.taskKind = taskKind
        self.canCancelJob = canCancelJob
        self.isLastChapterInBook = isLastChapterInBook
    }
}

struct V2DeskSnapshot: Equatable, Sendable {
    let chapterID: String?
    let title: String
    let characterCount: Int
    let chapterState: V2DeskChapterState
    let marker: V2DeskMarker
    let primaryAction: V2DeskPrimaryAction
    /// Secondary commands (rewrite/delete). Must never be read as an
    /// alternative to `primaryAction`, and must never influence it.
    let commands: V2DeskChapterCommands
    let taskBanner: V2DeskTaskBanner?
    let evidence: V2DeskEvidenceState
    let checkerStatus: V2DeskCheckerStatus
    let isBodyReadOnly: Bool
    /// Writing remains editable while the server job runs, per the current
    /// client/backend contract. A later result must still pass the ownership
    /// guard before it can replace this body.
    let isBodyEditableWhileGenerating: Bool
    /// A content concern, never a command to open a panel. macOS and iOS keep
    /// the actual panel/page selection locally under author control.
    let contextNeedsAttention: Bool
    let showsUnsavedLocalDraft: Bool
}

enum V2DeskPresentation {
    static func make(_ source: V2DeskEditorSource) -> V2DeskSnapshot {
        let chapter = source.chapter
        let hasDraft = !(chapter?.draftText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true)
        let isAccepted = chapter?.status == "finalized"
        let currentVerdict = V2DeskCheckerVerdict(source.checkerResult?.displayVerdict)
        let hasCurrentChecker = source.checkerAppliesToVisibleDraft
            && source.checkerResult?.hasConcreteVerdict == true
        let hasUnavailableCurrentChecker = source.checkerAppliesToVisibleDraft
            && source.checkerResult != nil
            && source.checkerResult?.hasConcreteVerdict == false
            && !source.checkerRefreshing
        let hasStaleSnapshot = CheckerSnapshotPresentationPolicy.shouldShowStaleSnapshot(
            hasConcreteSnapshot: source.staleCheckedSnapshot?.checkerResult.hasConcreteVerdict == true,
            checkerAppliesToVisibleDraft: source.checkerAppliesToVisibleDraft,
            currentCheckerResult: source.checkerResult
        )
        let evidence = makeEvidence(
            source: source,
            hasCurrentChecker: hasCurrentChecker,
            hasStaleSnapshot: hasStaleSnapshot,
            hasUnavailableCurrentChecker: hasUnavailableCurrentChecker
        )
        let primaryAction = makePrimaryAction(
            source: source,
            hasDraft: hasDraft,
            isAccepted: isAccepted,
            hasCurrentChecker: hasCurrentChecker,
            currentVerdict: currentVerdict
        )
        let commands = makeCommands(source: source, hasDraft: hasDraft)
        let taskBanner = makeBanner(
            source: source,
            hasDraft: hasDraft,
            hasUnavailableCurrentChecker: hasUnavailableCurrentChecker
        )
        let chapterState = makeChapterState(
            source: source,
            hasDraft: hasDraft,
            isAccepted: isAccepted,
            hasCurrentChecker: hasCurrentChecker,
            currentVerdict: currentVerdict,
            hasStaleSnapshot: hasStaleSnapshot
        )

        return V2DeskSnapshot(
            chapterID: chapter?.id,
            title: chapter?.title ?? "",
            characterCount: chapter?.draftText.filter { !$0.isWhitespace }.count ?? 0,
            chapterState: chapterState,
            marker: marker(for: chapterState),
            primaryAction: primaryAction,
            commands: commands,
            taskBanner: taskBanner,
            evidence: evidence,
            checkerStatus: makeCheckerStatus(source: source, evidence: evidence, hasDraft: hasDraft),
            isBodyReadOnly: isAccepted,
            isBodyEditableWhileGenerating: false,
            contextNeedsAttention: (chapter?.userPrompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true)
                || hasCurrentChecker
                || hasStaleSnapshot,
            showsUnsavedLocalDraft: isUnsaved(source.saveState)
        )
    }

    private static func makeEvidence(
        source: V2DeskEditorSource,
        hasCurrentChecker: Bool,
        hasStaleSnapshot: Bool,
        hasUnavailableCurrentChecker: Bool
    ) -> V2DeskEvidenceState {
        if hasCurrentChecker, let result = source.checkerResult {
            return .current(
                verdict: V2DeskCheckerVerdict(result.displayVerdict),
                issues: (result.issues ?? []).map(V2DeskEvidenceItem.init)
            )
        }
        if hasStaleSnapshot, let snapshot = source.staleCheckedSnapshot {
            let hasProvableDiff = !CheckedDraftSentenceDiff.changedRanges(
                previous: snapshot.draftText,
                current: source.chapter?.draftText ?? ""
            ).isEmpty
            return .stale(
                verdict: V2DeskCheckerVerdict(snapshot.checkerResult.displayVerdict),
                issues: (snapshot.checkerResult.issues ?? []).map(V2DeskEvidenceItem.init),
                canMarkChangedSentences: hasProvableDiff
            )
        }
        if source.checkerRefreshing || hasUnavailableCurrentChecker { return .unavailable }
        return .none
    }

    private static func makeCheckerStatus(
        source: V2DeskEditorSource, evidence: V2DeskEvidenceState, hasDraft: Bool
    ) -> V2DeskCheckerStatus {
        guard hasDraft else { return .unchecked }
        if source.checkerRefreshing || source.writingPhase == .checking { return .checking }
        if case .failed(_, _, .bibleChecking) = source.writingPhase,
           source.checkerTarget == "visible_draft" { return .unavailable }
        if source.checkerAppliesToVisibleDraft && source.checkerResult?.hasConcreteVerdict == false {
            return .unavailable
        }
        switch evidence {
        case .current(.passed, _): return .passed
        case .current(_, let issues): return .issues(issues.count)
        case .stale:
            return source.staleCheckedSnapshot?.draftText == source.chapter?.draftText ? .inputsChanged : .draftChanged
        case .unavailable: return .unavailable
        case .none: return source.checkerResult?.status == "stale" ? .inputsChanged : .unchecked
        }
    }

    private static func makePrimaryAction(
        source: V2DeskEditorSource,
        hasDraft: Bool,
        isAccepted: Bool,
        hasCurrentChecker: Bool,
        currentVerdict: V2DeskCheckerVerdict
    ) -> V2DeskPrimaryAction {
        if source.writingPhase.isGenerating { return source.canCancelJob ? .cancelGeneration : .none }
        if source.writingPhase.isActive || source.checkerRefreshing { return .none }
        if case .failed(let code, _, let stage) = source.writingPhase {
            if code == "reader_background_required" || source.taskKind == "reader" && !needsSettings(code) {
                return .openReaderBackground
            }
            if needsSettings(code) { return .openSettings }
            if source.checkerTarget == "visible_draft",
               stage == .bibleChecking || code == "checker_start_unconfirmed" { return .rerunChecker }
            if stage == nil { return .refreshTaskStatus }
            if stage == .acceptance {
                switch code {
                case "checker_override_required": return .acceptWithWarning
                default: return .none
                }
            }
            return .retryGeneration
        }
        if case .cancelled = source.writingPhase {
            if source.taskKind == "reader" { return .openReaderBackground }
            if source.writingPhase.currentStage == .bibleChecking && source.checkerTarget == "visible_draft" {
                return .rerunChecker
            }
            if !isAccepted { return .generate }
        }
        if isAccepted { return .startNewChapter }
        if source.checkerRefreshing { return .none }
        guard hasDraft else { return .generate }
        if source.preflightAcceptanceMessage != nil { return .acceptWithWarning }
        guard hasCurrentChecker else { return .rerunChecker }
        switch currentVerdict {
        case .passed: return .accept
        case .suspect, .violation: return .acceptWithWarning
        case .unavailable: return .rerunChecker
        }
    }

    /// A finalized chapter must be explicitly reopened before generation.
    private static func makeCommands(
        source: V2DeskEditorSource,
        hasDraft: Bool
    ) -> V2DeskChapterCommands {
        let saving = source.saveState == .savingLocally || source.saveState == .savingRemotely
        let mayChange = !source.connectionInterrupted && !ChapterEditingPolicy.blocksMutation(
            phase: source.writingPhase, saving: saving, checking: source.checkerRefreshing
        )
        return V2DeskChapterCommands(
            canRewrite: mayChange && ChapterEditingPolicy.canEdit(source.chapter) && hasDraft,
            canDelete: mayChange && source.chapter != nil && source.isLastChapterInBook
        )
    }

    private static func makeBanner(
        source: V2DeskEditorSource,
        hasDraft: Bool,
        hasUnavailableCurrentChecker: Bool
    ) -> V2DeskTaskBanner? {
        if source.connectionInterrupted {
            return V2DeskTaskBanner(
                kind: .connectionInterrupted,
                tone: .warning,
                text: source.writingPhase.currentStage == .acceptance
                    ? "接受结果暂未确认，正文仍保留在这里"
                    : "任务状态暂未确认，正文仍保留在这里",
                action: .refreshTaskStatus,
                detail: source.taskMonitoringMessage
            )
        }
        if case .accepting = source.writingPhase {
            return V2DeskTaskBanner(kind: .accepting, tone: .accent, text: "正在确认接受正文", action: nil)
        }
        if case .checking = source.writingPhase {
            return V2DeskTaskBanner(kind: .checking, tone: .accent, text: "正在审阅当前正文", action: nil)
        }
        if source.writingPhase.isGenerating {
            return V2DeskTaskBanner(
                kind: .writing, tone: .accent, text: source.writingPhase.label ?? "正在写这一章",
                action: source.canCancelJob ? .cancelGeneration : nil
            )
        }
        if source.checkerRefreshing {
            return V2DeskTaskBanner(kind: .checking, tone: .accent, text: "正在复查这一章", action: nil)
        }
        if let message = source.preflightAcceptanceMessage {
            return V2DeskTaskBanner(
                kind: .checkerUnavailable,
                tone: .warning,
                text: "正文较短，需要明确确认后接受",
                action: .acceptWithWarning,
                detail: message
            )
        }
        if case .cancelled = source.writingPhase {
            let visibleCheck = source.writingPhase.currentStage == .bibleChecking
                && source.checkerTarget == "visible_draft"
            let isReader = source.taskKind == "reader"
            return V2DeskTaskBanner(
                kind: .cancelled, tone: .neutral,
                text: isReader ? "已取消背景刷新" : "已取消，当前正文已保留",
                action: isReader ? .openReaderBackground : (visibleCheck ? .rerunChecker : .generate)
            )
        }
        if case .failed(let code, let message, let stage) = source.writingPhase {
            if code == "reader_background_required" {
                return V2DeskTaskBanner(kind: .checkerUnavailable, tone: .warning,
                    text: "复查前请先刷新本章背景", action: .openReaderBackground, detail: message)
            }
            if needsSettings(code) {
                return V2DeskTaskBanner(kind: .generationFailed, tone: .danger,
                    text: "模型配置需要处理", action: .openSettings, detail: message)
            }
            if source.taskKind == "reader" {
                return V2DeskTaskBanner(kind: .generationFailed, tone: .warning,
                    text: "前文背景整理未完成", action: .openReaderBackground, detail: message)
            }
            if stage == nil {
                let knownStep = ["保存结果", "任务准备"].first { message.hasPrefix($0) }
                return V2DeskTaskBanner(kind: .connectionInterrupted, tone: .warning,
                    text: knownStep.map { "\($0)未完成，结果尚待确认" }
                        ?? (code == "checker_start_unconfirmed" ? "复查是否启动尚未确认" : "任务中断，尚不清楚停在哪一步"),
                    action: .refreshTaskStatus, detail: message)
            }
            if stage == .acceptance {
                let action: V2DeskPrimaryAction?
                switch code {
                case "checker_override_required": action = .acceptWithWarning
                default: action = nil
                }
                return V2DeskTaskBanner(kind: .generationFailed, tone: .danger,
                    text: "接受正文未完成", action: action, detail: message)
            }
            if stage == .bibleChecking && source.checkerTarget == "visible_draft" {
                return V2DeskTaskBanner(kind: .checkerUnavailable, tone: .warning,
                    text: "审稿未形成结论，当前正文已保留", action: .rerunChecker, detail: message)
            }
            return V2DeskTaskBanner(kind: .generationFailed, tone: .danger,
                text: "\(stage?.label ?? "任务")未完成" + (hasDraft ? "，当前正文已保留" : ""),
                action: .retryGeneration, detail: message)
        }
        if hasUnavailableCurrentChecker {
            let detail = source.checkerResult.map { LinoErrorPresenter.present(checkerUnavailable: $0).message }
            return V2DeskTaskBanner(
                kind: .checkerUnavailable,
                tone: .warning,
                text: "这次没能检查",
                action: .rerunChecker,
                detail: detail
            )
        }
        if source.checkerAppliesToVisibleDraft,
           let result = source.checkerResult,
           ["suspect", "violation"].contains(result.displayVerdict) {
            return V2DeskTaskBanner(
                kind: .checkerUnavailable, tone: .warning, text: "审稿发现需要处理的问题",
                action: .rerunChecker, detail: result.issues?.first?.reason
            )
        }
        return nil
    }

    private static func makeChapterState(
        source: V2DeskEditorSource,
        hasDraft: Bool,
        isAccepted: Bool,
        hasCurrentChecker: Bool,
        currentVerdict: V2DeskCheckerVerdict,
        hasStaleSnapshot: Bool
    ) -> V2DeskChapterState {
        if source.writingPhase.isGenerating { return .generating }
        if isAccepted { return .accepted }
        if source.writingPhase.isFailed { return .failed }
        if hasStaleSnapshot { return .needsRecheck }
        if hasCurrentChecker, currentVerdict == .passed { return .checked }
        return hasDraft ? .drafting : .empty
    }

    private static func marker(for state: V2DeskChapterState) -> V2DeskMarker {
        switch state {
        case .accepted: return .confirmed
        case .empty, .drafting, .checked, .generating: return .notYetHappened
        case .needsRecheck: return .unreliable
        case .failed: return V2DeskMarker(kind: .solidDot, tone: .danger)
        }
    }

    private static func needsSettings(_ code: String?) -> Bool {
        LinoErrorPresenter.requiresModelSettings(code)
    }


    private static func isUnsaved(_ state: ChapterSaveState) -> Bool {
        switch state {
        case .synced: false
        case .unsaved, .savingLocally, .localDraft, .localSaveFailed, .restoredLocalDraft,
             .savingRemotely, .remoteSaveFailed: true
        }
    }
}
