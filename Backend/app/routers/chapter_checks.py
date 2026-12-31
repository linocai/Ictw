"""Manual checks and retries against the frozen writing input."""

from __future__ import annotations

import hashlib
import json
import logging
import time
from collections.abc import Callable

from fastapi import APIRouter, Depends, Header, HTTPException, Request
from sqlalchemy import func, select, update
from sqlalchemy.orm import Session

from app import db as database
from app.agents.checker import CheckerAgent
from app.db import get_db
from app.llm.base import LLMError
from app.llm.factory import get_checker_client
from app.models import Chapter, ChapterDraftCandidate, JobRun
from app.models.entities import utc_now, uuid_str
from app.routers.chapter_operations import (
    _begin_short_write_cas,
    _claim_chapter_operation,
    _memory_context_incomplete,
    _model_snapshot,
    _require_task_revision,
)
from app.routers.chapter_responses import (
    _candidate_checker_input_current,
    _candidate_matches_visible_draft,
    _checker_reason_from_run,
    _current_candidate,
    _is_retryable_checker_attempt,
    _job_status_from_run,
    _public_visible_checker_result,
    _retry_source_and_latest_attempt,
    _visible_checker_result,
    _visible_checker_retry_reason,
)
from app.schemas.chapter import (
    CheckerRunRequest,
    CheckerRetryRequest,
    CheckerRunRead,
    WriteJobStatus,
)
from app.services.audit import record_llm_call
from app.services.checker_validation import public_context_limitations
from app.services.content_revisions import require_matching_revision
from app.services.context import draft_fingerprint, nonspace_len
from app.services.personas import get_persona
from app.services.production_context import PRODUCTION_INPUT_V4
from app.services.write_jobs import (
    WriteJob,
    WriteJobConflict,
    _error_context,
    fail_unlaunched_job,
    write_registry,
)


router = APIRouter()


logger = logging.getLogger(__name__)


def get_lazy_checker_resolver(request: Request) -> Callable[[Session, str], object]:
    """Existing retry receipts remain readable after model configuration changes."""
    override = request.app.dependency_overrides.get(get_checker_client)
    if override is not None:
        return lambda _db, _chapter_id: override()
    return lambda session, chapter_id: get_checker_client(chapter_id=chapter_id, db=session)


def _next_candidate_attempt(db: Session, chapter_id: str) -> int:
    current_max = db.scalar(
        select(func.max(ChapterDraftCandidate.attempt)).where(ChapterDraftCandidate.chapter_id == chapter_id)
    )
    return int(current_max or 0) + 1


def _next_checker_attempt(db: Session, candidate_id: str) -> int:
    current_max = db.scalar(
        select(func.max(JobRun.attempt)).where(
            JobRun.kind == "check", JobRun.candidate_id == candidate_id,
        )
    )
    return int(current_max or 0) + 1


