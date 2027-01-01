"""Chapter task ownership, persistence and upstream diagnostics."""

from __future__ import annotations

import logging
import threading
import time
from collections.abc import Callable
from typing import Any

from sqlalchemy.orm import Session, sessionmaker

from app.agents.writer import WriterAgent
from app.llm.base import LLMError, safe_block_reason, safe_finish_reason, safe_upstream_reason
from app.models import Chapter, JobRun
from app.models.entities import utc_now
from app.services.audit import record_llm_call
from app.services.content_revisions import begin_sqlite_write_cas, bump_content_revision
from app.services.production_context import PRODUCTION_INPUT_V4


TERMINAL_PHASES = {"done", "failed", "cancelled"}
VISIBLE_DRAFT_PROTOCOL = PRODUCTION_INPUT_V4
logger = logging.getLogger(__name__)


def is_visible_draft_run(run: JobRun) -> bool:
    binding = run.model_binding_snapshot
    return isinstance(binding, dict) and binding.get("protocol_version") == VISIBLE_DRAFT_PROTOCOL


class WriteJobConflict(Exception):
    pass


class WriteJob:
    """In-memory cancellation handle for a single durable task."""

    def __init__(self, chapter_id: str, *, job_id: str, kind: str = "write") -> None:
        self.chapter_id = chapter_id
        self.job_id = job_id
        self.kind = kind
        self.chapter_write_generation: int | None = None
        self.checker_snapshot: dict[str, Any] = {}
        self.cancel_event = threading.Event()
        self.thread: threading.Thread | None = None
        self._lock = threading.Lock()
        self._terminal = False
        self._finalizing = False
        self.phase = "checking" if kind == "check" else "writing"

    @property
    def is_terminal(self) -> bool:
        with self._lock:
            return self._terminal or self.phase in TERMINAL_PHASES

    def mark_terminal(self, phase: str | None = None) -> None:
        with self._lock:
            if phase and self.phase not in TERMINAL_PHASES:
                self.phase = phase
            self._terminal = True


class WriteJobRegistry:
    def __init__(self) -> None:
        self._lock = threading.Lock()
        self._jobs: dict[str, WriteJob] = {}

    def clear(self) -> None:
        with self._lock:
            self._jobs.clear()

    def reserve(self, job: WriteJob, *, replace: WriteJob | None = None) -> None:
        with self._lock:
            existing = self._jobs.get(job.chapter_id)
            if existing is not None and not existing.is_terminal:
                if existing is not replace or existing.kind not in {"write", "check"}:
                    raise WriteJobConflict()
                with existing._lock:
                    if existing._finalizing:
                        raise WriteJobConflict()
                    existing.cancel_event.set()
                    existing.phase = "cancelled"
                    existing._terminal = True
            self._jobs[job.chapter_id] = job

    def get(self, chapter_id: str) -> WriteJob | None:
        with self._lock:
            return self._jobs.get(chapter_id)

    def get_live(self, chapter_id: str) -> WriteJob | None:
        job = self.get(chapter_id)
        return job if job is not None and not job.is_terminal else None

    def is_current(self, job: WriteJob) -> bool:
        with self._lock:
            return self._jobs.get(job.chapter_id) is job

    def cancel(self, job: WriteJob) -> bool:
        with self._lock:
            if self._jobs.get(job.chapter_id) is not job:
                return False
            with job._lock:
                if job._terminal or job.phase in TERMINAL_PHASES or job._finalizing:
                    return False
                job.cancel_event.set()
                job.phase = "cancelled"
                job._terminal = True
                return True

    def cancel_by_id(self, chapter_id: str, job_id: str) -> bool:
        """Cancel one frozen task identity, even if a later owner was admitted."""
        job = self.get(chapter_id)
        if job is None or job.job_id != job_id:
            return False
        return self.cancel(job)

    def finish_if_current(self, job: WriteJob, persist: Callable[[], Any], *, phase: str) -> bool:
        return self.persist_if_current(job, persist, phase=phase, terminal=True)

    def persist_if_current(
        self, job: WriteJob, persist: Callable[[], Any], *, phase: str, terminal: bool = False,
    ) -> bool:
        """Persist a progress or terminal decision while this job owns the chapter.

        First prove that the registry still points to this live job, then mark
        the job as finalizing under its state lock.  The callback may acquire a
        short SQLite transaction, but no registry or job mutex remains held
        while it does so.  This avoids every DB -> in-memory lock inversion
        for conditional-write routes; cancellation that arrives after the
        finalization marker deliberately loses, matching the old behavior
        where final persistence held the registry mutex.

        A persistence callback may return the phase it selected in the same
        transaction as its other changes.
        """
        with self._lock:
            if (
                self._jobs.get(job.chapter_id) is not job
                or job.cancel_event.is_set()
                or job.is_terminal
            ):
                return False
        with job._lock:
            if (
                job.cancel_event.is_set()
                or job._terminal
                or job.phase in TERMINAL_PHASES
                or job._finalizing
            ):
                return False
            job._finalizing = True
        try:
            outcome = persist()
            if outcome is False:
                return False
            with job._lock:
                job.phase = outcome if isinstance(outcome, str) else phase
                job._terminal = terminal
            return True
        finally:
            with job._lock:
                job._finalizing = False

    def launch(
        self, job: WriteJob, session_factory: sessionmaker[Session], *, target: Callable[..., None],
    ) -> None:
        job.thread = threading.Thread(target=target, args=(job, session_factory), daemon=True)
        job.thread.start()


