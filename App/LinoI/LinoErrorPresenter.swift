import Foundation

/// Central, pure-function Chinese error presenter shared by the iOS and
/// macOS targets (one change here reaches both apps). Every backend error
/// `code` (job failures, 409 preflight/concurrency detail) and every local
/// `APIError` case funnels through here so the two apps render identical,
/// "glance and locate" copy: which stage failed, which model, why, the raw
/// upstream detail when we have one, and what to do next.
///
/// Template: `{环节}（{模型}）{原因}：{upstream 原文}——{建议} [code]`. Any piece
/// that isn't available is dropped rather than shown blank (no model → no
/// parens; no upstream detail → no colon segment). `upstreamReason` /
/// `blockReason` are always shown verbatim, never translated or merged into
/// a generic bucket — that would disguise a content-policy block or a real
/// upstream rejection as an ordinary failure, which the v1.2.3 hard
/// constraints explicitly forbid.
enum LinoErrorPresenter {

    /// Legacy records can contain internal English schema errors. Preserve
    /// readable author guidance, but never make that protocol the explanation.
    static func archiveValidationReason(_ message: String?) -> String {
        let text = (message ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        if text.contains("relationship fact must have exactly two participants") {
            return "人物关系记录未明确对应的两个人物"
        }
        let prose = text.replacingOccurrences(of: "Extractor", with: "记忆整理")
            .replacingOccurrences(of: "Bible", with: "本章剧情要求")
        if prose.isEmpty || prose.range(of: "[A-Za-z_]{2,}", options: .regularExpression) != nil {
            return "模型返回的记忆整理结果不完整或不一致，请重新整理"
        }
        return text
    }

    // MARK: - Public entry points

    /// Presents a terminal (`phase == "failed"`) `WriteJobStatus`. Reads
/// `errorCode` + `errorContext` for the environment/model/upstream
    /// pieces, and — for deterministic Writer validation failures — folds in the
    /// `unselected_character` violation's `names` so the message names the
    /// actual character(s) instead of a generic "validation failed".
    static func present(jobFailure status: WriteJobStatus, chapter: Chapter? = nil) -> (message: String, critical: Bool) {
        let code = status.errorCode
        let context = status.errorContext
        let entry = code.flatMap(tableEntry)
        let checkerProtocolFailure = ["checker_invalid_response", "checker_failed", "checker_start_failed", "checker_retry_start_failed", "checker_retry_failed"].contains(code)
        let preciseCheckerReason = checkerProtocolFailure ? checkerReason(context?.reasonCode) : nil
        let reason = annotate(
            reason: preciseCheckerReason ?? status.specificFailureReason ?? entry?.reason ?? status.errorMessage ?? "具体原因尚未确定",
            code: code,
            violations: status.violations
        )
        let base = compose(
            agentRole: context?.agentRole,
            modelName: context?.modelName,
            reason: reason,
            rawDetail: context?.upstreamReason ?? context?.blockReason,
            suggestion: nil,
            code: code,
            stageOverride: context?.failureStage.map {
                if $0 == "selecting_memory", context?.agentRole == "reader" || status.kind == "reader" {
                    return "整理前文背景"
                }
                return stageLabel($0) ?? "任务状态"
            }
        )
        let manuscriptState = context?.manuscriptState
            ?? (status.checkerTarget == "visible_draft" && status.chapter != nil ? "visible_draft" : nil)
            ?? (status.kind == "extract" && (status.chapter ?? chapter)?.status == "finalized" ? "accepted" : nil)
        let message = failureDetail(
            base: base,
            manuscriptState: manuscriptState,
            operation: status.kind,
            action: jobRecovery(for: status, chapter: chapter),
            identifier: status.jobId
        )
        return (message, isCritical(code: code, blockReason: context?.blockReason))
    }

    /// A manual `/check` returns HTTP 200 even when the model did not provide
    /// a usable conclusion. Present that state with the same safe model/error
    /// vocabulary as background jobs, without treating it as evidence.
    static func present(checkerUnavailable result: CheckerResult) -> (message: String, critical: Bool) {
        let code = result.errorCode
        let context = result.errorContext
        let entry = code.flatMap(tableEntry)
        let reported = result.errorMessage?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        // Pre-Build64 records may contain raw protocol terms (for example
        // `name_use`) in error_message.  That string is not a prose verdict
        // and is never useful repair guidance, so stable Checker protocol
        // codes deliberately take the safe presentation table instead.
        let protocolFailure = ["checker_invalid_response", "checker_failed", "checker_start_failed", "checker_retry_start_failed", "checker_retry_failed"].contains(code)
        let reason = protocolFailure
            ? (checkerReason(context?.reasonCode) ?? entry?.reason ?? "检查未能完成，尚未得到可用结论")
            : (reported.isEmpty ? (entry?.reason ?? "这次检查没有得到可用结论") : reported)
        let base = compose(
            agentRole: context?.agentRole ?? "checker",
            modelName: context?.modelName,
            reason: reason,
            rawDetail: context?.upstreamReason ?? context?.blockReason,
            suggestion: nil,
            code: code
        )
        let message = failureDetail(base: base, manuscriptState: context?.manuscriptState,
            operation: "check",
            action: "确认正文仍是当前版本后，重新检查当前正文", identifier: result.checkAttemptId)
        return (message, isCritical(code: code, blockReason: context?.blockReason))
    }

    /// Presents any thrown `Error`. Specialised for `APIError` (the only
    /// error type App code throws); anything else falls back to
    /// `localizedDescription` so a stray system error never crashes the
    /// toast pipeline.
    static func present(error: Error) -> (message: String, critical: Bool) {
        guard let apiError = error as? APIError else {
            if error is DecodingError {
                return ("服务器返回的数据与当前客户端不兼容，请确认后端已经升级后再试。", false)
            }
            return (error.localizedDescription, false)
        }
        switch apiError {
        case .notConfigured:
            return ("请先配置后端地址和 Bearer Token", false)
        case .badURL:
            return ("后端地址无效", false)
        case .transport(let description):
            let message = compose(
                agentRole: nil, modelName: nil,
                reason: "连接后端失败", rawDetail: description,
                suggestion: "请检查网络后重试", code: nil
            )
            return (message, false)
        case .sopFailure(let failure):
            let basic: (message: String, critical: Bool)
            if let code = failure.code {
                basic = presentValidation(code: code, message: failure.message,
                    names: failure.names, violations: failure.violations, preferReportedReason: true)
            } else if failure.statusCode >= 500 {
                // An unstructured server body can be a raw exception or
                // upstream text. Its location fields remain useful, but the
                // unverified body is not an author-facing explanation.
                basic = ("服务端处理失败，具体原因尚未确定", false)
            } else {
                basic = presentHTTP(statusCode: failure.statusCode, body: failure.message)
            }
            let stage = stageLabel(failure.failureStage)
            let base = stage == nil ? basic.message : "\(stage!)：\(basic.message)"
            return (failureDetail(base: base, manuscriptState: failure.manuscriptState,
                operation: failure.failureStage == "extracting" ? "extract" : failure.failureStage == "checking" ? "check" : nil,
                action: failure.failureStage == "accepting"
                    ? "先刷新当前章节与任务状态，确认是否已经接受；确认前不要重复接受"
                    : "请按当前章节提示处理后重试；若状态不明，先刷新任务状态",
                identifier: failure.requestID), basic.critical)
        case .http(let statusCode, let body):
            return presentHTTP(statusCode: statusCode, body: body)
        case .validation(_, let code, let message, let names, let violations):
            return presentValidation(code: code, message: message, names: names, violations: violations)
        case .writeConflict:
            return ("内容已在其他设备更新；本机修改已保留，请比较后决定。", true)
        }
    }

    /// Stable local classification for failures that happen before a job
    /// snapshot exists. This lets the persistent task card choose honest
    /// recovery UI without parsing the user-facing Chinese sentence.
    static func code(for error: Error) -> String? {
        guard let apiError = error as? APIError else { return nil }
        switch apiError {
        case .notConfigured:
            return "not_configured"
        case .badURL:
            return "bad_url"
        case .transport:
            return "transport"
        case .http(let statusCode, _):
            return [401, 403].contains(statusCode) ? "unauthorized" : "http_\(statusCode)"
        case .sopFailure(let failure):
            return failure.code ?? "http_\(failure.statusCode)"
        case .validation(_, let code, _, _, _):
            return code
        case .writeConflict:
            return "write_conflict"
        }
    }

    /// `runPolling`'s transient "still retrying" toast. Not a failure — kept
    /// here as a shared constant (rather than a literal at the call site) so
    /// iOS and macOS show byte-identical copy and any future wording change
    /// only happens once.
    static let connectionInterrupted = "与服务器的连接暂时中断，正在自动重试。"

    /// Configuration and credentials that the author can resolve from the
    /// model settings screen.  Kept here so all shared presentation paths use
    /// the same classification before a JobRun exists.
    static func requiresModelSettings(_ code: String?) -> Bool {
        [
            "not_configured",
            "bad_url",
            "unauthorized",
            "llm_profile_not_configured",
            "llm_profile_missing",
            "api_key_undecryptable",
            "reader_thinking_not_supported",
            "llm_context_length_exceeded",
        ].contains(code) || (code?.hasSuffix("_thinking_not_disableable") == true)
    }

    /// Checker transport/protocol execution failures are unavailable outcomes,
    /// never a verdict on the candidate's story content.
    static func isCheckerUnavailable(_ code: String?) -> Bool {
        [
            "checker_invalid_response",
            "checker_failed",
            "checker_start_failed",
            "checker_retry_start_failed",
            "checker_retry_failed",
            "interrupted",
        ].contains(code) || (code?.hasPrefix("llm_") == true)
    }

    /// Only stable server reason codes are translated. Unknown and historical
    /// `invalid_protocol` rows do not inherit a guessed citation diagnosis.
    static func checkerReason(_ code: String?) -> String? {
        switch code {
        case "draft_evidence_not_found":
            return "检查器引用的文字与正文原文不一致，尚未形成有效结论；这不代表文章违规"
        case "draft_evidence_missing":
            return "检查器没有给出必需的正文引文，尚未形成有效结论；这不代表文章违规"
        case "source_evidence_not_found":
            return "检查器引用的历史资料引文不一致，尚未形成有效结论；这不代表文章违规"
        case "source_not_found":
            return "检查器引用了不存在或不适用的资料，尚未形成有效结论；这不代表文章违规"
        case "uncertain_state_source":
            return "检查器把待确认的历史状态当成确定矛盾，尚未形成有效结论；这不代表文章违规"
        case "bible_evidence_not_found", "empty_bible_cited":
            return "检查器没有正确引用本章剧情要求，尚未形成有效结论；这不代表文章违规"
        case "non_bible_evidence", "missing_requirement_source", "missing_requirement_draft_evidence":
            return "检查器关于本章要求的举证方式无效，尚未形成有效结论；这不代表文章违规"
        case "invalid_top_level", "invalid_issue_fields", "invalid_issue_values", "invalid_verdict_issues":
            return "检查器返回的结果缺少必要内容或前后矛盾，尚未形成有效结论；这不代表文章违规"
        case "invalid_name_use_row", "invalid_name_use_fields", "invalid_name_use_values",
             "unknown_group_id", "duplicate_group_id", "missing_group_id", "invalid_character_id":
            return "检查器没有完整处理人物辨别，尚未形成有效结论；这不代表文章违规"
        case "invalid_source_catalog", "invalid_name_catalog":
            return "程序提供给检查器的资料目录有误，尚未形成有效结论；请刷新任务后再试"
        case "invalid_response", "checker_execution_error":
            return "检查器执行时出现异常，尚未形成有效结论；这不代表文章违规"
        case "invalid_protocol":
            return "检查未能完成；旧记录没有保存具体失败规则，不能判断文章是否违规"
        case .some:
            return "检查未能完成；具体原因尚未确定，不能据此判断文章违规"
        case .none:
            return nil
        }
    }

    private static func stageLabel(_ stage: String?) -> String? {
        switch stage {
        case "preflight": return "任务准备"
        case "selecting_memory": return "整理前文背景"
        case "writing": return "写正文"
        case "validating": return "正文程序校验"
        case "checking": return "本章审稿"
        case "accepting": return "接受正文"
        case "extracting": return "整理记忆"
        case "persisting": return "保存结果"
        default: return nil
        }
    }

    private static func failureDetail(base: String, manuscriptState: String?, operation: String? = nil, action: String, identifier: String?) -> String {
        let state: String
        switch manuscriptState {
        case "unchanged": state = "当前正文未被替换"
        case "visible_draft", "visible_draft_retained", "draft_ready": state = "当前正文已保留"
        case "generated_candidate_retained": state = "生成稿已保留，当前正文未被替换"
        case "accepted":
            switch operation {
            case "extract": state = "正文已接受；仅记忆整理未完成"
            case "check": state = "正文已接受；本次检查未形成结论，已接受正文保持不变"
            default: state = "正文已接受；本次失败不撤销接受"
            }
        default: state = "正文状态尚不能确认，请刷新当前章节核实"
        }
        let safeID = identifier.flatMap { id -> String? in
            guard !id.isEmpty, id.count <= 128,
                  id.unicodeScalars.allSatisfy({ CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-_").contains($0) }) else { return nil }
            return id
        }
        return "\(base)\n正文状态：\(state)。\n下一步：\(action)。\n\(safeID.map { "服务端记录编号：\($0)" } ?? "未取得服务端记录编号")"
    }

    private static func jobRecovery(for status: WriteJobStatus, chapter: Chapter?) -> String {
        if status.outcomeCurrent != true { return "刷新当前任务状态，确认这条失败是否仍适用" }
        if status.errorCode == "reader_background_required" { return "请先刷新本章背景，再复查当前正文" }
        if status.checkerTarget == "visible_draft" {
            return "请重新复查当前正文"
        }
        if status.kind == "reader" { return "打开本章背景，处理原因后可重新刷新" }
        if status.kind == "extract" { return "可在本章背景查看已有的历史资料" }
        if status.kind == "write", ChapterJobFailureStage.resolve(status) != nil {
            return "按本章提示处理原因后，可重新生成"
        }
        return "刷新当前任务状态确认后再继续"
    }

    // MARK: - APIError specialisations

    /// The backend's non-structured 4xx/2-xx-adjacent detail strings: a
    /// plain string, not a `{code, message}` object, so there is no `code`
    /// to look up. `unauthorized`/known 404 nouns/the one 409 draft-text
    /// string get curated copy; 422 settings validation is already a
    /// complete, Chinese, actionable sentence and passes through unchanged;
    /// anything else falls back to the raw body untouched.
    private static func presentHTTP(statusCode: Int, body: String) -> (message: String, critical: Bool) {
        if [401, 403].contains(statusCode), let entry = tableEntry(for: "unauthorized") {
            let message = compose(
                agentRole: nil, modelName: nil,
                reason: entry.reason, rawDetail: nil,
                suggestion: entry.suggestion, code: "unauthorized"
            )
            return (message, isCritical(code: "unauthorized", blockReason: nil))
        }
        if statusCode == 404, let noun = notFoundNouns[body] {
            let message = compose(
                agentRole: nil, modelName: nil,
                reason: "\(noun)不存在，可能已被删除", rawDetail: nil,
                suggestion: "请刷新后重试", code: nil
            )
            return (message, false)
        }
        if statusCode == 404 {
            let normalized = body.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if normalized.isEmpty || normalized == "not found" || normalized == "404 not found" {
                return ("当前后端尚未提供这个功能，请先升级后端后再试。", false)
            }
        }
        if statusCode == 409, body == "chapter has no draft text" {
            let message = compose(
                agentRole: nil, modelName: nil,
                reason: "本章暂无正文", rawDetail: nil,
                suggestion: "请先生成或导入正文后再接受", code: nil
            )
            return (message, false)
        }
        if statusCode == 422 {
            return (body.isEmpty ? "HTTP 422" : body, false)
        }
        return (body.isEmpty ? "HTTP \(statusCode)" : body, false)
    }

    /// The backend's structured `{code, message, details.names}` 409s
    /// (preflight/concurrency) and the optional `test_profile` 502. `names`
    /// (when present) is appended the same way the old `APIError.
    /// errorDescription` did, so nothing regresses for callers that used to
    /// read that computed property directly.
    private static func presentValidation(code: String, message: String, names: [String], violations: [Violation], preferReportedReason: Bool = false) -> (message: String, critical: Bool) {
        let entry = tableEntry(for: code)
        let reported = message.trimmingCharacters(in: .whitespacesAndNewlines)
        var reason = preferReportedReason && !reported.isEmpty ? reported : (entry?.reason ?? message)
        // New servers already fold the safe violation summary into `message`.
        // Old ones do not, so append it once without duplicating either shape.
        let violationText = violations.compactMap { violation -> String? in
            let base = violation.message.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !base.isEmpty else { return nil }
            var text = base
            if let currentChars = violation.currentChars, !text.contains(String(currentChars)) {
                text += "（当前 \(currentChars) 字）"
            }
            if let violationNames = violation.names, !violationNames.isEmpty,
               !text.contains(violationNames.joined(separator: "、")) {
                text += "：\(violationNames.joined(separator: "、"))"
            }
            return text
        }.reduce(into: [String]()) { if !$0.contains($1) { $0.append($1) } }.joined(separator: "；")
        if !violationText.isEmpty, !reason.contains(violationText) {
            reason += "：\(violationText)"
        } else if !names.isEmpty, !reason.contains(names.joined(separator: "、")) {
            reason += "：\(names.joined(separator: "、"))"
        }
        let composed = compose(
            agentRole: nil, modelName: nil,
            reason: reason, rawDetail: nil,
            suggestion: entry?.suggestion, code: code
        )
        return (composed, isCritical(code: code, blockReason: nil))
    }

    // MARK: - Template composition

    private static func compose(
        agentRole: String?,
        modelName: String?,
        reason: String,
        rawDetail: String?,
        suggestion: String?,
        code: String?,
        stageOverride: String? = nil
    ) -> String {
        var text = stageOverride ?? sectionLabel(for: agentRole)
        if let modelName, !modelName.isEmpty {
            text += "（\(modelName)）"
        }
        text += " · " + reason
        if let rawDetail, !rawDetail.isEmpty {
            text += "：\(rawDetail)"
        }
        if let suggestion, !suggestion.isEmpty, !reason.hasSuffix(suggestion) {
            text += "——\(suggestion)"
        }
        if let code, !code.isEmpty {
            text += " [\(code)]"
        }
        return text
    }

    private static func sectionLabel(for agentRole: String?) -> String {
        switch agentRole {
        case "memory_selector": return "选记忆"
        case "reader": return "整理前文背景"
        case "writer": return "写正文"
        case "checker": return "本章审稿"
        case "reviser": return "旧版任务记录"
        case "extractor": return "提取归档"
        case "inspiration_creator": return "灵感创造师"
        default: return "App↔后端"
        }
    }

    /// Deterministic Writer validation failures can carry an
    /// `unselected_character` entry with a
    /// concrete `names` list, letting the message name the actual
    /// character(s) instead of stopping at "未通过程序校验".
    private static func annotate(reason: String, code: String?, violations: [Violation]?) -> String {
        guard ["revision_failed", "writer_validation_failed"].contains(code),
              let names = violations?.first(where: { $0.code == "unselected_character" })?.names,
              !names.isEmpty else { return reason }
        return "\(reason)，其中包含未获准人物：\(names.joined(separator: "、"))"
    }

    private static func interruptedSuggestion(for status: WriteJobStatus) -> String {
        switch ChapterJobFailureStage.resolve(status) {
        case .extraction:
            return "可在本章背景查看已有的历史资料"
        case .bibleChecking:
            return status.checkerTarget == "visible_draft" ? "请重新复查" : "请刷新当前章节后继续"
        case .memorySelection, .drafting, .deterministicValidation:
            return "请重新生成"
        case .completed, .acceptance, .none:
            return "请刷新任务状态确认后再继续"
        }
    }

    // MARK: - Criticality

    /// `llm_content_blocked` (content-policy block), validation exhaustion and
    /// `unauthorized` stay critical (manual dismiss, no auto-fade) — per the
    /// v1.2.3 hard constraint these must never blend into an ordinary,
    /// auto-dismissing failure toast. A `blockReason` implies a content
    /// block even if some future code path forgets to also set
    /// `llm_content_blocked`, so it is checked independently.
    private static let criticalCodes: Set<String> = [
        "llm_content_blocked", "revision_failed", "writer_validation_failed", "writer_expansion_failed", "unauthorized",
    ]

    private static func isCritical(code: String?, blockReason: String?) -> Bool {
        if let code, criticalCodes.contains(code) { return true }
        if blockReason != nil { return true }
        return false
    }

    // MARK: - Code → Chinese table

    private struct Entry {
        let reason: String
        let suggestion: String
    }

    /// Every backend error `code` this app can receive, enumerated once so
    /// nothing is translated ad hoc at the call site. Spot-checked against
    /// `grep -rn "code=" Backend/app` / `HTTPException(..., detail=...)` for
    /// completeness before shipping — see PROJECT_PLAN.md v1.2.3 块 B.
    private static func tableEntry(for code: String) -> Entry? {
        switch code {
        case "reader_background_required":
            return Entry(reason: "当前缺少适用的前文背景", suggestion: "请先在「本章背景」刷新，再复查正文")
        case "reader_history_incomplete":
            return Entry(reason: "Reader 未能完整取得前文定稿", suggestion: "请核对前文后刷新本章背景")
        case "llm_context_length_exceeded":
            return Entry(reason: "全部前文原文超出模型容量", suggestion: "请为 Reader 配置能完整容纳前文的模型")
        case "reader_thinking_not_supported":
            return Entry(reason: "当前 Reader 模型不支持深度思考", suggestion: "请在模型设置里选择支持深度思考的模型")
        // LLM / 上游（Agent 环节，agentRole 通常随 errorContext 一起到）
        case "llm_upstream_rejected":
            return Entry(reason: "上游拒绝了这次请求", suggestion: "请检查模型 Profile 配置，或稍后重试")
        case "llm_rate_limited":
            return Entry(reason: "请求被上游限流", suggestion: "请稍后重试")
        case "llm_upstream_unavailable":
            return Entry(reason: "上游服务暂时不可用", suggestion: "请稍后重试")
        case "llm_content_blocked":
            return Entry(reason: "内容被安全策略拦截，上游拒绝生成", suggestion: "请调整本章剧情或人物描写后重试")
        case "llm_empty_candidate":
            return Entry(reason: "上游未返回有效正文内容", suggestion: "请重试；若持续出现，请检查模型配置")
        case "llm_invalid_response":
            return Entry(reason: "上游返回的数据无法解析", suggestion: "请稍后重试；若持续出现，请联系模型服务商")
        case "llm_output_truncated":
            return Entry(reason: "模型输出被截断，本次任务未完成", suggestion: "请重试失败的环节")
        case "llm_transport":
            return Entry(reason: "连接模型服务失败", suggestion: "请检查网络后重试")
        case "llm_upstream_error":
            return Entry(reason: "上游请求处理失败", suggestion: "请重试；若持续出现，请检查模型配置")

        // 写作链 / 后端
        case "writer_minimum_failed":
            return Entry(reason: "Writer 两次完整写作后仍未达到最低篇幅", suggestion: "请补充本章剧情后重新生成")
        case "writer_validation_failed":
            return Entry(
                reason: "新正文未通过确定性校验",
                suggestion: "失败稿只在后端留档，正文区仍显示生成前草稿；调整人物后请重新生成"
            )
        case "memory_selection_invalid":
            return Entry(
                reason: "Memory Selector 两次都没有给出合格的精炼记忆",
                suggestion: "请重试；若持续出现，请调整 Memory Selector 人格或模型配置"
            )
        case "checker_invalid_response", "checker_failed", "checker_start_failed", "checker_retry_start_failed", "checker_retry_failed":
            return Entry(reason: "检查未能完成，尚未得到可用结论", suggestion: "请重新复查")
        case "checker_rejected":
            return Entry(
                reason: "Checker 未通过这份新正文",
                suggestion: "失败稿只在后端留档，正文区没有被替换；请调整 Bible、人物或模型后重新生成"
            )
        case "write_failed":
            return Entry(reason: "写作任务出现意外错误", suggestion: "请重试；若持续出现，请联系管理员")
        case "extract_failed":
            return Entry(reason: "提取任务出现意外错误", suggestion: "请重试；若持续出现，请联系管理员")
        case "archive_validation_failed":
            return Entry(reason: "正文已接受，但记忆归档未通过确定性校验", suggestion: "可直接重新归档，无需再次检查 Bible")
        case "archive_input_changed", "prior_state_changed":
            return Entry(reason: "正文或前置有效状态已变化，旧归档不再适用", suggestion: "正文仍保持已接受；请重新归档")
        case "archive_cancelled":
            return Entry(reason: "正文已接受，但记忆归档已取消", suggestion: "可直接重新归档")
        case "chapter_missing":
            return Entry(reason: "章节不存在，可能已被删除", suggestion: "请返回书架重新进入")
        case "interrupted":
            return Entry(reason: "服务重启，任务被中断", suggestion: "请重新生成")

        // 预检 / 并发（409 结构化 detail）
        case "chapter_finalized":
            // The reason must not prescribe a different route than the
            // suggestion: composed together they read as one sentence, and
            // "需先重新编辑" contradicted the 「重写本章」 the suggestion sends
            // the author to.
            return Entry(reason: "本章已完成，正文不能直接生成", suggestion: "请改用「重写本章」")
        case "chapter_not_last":
            return Entry(reason: "只能删除全书最后一章", suggestion: "请先删除它后面的章节，或改用「重写本章」")
        case "write_running":
            return Entry(reason: "写作正在进行中", suggestion: "请等待当前任务完成后再试")
        case "unselected_characters_in_bible":
            return Entry(reason: "本章剧情 Bible 出现了未选择人物", suggestion: "请勾选这些人物，或从 Bible 中移除相关描写")
        case "ambiguous_character_name":
            return Entry(reason: "同书存在无法区分的重名人物", suggestion: "请先为重名人物改名或补充区分信息")
        case "bible_empty":
            return Entry(reason: "本章剧情 Bible 不能为空", suggestion: "请先填写本章剧情 Bible")
        case "checker_override_required":
            return Entry(reason: "当前正文没有可用的 Bible 检查结论", suggestion: "请先重新复查；如需忽略检查，再明确选择仍然接受")
        case "checker_preflight_failed":
            return Entry(reason: "接受前的程序校验未通过", suggestion: "请按原因修正正文或人物后再接受")

        // violations 明细 code（拼进 revision_failed 的 detail；单独枚举以便任何
        // 按 code 查表的调用点复用同一口径）
        case "unselected_character":
            return Entry(reason: "正文含未获准人物", suggestion: "可豁免这些人物后重试，或修改人物设定")
        case "ambiguous_character":
            return Entry(reason: "正文含重名人物", suggestion: "请先为重名人物改名或补充区分信息")
        case "word_count":
            return Entry(reason: "正文未达到最低 4000 字", suggestion: "请补充本章剧情后重新生成")
        case "empty_body":
            return Entry(reason: "正文为空", suggestion: "请重新生成")
        case "length_truncated":
            return Entry(reason: "上游因长度限制截断了输出", suggestion: "请重新生成")

        // 本地合成（无后端 code=，由 401 纯串 detail 映射而来）
        case "unauthorized":
            return Entry(reason: "登录状态已失效或 Token 不正确", suggestion: "请到设置里重新填写 Token")

        default:
            return nil
        }
    }

    /// 404 plain-string details: `"\(noun) not found"` → the Chinese noun.
    /// All six span every 404 raised in `Backend/app/routers/*.py`.
    private static let notFoundNouns: [String: String] = [
        "book not found": "书籍",
        "chapter not found": "章节",
        "character not found": "人物",
        "profile not found": "模型 Profile",
        "agent role not found": "Agent 角色",
        "character event not found": "人物事件",
    ]
}