@router.post("/chapters/{chapter_id}/check", response_model=CheckerRunRead)
def rerun_checker(
    chapter_id: str,
    payload: CheckerRunRequest = CheckerRunRequest(),
    db: Session = Depends(get_db),
    _revision_checked: None = Depends(_require_task_revision),
    checker_client=Depends(get_checker_client),
) -> CheckerRunRead:
    """Run Checker without retaining a SQLite write transaction across I/O."""
    chapter = db.get(Chapter, chapter_id)
    if chapter is None:
        raise HTTPException(status_code=404, detail="chapter not found")
    if not chapter.draft_text.strip():
        raise HTTPException(
            status_code=409,
            detail={"code": "checker_preflight_failed", "message": "正文为空，不能进行内容检查"},
        )
    if write_registry.get_live(chapter.id) is not None:
        raise HTTPException(status_code=409, detail={"code": "write_running", "message": "当前任务正在进行"})
    from app.services.checker_validation import CheckerValidationError, checker_failure_diagnostics, validate_checker_result
    from app.services.production_context import freeze_manual_checker_input, is_frozen_input_current, production_readiness
    from app.services.context import checker_user_message

    readiness = production_readiness(db, chapter)
    if not readiness["is_complete"] and payload.acknowledged_context_token != readiness["context_token"]:
        raise _memory_context_incomplete(readiness)
    _claim_chapter_operation(db, chapter)
    draft_text = chapter.draft_text
    snapshot = freeze_manual_checker_input(db, chapter, draft_text)
    candidate = _current_candidate(db, chapter)
    retry_reason_code = _visible_checker_retry_reason(db, chapter, candidate, snapshot)
    if not _candidate_matches_visible_draft(chapter, candidate, draft_text):
        db.execute(
            update(ChapterDraftCandidate)
            .where(ChapterDraftCandidate.chapter_id == chapter.id)
            .values(is_current=False)
        )
        candidate = ChapterDraftCandidate(
            chapter_id=chapter.id,
            attempt=_next_candidate_attempt(db, chapter.id),
            draft_text=draft_text,
            non_whitespace_count=nonspace_len(draft_text),
            finish_reason="manual_edit",
            deterministic_violations=[],
            bible_sha256=hashlib.sha256(chapter.user_prompt.encode()).hexdigest(),
            draft_fingerprint=draft_fingerprint(chapter, draft_text),
            is_current=True,
        )
        db.add(candidate)
        db.flush()
    check_job_id = uuid_str()
    run = JobRun(
        id=check_job_id,
        chapter_id=chapter.id,
        kind="check",
        phase="checking",
        attempt=_next_checker_attempt(db, candidate.id),
        candidate_id=candidate.id,
        parent_job_id=None,
        input_snapshot=snapshot,
        input_fingerprint=snapshot["input_fingerprint"],
        context_limitations=snapshot["context_limitations"],
        bible_sha256=hashlib.sha256(chapter.user_prompt.encode()).hexdigest(),
        draft_fingerprint=candidate.draft_fingerprint,
        chapter_write_generation=chapter.write_generation,
        model_binding_snapshot={"checker": _model_snapshot(checker_client)},
    )
    candidate.checker_input_snapshot = snapshot
    candidate.checker_input_fingerprint = snapshot["input_fingerprint"]
    candidate.latest_checker_attempt_id = check_job_id
    candidate.checker_result = None
    db.add(run)
    # All ORM-backed data must become a pure prompt/persona before releasing
    # the transaction.  The model invocation below must not lazily reopen a
    # SQLite read transaction through expired ORM attributes.
    candidate_id = candidate.id
    candidate_fingerprint = candidate.draft_fingerprint or ""
    checker_persona = get_persona(db, "checker", book_id=chapter.book_id)
    checker_message = checker_user_message(
        chapter,
        draft_text,
        snapshot["bible"],
        reference_context=snapshot["reference_context"],
        source_catalog=snapshot["source_catalog"],
        name_hits=snapshot["name_hits"],
        name_groups=snapshot.get("name_groups"),
        name_candidate_groups=snapshot.get("name_candidate_groups"),
        retry_reason_code=retry_reason_code,
    )
    # Build62 still calls this synchronous endpoint.  It must nevertheless
    # reserve the same chapter ownership slot as `/check/start`; otherwise a
    # second synchronous request could overlap its model call.
    legacy_job = WriteJob(
        chapter_id=chapter.id,
        job_id=check_job_id,
        kind="check",
        checker=CheckerAgent(checker_client, checker_persona),
        checker_snapshot=snapshot,
        checker_candidate_id=candidate_id,
        checker_draft_text=draft_text,
        checker_draft_fingerprint=candidate_fingerprint,
        checker_user_message=checker_message,
        chapter_write_generation=chapter.write_generation,
    )
    try:
        write_registry.reserve(legacy_job)
    except WriteJobConflict:
        db.rollback()
        raise HTTPException(status_code=409, detail={"code": "write_running", "message": "当前任务正在进行"})
    try:
        db.commit()  # release the candidate write before waiting for the model
    except Exception:
        legacy_job.mark_terminal("failed")
        raise

    started_at = time.monotonic()
    error_code: str | None = None
    upstream_reason: str | None = None
    try:
        agent = legacy_job.checker
        assert agent is not None
        raw = agent.check(checker_message)
        checker_result = validate_checker_result(raw, snapshot, check_attempt_id=check_job_id)
        checker_result["draft_fingerprint"] = candidate_fingerprint
    except Exception as exc:
        if isinstance(exc, (CheckerValidationError, ValueError, TypeError)):
            diagnostics = checker_failure_diagnostics(exc)
            logger.warning(
                "checker_validation_failed job_id=%s stage=checking reason_code=%s diagnostics=%s exception_type=%s",
                check_job_id, diagnostics["reason_code"],
                json.dumps(diagnostics, ensure_ascii=False, sort_keys=True), type(exc).__name__,
            )
        else:
            logger.warning("checker_execution_failed job_id=%s stage=checking exception_type=%s", check_job_id, type(exc).__name__)
        checker_result = _manual_checker_failure(
            exc,
            checker_client,
            candidate_fingerprint,
            snapshot,
            check_job_id,
        )
        error_code = checker_result["error_code"]
        upstream_reason = checker_result["error_context"].get("upstream_reason")
    # This result is returned directly by /check (rather than through the job
    # read-model), so translate the frozen internal limitation rows here too.
    # Swift intentionally decodes this field with the readiness limitation
    # shape shared by job status.
    checker_result["context_limitations"] = public_context_limitations(
        snapshot["context_limitations"]
    )
    duration_ms = int((time.monotonic() - started_at) * 1000)

    # Reopen a short independent transaction.  An old response is retained as
    # an expired attempt but cannot replace a newer candidate/result.
    expired = False
    response: CheckerRunRead | None = None
    def persist_sync_result() -> bool:
        nonlocal expired, response
        result_session = database.SessionLocal()
        try:
            _begin_short_write_cas(result_session)
            stored_run = result_session.get(JobRun, check_job_id)
            stored_candidate = result_session.get(ChapterDraftCandidate, candidate_id)
            current_chapter = result_session.get(Chapter, chapter_id)
            is_current = bool(
                stored_run is not None
                and stored_candidate is not None
                and current_chapter is not None
                and stored_run.phase == "checking"
                and current_chapter.write_generation == legacy_job.chapter_write_generation
                and stored_candidate.latest_checker_attempt_id == check_job_id
                and stored_candidate.draft_text == draft_text
                and stored_candidate.checker_input_fingerprint == snapshot["input_fingerprint"]
                and stored_candidate.checker_input_snapshot == snapshot
                and is_frozen_input_current(result_session, current_chapter, snapshot)
            )
            if stored_run is None or stored_candidate is None or current_chapter is None:
                raise RuntimeError("checker attempt data disappeared")
            if is_current:
                stored_candidate.checker_result = checker_result
                stored_run.checker_result = checker_result
                stored_run.phase = "done" if checker_result.get("verdict") else "failed"
                stored_run.error_code = checker_result.get("error_code")
                stored_run.error_message = checker_result.get("error_message")
                stored_run.error_context = checker_result.get("error_context")
            else:
                stored_run.phase = "cancelled"
                stored_run.error_code = "checker_input_changed"
                stored_run.error_message = "检查期间输入已变更，旧结论未应用"
                expired = True
            stored_run.finished_at = utc_now()
            result_session.commit()
            if not expired:
                response = CheckerRunRead.model_validate(stored_candidate).model_copy(
                    update={
                        "draft_text": "",
                        "checker_result": _public_visible_checker_result(stored_candidate.checker_result),
                        "check_attempt_id": check_job_id,
                        "input_fingerprint": snapshot["input_fingerprint"],
                        "is_current": True,
                    }
                )
            return True
        finally:
            result_session.close()

    if not write_registry.finish_if_current(
        legacy_job, persist_sync_result,
        phase="done" if checker_result.get("verdict") else "failed",
    ):
        # A replacement/cancel won the registry ownership race. Its durable
        # terminal state is authoritative; this old response must not revive it.
        expired = True
    record_llm_call(
        database.SessionLocal,
        agent_role="checker",
        client=checker_client,
        duration_ms=duration_ms,
        error_code=error_code,
        chapter_id=chapter_id,
        job_id=check_job_id,
        upstream_reason=upstream_reason,
    )
    if expired:
        raise HTTPException(
            status_code=409,
            detail={"code": "checker_input_changed", "message": "检查期间正文或参考资料已变更，请重新检查"},
        )
    assert response is not None
    return response


