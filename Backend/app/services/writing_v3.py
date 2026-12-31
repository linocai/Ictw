"""Background jobs for Reader, Writer and advisory current-draft checks."""

from __future__ import annotations

import logging
import time
from collections.abc import Callable
from typing import Any

from sqlalchemy import update
from sqlalchemy.orm import Session, sessionmaker

from app.agents.reader import ReaderAgent
from app.agents.writer import WriterAgent
from app.llm.base import LLMError, safe_finish_reason
from app.llm.factory import LLMConfigurationError
from app.models import Chapter, ChapterDraftCandidate, JobRun
from app.services.checker_v3 import check_visible
from app.services.checker_validation import CheckerValidationError, checker_failure_message
from app.services.content_revisions import begin_sqlite_write_cas, bump_content_revision
from app.services.context import draft_fingerprint, draft_violations, nonspace_len
from app.services.production_context import is_frozen_input_current
from app.services.reader_context import make_snapshot, prepare_reader_input, reader_input_key, writer_message
from app.services.search_index import rebuild_book_search_index
from app.services.write_jobs import (
    TERMINAL_PHASES,
    VISIBLE_DRAFT_PROTOCOL,
    WriteJob,
    _apply_job_phase,
    _error_context,
    _normal_finish_or_raise,
    _record_llm,
    _run_writer,
    _safe_llm_message,
    _should_stop,
    write_registry,
)

logger = logging.getLogger(__name__)
_REWRITE_VIOLATIONS = {"empty_body", "minimum_length", "length_truncated"}


class VisibleDraftJob(WriteJob):
    def __init__(
        self, chapter: Chapter, job_id: str, kind: str, *, key: str, has_history: bool,
        background: str | None, resolve_model: Callable,
    ) -> None:
        super().__init__(
            chapter.id, job_id=job_id, kind=kind, bible_snapshot=chapter.user_prompt,
            baseline_text=chapter.draft_text, baseline_status="draft_ready" if chapter.draft_text.strip() else "draft",
            chapter_write_generation=chapter.write_generation, protocol_version=VISIBLE_DRAFT_PROTOCOL,
        )
        self.key = key
        self.has_history = has_history
        self.background = background
        self.resolve_model = resolve_model
        self.phase = "checking" if kind == "check" else "selecting_memory" if background is None else "writing"
        self.role = "checker" if kind == "check" else "reader" if self.phase == "selecting_memory" else "writer"


class _Stopped(Exception):
    pass


class _OwnershipLost(Exception):
    pass


class _JobFailure(Exception):
    def __init__(self, code: str, message: str) -> None:
        self.code = code
        self.message = message


def _change(
    job: VisibleDraftJob, sf: sessionmaker[Session], phase: str,
    apply: Callable[[Session, Chapter, JobRun], dict[str, Any] | None], *, require_owner: bool = True,
) -> None:
    """Check durable ownership, then commit a single phase and its effects."""
    def persist() -> str:
        with sf() as db:
            begin_sqlite_write_cas(db)
            run = db.get(JobRun, job.job_id)
            chapter = db.get(Chapter, job.chapter_id)
            if run is None or chapter is None or run.phase in TERMINAL_PHASES:
                raise _Stopped
            if require_owner and chapter.write_generation != job.chapter_write_generation:
                raise _OwnershipLost
            fields = apply(db, chapter, run) or {}
            persisted_phase = fields.pop("phase", phase)
            _apply_job_phase(db, job.job_id, persisted_phase, **fields)
            db.commit()
            return persisted_phase

    if not write_registry.persist_if_current(job, persist, phase=phase, terminal=phase in TERMINAL_PHASES):
        raise _Stopped


def _prove_reader_key(db: Session, chapter: Chapter, job: VisibleDraftJob) -> None:
    if reader_input_key(db, chapter) != job.key:
        raise _JobFailure("reader_input_changed", "前文或本章取材依据已更新，请重试")