write_registry = WriteJobRegistry()


def _apply_job_phase(db: Session, job_id: str, phase: str, **fields: Any) -> bool:
    run = db.get(JobRun, job_id)
    if run is None or run.phase in TERMINAL_PHASES:
        return False
    previous_phase = run.phase
    run.phase = phase
    for key in (
        "attempt", "violations", "error_code", "error_message", "error_context",
        "memory_context", "checker_result",
        "bible_sha256", "draft_fingerprint", "input_snapshot", "input_fingerprint",
        "candidate_id",
    ):
        if key in fields:
            setattr(run, key, fields[key])
    if phase in TERMINAL_PHASES:
        run.finished_at = utc_now()
    if phase == "failed":
        stage = {
            "pending": "preflight", "selecting_memory": "selecting_memory",
            "writing": "writing", "validating": "validating",
            "checking": "checking",
        }.get(previous_phase, "unknown")
        context = dict(run.error_context) if isinstance(run.error_context, dict) else {}
        context.setdefault("failure_stage", stage)
        chapter = db.get(Chapter, run.chapter_id)
        if chapter is None:
            manuscript_state = "unknown"
        elif chapter.status == "finalized":
            manuscript_state = "accepted"
        elif stage == "checking" and run.candidate_id:
            manuscript_state = "visible_draft_retained"
        else:
            manuscript_state = "unchanged"
        context.setdefault("manuscript_state", manuscript_state)
        run.error_context = context
        logger.warning(
            "job_failed job_id=%s stage=%s code=%s manuscript_state=%s",
            run.id, context["failure_stage"], run.error_code or "unknown", context["manuscript_state"],
        )
    return True


def fail_unlaunched_job(
    session_factory: sessionmaker[Session],
    job: WriteJob,
    *,
    error_code: str,
    error_message: str,
) -> bool:
    """Durably end a reserved job whose route could not launch its thread.

    Reservation intentionally precedes the durable request commit so two
    requests cannot start work for one chapter.  If that commit or the thread
    launch fails, the in-memory reservation must be released and any already
    persisted row must converge to a terminal state.  A write job also owns a
    visible ``writing`` status, so restore its baseline when it still owns the
    recorded generation.  No model work has begun on this path.
    """
    with session_factory() as db:
        begin_sqlite_write_cas(db)
        run = db.get(JobRun, job.job_id)
        if run is None or run.phase in TERMINAL_PHASES:
            return False
        chapter = db.get(Chapter, job.chapter_id)
        if job.kind == "write" and chapter is not None and job.chapter_write_generation is not None:
            if chapter.write_generation == job.chapter_write_generation and chapter.status == "writing":
                chapter.status = "draft_ready" if chapter.draft_text.strip() else "draft"
                bump_content_revision(chapter)
        if not _apply_job_phase(
            db,
            job.job_id,
            "failed",
            error_code=error_code,
            error_message=error_message,
            error_context={"agent_role": {"write": "write_pipeline", "reader": "reader"}.get(job.kind, "checker")},
        ):
            db.rollback()
            return False
        db.commit()
        return True