def _manual_checker_failure(
    exc: Exception,
    client,
    fingerprint: str,
    snapshot: dict,
    check_attempt_id: str,
) -> dict:
    from app.services.checker_validation import CheckerValidationError

    messages = {
        "llm_content_blocked": "上游模型拦截了本次检查请求",
        "llm_timeout": "检查模型请求超时",
        "llm_transport": "无法连接检查模型服务",
        "llm_rate_limited": "检查模型触发限流",
        "llm_upstream_unavailable": "检查模型服务暂时不可用",
        "llm_upstream_rejected": "检查模型服务拒绝了请求",
        "llm_output_truncated": "检查模型输出被截断",
        "llm_empty_candidate": "检查模型没有返回有效内容",
        "llm_invalid_response": "检查模型返回的数据格式无效",
        "checker_invalid_response": "检查模型未返回有效检查结论",
        "llm_upstream_error": "检查模型调用失败",
    }
    context = {"agent_role": "checker", "model_name": str(getattr(client, "model_name", "") or ""), "failure_stage": "checking", "manuscript_state": "unchanged"}
    code, message = "checker_failed", "本次检查未能完成，请重试"
    if isinstance(exc, LLMError):
        # Never return str(exc): SDK/JSON errors may embed credentials or prose.
        exc.agent_role, exc.model_name = "checker", context["model_name"]
        context.update(_error_context(exc))
        code = exc.code if exc.code in messages else "llm_upstream_error"
        message = messages[code]
    elif isinstance(exc, (CheckerValidationError, ValueError, TypeError)):
        from app.services.checker_validation import checker_failure_diagnostics, checker_failure_message
        code, message = "checker_invalid_response", checker_failure_message(exc)
        checker_diagnostics = checker_failure_diagnostics(exc)
        context["reason_code"] = checker_diagnostics["reason_code"]
    else:
        code, message = "checker_failed", "检查器运行异常，具体原因尚未确定"
        context["reason_code"] = "checker_execution_error"
    if isinstance(exc, (CheckerValidationError, ValueError, TypeError)):
        # Stored only in the internal Checker record; every public projection
        # removes it before leaving the backend.
        diagnostics = checker_diagnostics
    else:
        diagnostics = None
    return {
        "status": "unavailable", "draft_fingerprint": fingerprint,
        "input_fingerprint": snapshot.get("input_fingerprint", ""),
        "check_attempt_id": check_attempt_id,
        "error_code": code, "error_message": message, "error_context": context,
        **({"_validation_diagnostics": diagnostics} if diagnostics else {}),
    }