def _resolve_model(
    job: VisibleDraftJob, sf: sessionmaker[Session], role: str, *,
    prepare: Callable[[Session, Chapter], str | None] | None = None,
) -> tuple[Any, str, str | None]:
    job.role = role
    resolved: tuple[Any, str, str | None]

    def resolve(db: Session, chapter: Chapter, run: JobRun) -> None:
        nonlocal resolved
        message = prepare(db, chapter) if prepare is not None else None
        client, persona, binding = job.resolve_model(role, db, chapter)
        run.model_binding_snapshot = {**run.model_binding_snapshot, role: binding}
        resolved = client, persona, message

    _change(job, sf, job.phase, resolve)
    return resolved


def _call(job: VisibleDraftJob, sf: sessionmaker[Session], client: Any, invoke: Callable[[], Any]) -> Any:
    if _should_stop(job) or job.is_terminal:
        raise _Stopped
    start = time.monotonic()
    try:
        result = invoke()
    except LLMError as exc:
        _record_llm(sf, job.role, client, start, exc.code, job, upstream_reason=exc.upstream_reason)
        exc.agent_role, exc.model_name = job.role, getattr(client, "model_name", None)
        raise
    except CheckerValidationError:
        _record_llm(sf, job.role, client, start, "checker_invalid_response", job)
        raise
    _record_llm(sf, job.role, client, start, None, job)
    return result


def _read_background(job: VisibleDraftJob, sf: sessionmaker[Session]) -> str:
    if not job.has_history:
        return ""
    def prepare(db: Session, chapter: Chapter) -> str:
        prepared = prepare_reader_input(db, chapter)
        if prepared["key"] != job.key:
            raise _JobFailure("reader_input_changed", "前文或本章取材依据已更新，请重试")
        return prepared["user_message"]

    client, persona, message = _resolve_model(job, sf, "reader", prepare=prepare)
    assert message is not None
    return _call(job, sf, client, lambda: ReaderAgent(client, persona).read(message))


def _cache_reader_background(
    db: Session, chapter: Chapter, job: VisibleDraftJob, background: str,
) -> dict[str, Any]:
    _prove_reader_key(db, chapter, job)
    if not job.has_history:
        return {}
    return {"memory_context": {"reader_key": job.key, "reader_background": background}}


def _new_candidate(
    job: VisibleDraftJob, chapter: Chapter, text: str, attempt: int, violations: list[dict],
) -> ChapterDraftCandidate:
    return ChapterDraftCandidate(
        chapter_id=chapter.id, job_id=job.job_id, attempt=attempt, draft_text=text,
        non_whitespace_count=nonspace_len(text),
        finish_reason=(safe_finish_reason(job.writer.finish_reason) if job.writer else "manual_edit"),
        deterministic_violations=violations, bible_sha256=job.bible_sha256,
        draft_fingerprint=draft_fingerprint(chapter, text, bible=job.bible_snapshot),
    )


def bind_visible_draft(
    db: Session, chapter: Chapter, job: VisibleDraftJob, candidate: ChapterDraftCandidate,
    snapshot: dict[str, Any],
) -> dict[str, Any]:
    """Point the check attempt at one exact visible manuscript in its transaction."""
    db.execute(update(ChapterDraftCandidate).where(
        ChapterDraftCandidate.chapter_id == chapter.id, ChapterDraftCandidate.is_current.is_(True),
    ).values(is_current=False))
    candidate.is_current = True
    candidate.checker_input_snapshot = snapshot
    candidate.checker_input_fingerprint = snapshot["input_fingerprint"]
    candidate.latest_checker_attempt_id = job.job_id
    db.add(candidate)
    db.flush()
    job.checker_snapshot = snapshot
    job.checker_draft_text = candidate.draft_text
    return {
        "input_snapshot": snapshot, "input_fingerprint": snapshot["input_fingerprint"],
        "candidate_id": candidate.id, "draft_fingerprint": candidate.draft_fingerprint,
    }


def bind_manual_check(db: Session, chapter: Chapter, job: VisibleDraftJob, run: JobRun) -> None:
    snapshot = make_snapshot(db, chapter, chapter.draft_text, key=job.key, background=job.background or "")
    candidate = _new_candidate(job, chapter, chapter.draft_text, 1, [])
    for field, value in bind_visible_draft(db, chapter, job, candidate, snapshot).items():
        setattr(run, field, value)