def _error_context(exc: LLMError) -> dict[str, Any]:
    return {key: value for key, value in {
        "agent_role": exc.agent_role, "model_name": exc.model_name, "http_status": exc.status_code,
        "upstream_reason": safe_upstream_reason(exc.upstream_reason),
        "finish_reason": safe_finish_reason(exc.finish_reason),
        "block_reason": safe_block_reason(exc.block_reason),
    }.items() if value is not None}


_LLM_ERROR_MESSAGES = {
    "llm_timeout": "模型请求超时",
    "llm_transport": "无法连接模型服务",
    "llm_rate_limited": "模型服务触发限流",
    "llm_content_blocked": "模型服务拦截了请求",
    "llm_output_truncated": "模型输出被截断",
    "llm_empty_candidate": "模型没有返回有效内容",
    "llm_invalid_response": "模型返回的数据格式无效",
    "llm_upstream_unavailable": "模型服务暂时不可用",
    "llm_upstream_rejected": "模型服务拒绝了请求",
    "llm_invalid_finish": "模型输出未正常结束",
    "llm_context_length_exceeded": "模型无法容纳完整前文，请使用支持更长上下文的模型",
    "reader_history_incomplete": "此前有定稿正文缺失，请补齐后重新整理背景",
    "llm_upstream_error": "模型服务调用失败",
}


def _safe_llm_code(exc: LLMError) -> str:
    """Only internal error codes may leave the model transport."""
    return exc.code if exc.code in _LLM_ERROR_MESSAGES else "llm_upstream_error"


def _safe_llm_message(exc: LLMError) -> str:
    return _LLM_ERROR_MESSAGES[_safe_llm_code(exc)]


def _record_llm(session_factory: sessionmaker[Session], agent_role: str, client: Any, start: float,
                error_code: str | None, job: WriteJob, *, upstream_reason: str | None = None) -> None:
    record_llm_call(session_factory, agent_role=agent_role, client=client, duration_ms=int((time.monotonic() - start) * 1000),
                    error_code=error_code, chapter_id=job.chapter_id, job_id=job.job_id, upstream_reason=upstream_reason)


def _run_writer(job: WriteJob, sf: sessionmaker[Session], writer: WriterAgent, message: str) -> str:
    start, client, chunks = time.monotonic(), writer.llm, []
    try:
        for token in writer.stream(message, cancel_event=job.cancel_event):
            chunks.append(token)
            if _should_stop(job):
                break
    except LLMError as exc:
        _record_llm(sf, "writer", client, start, _safe_llm_code(exc), job, upstream_reason=exc.upstream_reason)
        exc.agent_role, exc.model_name = "writer", getattr(client, "model_name", None)
        raise
    _record_llm(sf, "writer", client, start, None, job)
    return "".join(chunks)


def _normal_finish_or_raise(writer: WriterAgent) -> None:
    reason = str(writer.finish_reason or "").lower()
    if reason in {"sensitive", "content_filter", "safety"}:
        exc = LLMError("LLM blocked the request", code="llm_content_blocked", block_reason=reason, finish_reason=reason)
        exc.agent_role, exc.model_name = "writer", getattr(writer.llm, "model_name", None)
        raise exc


def _should_stop(job: WriteJob) -> bool:
    return job.cancel_event.is_set() or not write_registry.is_current(job)