@router.post("/chapters/{chapter_id}/check/start", response_model=WriteJobStatus)
def start_checker(
    chapter_id: str,
    payload: CheckerRunRequest = CheckerRunRequest(),
    db: Session = Depends(get_db),
    _revision_checked: None = Depends(_require_task_revision),
    checker_client=Depends(get_checker_client),
) -> WriteJobStatus:
    """Start an informational current-prose check and return immediately.

    The worker uses the existing JobRun / registry lifecycle.  Its frozen
    ``draft.source=chapter`` is the durable discriminator from an opaque
    Writer-candidate retry, even when the visible prose originally came from
    a prior generated candidate.
    """
    chapter = db.get(Chapter, chapter_id)
    if chapter is None:
        raise HTTPException(status_code=404, detail="chapter not found")
    if not chapter.draft_text.strip():
        raise HTTPException(
            status_code=409,
            detail={"code": "checker_preflight_failed", "message": "正文为空，不能进行内容检查"},
        )
    if write_registry.get_live(chapter.id) is not None:
        raise HTTPException(status_code=409, detail={"code": "write_running", "message": "当前任务正在进行"})

    from app.services.context import checker_user_message
    from app.services.production_context import freeze_manual_checker_input, production_readiness

    readiness = production_readiness(db, chapter)
    if not readiness["is_complete"] and payload.acknowledged_context_token != readiness["context_token"]:
        raise _memory_context_incomplete(readiness)
    _claim_chapter_operation(db, chapter)
    draft_text = chapter.draft_text
    snapshot = freeze_manual_checker_input(db, chapter, draft_text)
    candidate = _current_candidate(db, chapter)
    retry_reason_code = _visible_checker_retry_reason(db, chapter, candidate, snapshot)
    if not _candidate_matches_visible_draft(chapter, candidate, draft_text):
        db.execute(
            update(ChapterDraftCandidate)
            .where(ChapterDraftCandidate.chapter_id == chapter.id)
            .values(is_current=False)
        )
        candidate = ChapterDraftCandidate(
            chapter_id=chapter.id,
            attempt=_next_candidate_attempt(db, chapter.id),
            draft_text=draft_text,
            non_whitespace_count=nonspace_len(draft_text),
            finish_reason="manual_edit",
            deterministic_violations=[],
            bible_sha256=hashlib.sha256(chapter.user_prompt.encode()).hexdigest(),
            draft_fingerprint=draft_fingerprint(chapter, draft_text),
            is_current=True,
        )
        db.add(candidate)
        db.flush()
    check_job_id = uuid_str()
    persona = get_persona(db, "checker", book_id=chapter.book_id)
    checker_message = checker_user_message(
        chapter, draft_text, snapshot["bible"],
        reference_context=snapshot["reference_context"],
        source_catalog=snapshot["source_catalog"],
        name_hits=snapshot["name_hits"],
        name_groups=snapshot.get("name_groups"),
        name_candidate_groups=snapshot.get("name_candidate_groups"),
        retry_reason_code=retry_reason_code,
    )
    run = JobRun(
        id=check_job_id,
        chapter_id=chapter.id,
        kind="check",
        phase="checking",
        attempt=_next_checker_attempt(db, candidate.id),
        candidate_id=candidate.id,
        parent_job_id=None,
        input_snapshot=snapshot,
        input_fingerprint=snapshot["input_fingerprint"],
        context_limitations=snapshot["context_limitations"],
        bible_sha256=hashlib.sha256(chapter.user_prompt.encode()).hexdigest(),
        draft_fingerprint=candidate.draft_fingerprint,
        chapter_write_generation=chapter.write_generation,
        model_binding_snapshot={"checker": _model_snapshot(checker_client)},
    )
    candidate.checker_input_snapshot = snapshot
    candidate.checker_input_fingerprint = snapshot["input_fingerprint"]
    candidate.latest_checker_attempt_id = check_job_id
    candidate.checker_result = None
    db.add(run)
    job = WriteJob(
        chapter_id=chapter.id,
        job_id=check_job_id,
        kind="check",
        checker=CheckerAgent(checker_client, persona),
        checker_snapshot=snapshot,
        checker_candidate_id=candidate.id,
        checker_draft_text=draft_text,
        checker_draft_fingerprint=candidate.draft_fingerprint or "",
        checker_user_message=checker_message,
        chapter_write_generation=chapter.write_generation,
    )
    try:
        write_registry.reserve(job)
    except WriteJobConflict:
        db.rollback()
        raise HTTPException(status_code=409, detail={"code": "write_running", "message": "当前任务正在进行"})
    try:
        db.commit()
        write_registry.launch(job, database.SessionLocal)
    except Exception:
        db.rollback()
        if write_registry.is_current(job):
            unavailable = {
                "status": "unavailable", "input_fingerprint": snapshot.get("input_fingerprint", ""),
                "check_attempt_id": check_job_id, "draft_fingerprint": candidate.draft_fingerprint or "",
                "error_code": "checker_start_failed", "error_message": "复查未能启动；正文已保留，可重新复查",
            }
            try:
                fail_unlaunched_job(
                    database.SessionLocal, job, error_code="checker_start_failed",
                    error_message="复查未能启动；正文已保留，可重新复查", checker_result=unavailable,
                )
            finally:
                job.mark_terminal("failed")
        raise
    return WriteJobStatus(
        chapter_id=chapter.id,
        job_id=check_job_id,
        kind="check",
        phase="checking",
        checker_target="visible_draft",
    )