def _write(job: VisibleDraftJob, sf: sessionmaker[Session]) -> None:
    background = job.background
    if background is None:
        background = _read_background(job, sf)
        _change(job, sf, "writing", lambda db, chapter, _run: _cache_reader_background(db, chapter, job, background))
    client, persona, _ = _resolve_model(job, sf, "writer")
    job.writer = WriterAgent(client, persona)

    with sf() as db:
        chapter = db.get(Chapter, job.chapter_id)
        if chapter is None or chapter.write_generation != job.chapter_write_generation or _should_stop(job):
            raise _OwnershipLost
        _prove_reader_key(db, chapter, job)
        snapshot = make_snapshot(db, chapter, chapter.draft_text, key=job.key, background=background)
    message = writer_message(snapshot)

    def start_attempt(db: Session, chapter: Chapter, _run: JobRun) -> dict[str, Any]:
        if not is_frozen_input_current(db, chapter, snapshot):
            raise _JobFailure("production_input_changed", "写作参考资料已更新，原正文已保留，请重新生成")
        return {"attempt": attempt}

    for attempt in (1, 2):
        _change(job, sf, "writing", start_attempt)
        if _should_stop(job) or job.is_terminal:
            raise _Stopped
        try:
            new_draft = _run_writer(job, sf, message)
        except LLMError as exc:
            if attempt == 1 and exc.code == "llm_output_truncated":
                continue
            raise
        _normal_finish_or_raise(job, "writer", job.writer)
        raw_finish = job.writer.finish_reason
        if raw_finish and safe_finish_reason(raw_finish) not in {"stop", "end_turn", "completed", "complete", "length"}:
            raise LLMError("模型输出未正常结束", code="llm_invalid_finish", finish_reason=raw_finish)
        _change(job, sf, "validating", lambda _db, _chapter, _run: None)
        if _validate_and_promote(job, sf, snapshot, background, new_draft, attempt):
            return
    raise _JobFailure("writer_minimum_failed", "生成正文未通过字数或正常结束校验，原正文已保留")


def _validate_and_promote(
    job: VisibleDraftJob, sf: sessionmaker[Session], snapshot: dict[str, Any],
    background: str, new_draft: str, attempt: int,
) -> bool:
    finish = job.writer.finish_reason if job.writer else None
    # A stream must report a recognized completion reason. Keep raw upstream
    # values out of both the candidate record and the public violation text.
    finish = safe_finish_reason(finish) or "other"
    violations = []

    def validate(db: Session, chapter: Chapter, _run: JobRun) -> dict[str, Any]:
        nonlocal violations
        if chapter.status != "writing" or not is_frozen_input_current(db, chapter, snapshot):
            raise _JobFailure("production_input_changed", "写作参考资料已更新，原正文已保留，请重新生成")
        violations = draft_violations(db, chapter, new_draft, finish)
        candidate = _new_candidate(job, chapter, new_draft, attempt, violations)
        if violations:
            db.add(candidate)
            return {"violations": violations}

        checker_snapshot = make_snapshot(db, chapter, new_draft, key=job.key, background=background)
        chapter.draft_text = new_draft
        chapter.status = "draft_ready"
        chapter.source = "agent"
        bump_content_revision(chapter)
        fields = bind_visible_draft(db, chapter, job, candidate, checker_snapshot)
        rebuild_book_search_index(db, chapter.book_id)
        return {**fields, "phase": "checking", "violations": None}

    # The new draft, revision and checking phase are committed together.
    _change(job, sf, "validating", validate)
    if any(violation["code"] not in _REWRITE_VIOLATIONS for violation in violations):
        raise _JobFailure("writer_validation_failed", "生成正文未通过程序校验，原正文已保留")
    return not violations