@router.post("/chapters/{chapter_id}/checker/retry", response_model=WriteJobStatus)
def retry_failed_writer_checker(
    chapter_id: str,
    payload: CheckerRetryRequest,
    db: Session = Depends(get_db),
    if_match: str | None = Header(default=None, alias="If-Match"),
    checker_resolver: Callable[[Session, str], object] = Depends(get_lazy_checker_resolver),
) -> WriteJobStatus:
    """Retry only a failed Checker against the retained Writer candidate."""
    from app.services.context import checker_user_message

    # Serialize admission even for clients without If-Match. A replay must
    # be resolved before revision/eligibility checks: its first attempt may
    # already have promoted the draft and advanced both values.
    _begin_short_write_cas(db)
    chapter = db.get(Chapter, chapter_id)
    if chapter is not None and payload.request_id:
        previous = db.get(JobRun, payload.request_id)
        if previous is not None:
            if previous.chapter_id != chapter_id or previous.kind != "check" or previous.parent_job_id != payload.source_job_id:
                raise HTTPException(status_code=409, detail={"code": "checker_request_mismatch", "message": "该复查请求标识已用于其他任务"})
            return _job_status_from_run(chapter, previous, _visible_checker_result(db, chapter), db)
    source = db.get(JobRun, payload.source_job_id)
    if chapter is None:
        raise HTTPException(status_code=404, detail="chapter not found")
    if source is None or source.chapter_id != chapter.id or source.kind != "write":
        raise HTTPException(status_code=404, detail={"code": "checker_source_not_found", "message": "未找到可重试的写作检查任务"})
    require_matching_revision(chapter, if_match, resource_type="chapter", resource_id=chapter.id, db=db)
    if write_registry.get_live(chapter.id) is not None:
        raise HTTPException(status_code=409, detail={"code": "write_running", "message": "当前任务正在进行"})
    resolved_source, candidate, latest = _retry_source_and_latest_attempt(db, source)
    if resolved_source is None or candidate is None or latest is None or not _is_retryable_checker_attempt(latest):
        raise HTTPException(status_code=409, detail={"code": "checker_retry_not_available", "message": "当前候选的最新 Checker 结论不可单独重试"})
    if chapter.status == "finalized":
        raise HTTPException(status_code=409, detail={"code": "checker_retry_not_available", "message": "当前正文已经接受，旧生成稿不能再替换正文"})
    snapshot = latest.input_snapshot
    visible = _current_candidate(db, chapter)
    if (
        (isinstance(snapshot, dict) and snapshot.get("protocol_version") == PRODUCTION_INPUT_V4)
        or (visible is not None and visible.checker_input_snapshot.get("protocol_version") == PRODUCTION_INPUT_V4)
    ):
        raise HTTPException(status_code=409, detail={
            "code": "checker_retry_not_available",
            "message": "请复查当前正文，旧生成稿不能替换正文",
        })
    if not _candidate_checker_input_current(db, chapter, candidate, latest):
        raise HTTPException(status_code=409, detail={"code": "checker_retry_input_changed", "message": "原写作候选或其冻结输入已变化，不能只重试检查"})
    if write_registry.get_live(chapter.id) is not None:
        raise HTTPException(status_code=409, detail={"code": "write_running", "message": "当前任务正在进行"})
    checker_client = checker_resolver(db, chapter.id)
    _claim_chapter_operation(db, chapter)

    retry_id = payload.request_id or uuid_str()
    persona = get_persona(db, "checker", book_id=chapter.book_id)
    checker_message = checker_user_message(
        chapter, candidate.draft_text, snapshot["bible"],
        reference_context=snapshot["reference_context"],
        source_catalog=snapshot["source_catalog"],
        name_hits=snapshot["name_hits"],
        name_groups=snapshot.get("name_groups"),
        name_candidate_groups=snapshot.get("name_candidate_groups"),
        retry_reason_code=_checker_reason_from_run(latest),
    )
    retry = JobRun(
        id=retry_id,
        chapter_id=chapter.id,
        kind="check",
        phase="checking",
        attempt=_next_checker_attempt(db, candidate.id),
        candidate_id=candidate.id,
        parent_job_id=source.id,
        input_snapshot=snapshot,
        input_fingerprint=snapshot["input_fingerprint"],
        context_limitations=snapshot.get("context_limitations"),
        bible_sha256=latest.bible_sha256,
        draft_fingerprint=candidate.draft_fingerprint,
        chapter_write_generation=chapter.write_generation,
        model_binding_snapshot={"checker": _model_snapshot(checker_client)},
    )
    candidate.latest_checker_attempt_id = retry_id
    candidate.checker_result = None
    db.add(retry)
    job = WriteJob(
        chapter_id=chapter.id,
        job_id=retry_id,
        kind="check",
        checker=CheckerAgent(checker_client, persona),
        checker_snapshot=snapshot,
        checker_candidate_id=candidate.id,
        checker_draft_text=candidate.draft_text,
        checker_draft_fingerprint=candidate.draft_fingerprint or "",
        checker_user_message=checker_message,
        chapter_write_generation=chapter.write_generation,
    )
    try:
        write_registry.reserve(job)
    except WriteJobConflict:
        db.rollback()
        raise HTTPException(status_code=409, detail={"code": "write_running", "message": "当前任务正在进行"})
    try:
        db.commit()
        write_registry.launch(job, database.SessionLocal)
    except Exception:
        db.rollback()
        if write_registry.is_current(job):
            unavailable = {
                "status": "unavailable",
                "input_fingerprint": snapshot.get("input_fingerprint", ""),
                "check_attempt_id": retry_id,
                "draft_fingerprint": candidate.draft_fingerprint or "",
                "error_code": "checker_retry_start_failed",
                "error_message": "Checker 重试未能启动，请重试",
            }
            try:
                fail_unlaunched_job(
                    database.SessionLocal,
                    job,
                    error_code="checker_retry_start_failed",
                    error_message="Checker 重试未能启动，请重试",
                    checker_result=unavailable,
                )
            finally:
                job.mark_terminal("failed")
        raise
    return WriteJobStatus(
        chapter_id=chapter.id,
        job_id=retry_id,
        kind="check",
        phase="checking",
        checker_source_job_id=resolved_source.id,
        checker_target="generated_candidate",
    )