def _check(job: VisibleDraftJob, sf: sessionmaker[Session]) -> None:
    snapshot = job.checker_snapshot
    text = job.checker_draft_text

    def prove_input(db: Session, chapter: Chapter) -> None:
        if chapter.draft_text != text or not is_frozen_input_current(db, chapter, snapshot):
            raise _JobFailure("checker_input_changed", "审稿参考资料已更新，请重新检查当前正文")

    client, persona, _ = _resolve_model(job, sf, "checker", prepare=prove_input)
    result = _call(job, sf, client, lambda: check_visible(client, persona, snapshot, text))

    def conclude(db: Session, chapter: Chapter, run: JobRun) -> dict[str, Any]:
        candidate = db.get(ChapterDraftCandidate, run.candidate_id)
        if (candidate is None or not candidate.is_current or candidate.latest_checker_attempt_id != run.id
                or chapter.draft_text != text or not is_frozen_input_current(db, chapter, snapshot)):
            raise _JobFailure("checker_input_changed", "审稿期间正文或参考资料已更新，请重新检查当前正文")
        bound_result = {**result, "check_attempt_id": run.id, "draft_fingerprint": run.draft_fingerprint}
        candidate.checker_result = bound_result
        return {"checker_result": bound_result}

    _change(job, sf, "done", conclude)


def _failure_fields(job: VisibleDraftJob, error: Exception) -> dict[str, Any]:
    context = {"agent_role": job.role}
    code, message = "writing_task_failed", "任务未能完成，请重试"
    if isinstance(error, _JobFailure):
        code, message = error.code, error.message
    elif isinstance(error, LLMError):
        code = error.code
        message = {
            "reader_history_incomplete": "此前有定稿正文缺失，请补齐后重新整理背景",
            "llm_context_length_exceeded": "模型无法容纳完整前文，请使用支持更长上下文的模型",
            "llm_invalid_finish": "模型输出未正常结束",
        }.get(code, _safe_llm_message(error))
        context.update(_error_context(error))
    elif isinstance(error, LLMConfigurationError):
        code, message = error.code, error.message
    elif isinstance(error, CheckerValidationError):
        code, message = "checker_invalid_response", checker_failure_message(error)
        context["reason_code"] = error.reason_code
    if job.role == "checker":
        message = f"{message}。当前正文已保留，可单独复查。"
    return {"error_code": code, "error_message": message, "error_context": context}


def _fail(job: VisibleDraftJob, sf: sessionmaker[Session], error: Exception) -> None:
    fields = _failure_fields(job, error)

    def fail(db: Session, chapter: Chapter, run: JobRun) -> dict[str, Any]:
        if job.kind == "write" and chapter.status == "writing":
            chapter.status = "draft_ready" if chapter.draft_text.strip() else "draft"
            bump_content_revision(chapter)
        if run.candidate_id and run.phase == "checking":
            candidate = db.get(ChapterDraftCandidate, run.candidate_id)
            if candidate is not None and candidate.is_current and candidate.latest_checker_attempt_id == run.id:
                result = {
                    "status": "unavailable", "issues": [], "check_attempt_id": run.id,
                    "draft_fingerprint": run.draft_fingerprint, "input_fingerprint": run.input_fingerprint,
                    "error_context": fields["error_context"],
                }
                candidate.checker_result = result
                return {**fields, "checker_result": result}
        return fields

    _change(job, sf, "failed", fail)


def run_visible_draft_job(job: VisibleDraftJob, sf: sessionmaker[Session]) -> None:
    try:
        try:
            if job.kind == "reader":
                background = _read_background(job, sf)
                _change(job, sf, "done", lambda db, chapter, _run: _cache_reader_background(db, chapter, job, background))
                return
            if job.kind == "write":
                _write(job, sf)
            _check(job, sf)
        except (_Stopped, _OwnershipLost):
            raise
        except Exception as exc:
            _fail(job, sf, exc)
    except _Stopped:
        pass
    except _OwnershipLost:
        try:
            _change(job, sf, "cancelled", lambda _db, _chapter, _run: {
                "error_code": "chapter_changed", "error_message": "章节已更新，旧任务已取消",
            }, require_owner=False)
        except _Stopped:
            pass
    except Exception as exc:
        logger.error("visible_draft_job_persistence_failed job_id=%s error_type=%s", job.job_id, type(exc).__name__)
    finally:
        job.mark_terminal()
