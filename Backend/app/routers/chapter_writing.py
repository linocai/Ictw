"""Writing admission, progress and cancellation."""

from __future__ import annotations

import hashlib
from collections.abc import Callable

from fastapi import APIRouter, Depends, HTTPException, Request
from sqlalchemy import select
from sqlalchemy.orm import Session

from app import db as database
from app.agents.checker import CheckerAgent
from app.agents.memory_selector import MemorySelectorAgent
from app.agents.writer import WriterAgent
from app.db import get_db
from app.llm.factory import get_checker_client, get_memory_selector_client, get_writer_client
from app.models import Chapter, ChapterArchiveRevision, JobRun
from app.models.entities import utc_now, uuid_str
from app.routers.chapter_operations import (
    _begin_short_write_cas,
    _claim_chapter_operation,
    _memory_context_incomplete,
    _model_snapshot,
    _require_task_revision,
)
from app.routers.chapter_responses import (
    _chapter_read,
    _job_status_from_run,
    _visible_checker_result,
)
from app.schemas.chapter import ChapterRead, WriteCancelRequest, WriteJobStatus, WriteRequest
from app.services.content_revisions import bump_content_revision
from app.services.context import (
    CharacterPreflightError,
    memory_budget,
    validate_character_preflight,
)
from app.services.personas import get_persona
from app.services.write_jobs import (
    TERMINAL_PHASES,
    VISIBLE_DRAFT_PROTOCOL,
    WriteJob,
    WriteJobConflict,
    _apply_job_phase,
    fail_unlaunched_job,
    write_registry,
)
from app.services.write_ownership import invalidate_writer_inputs


router = APIRouter()


def get_lazy_memory_selector_resolver(request: Request) -> Callable[[Session, str], object]:
    """Avoid requiring any Selector configuration when history is empty."""
    override = request.app.dependency_overrides.get(get_memory_selector_client)
    if override is not None:
        return lambda _db, _chapter_id: override()
    return lambda session, chapter_id: get_memory_selector_client(chapter_id=chapter_id, db=session)


@router.post("/chapters/{chapter_id}/write", response_model=WriteJobStatus)
def write_chapter(
    chapter_id: str,
    payload: WriteRequest = WriteRequest(),
    db: Session = Depends(get_db),
    _revision_checked: None = Depends(_require_task_revision),
    memory_selector_resolver: Callable[[Session, str], object] = Depends(get_lazy_memory_selector_resolver),
    writer_client=Depends(get_writer_client),
    checker_client=Depends(get_checker_client),
) -> WriteJobStatus:
    # Legacy clients omit If-Match. They still must serialize the finalized
    # check with Writer admission; version compatibility cannot reopen prose.
    _begin_short_write_cas(db)
    chapter = db.get(Chapter, chapter_id)
    if chapter is not None:
        db.refresh(chapter)
    if chapter is None:
        raise HTTPException(status_code=404, detail="chapter not found")
    if chapter.status == "finalized":
        raise HTTPException(status_code=409, detail={"code": "chapter_finalized", "message": "请先重新编辑本章"})
    from app.services.production_context import production_readiness

    readiness = production_readiness(db, chapter)
    if not readiness["is_complete"] and payload.acknowledged_context_token != readiness["context_token"]:
        raise _memory_context_incomplete(readiness)
    try:
        validate_character_preflight(db, chapter)
    except CharacterPreflightError as exc:
        raise HTTPException(
            status_code=409,
            detail={"code": exc.code, "message": exc.message, "details": exc.details},
        ) from exc

    live_job = write_registry.get_live(chapter_id)
    if live_job is not None:
        if not payload.replace_draft or live_job.kind not in {"write", "check"}:
            raise HTTPException(status_code=409, detail={"code": "write_running", "message": "写作正在进行"})
    from app.services.chapter_continuity import distant_candidates
    from app.services.context import source_selector_user_message
    candidates = distant_candidates(db, chapter)
    budget = memory_budget()
    bible_snapshot = chapter.user_prompt
    bible_sha256 = hashlib.sha256(bible_snapshot.encode()).hexdigest()
    # A previous-ending excerpt is deterministic context, not a historical
    # choice. Do not parse/call an otherwise unused Selector binding for it.
    from app.services.production_context import rewrite_reference_key, reusable_write_memory

    reference_key = rewrite_reference_key(db, chapter, candidates)
    reused_memory = reusable_write_memory(db, chapter, reference_key)
    needs_selector = reused_memory is None and any(block.memory_type != "previous_ending" for block in candidates)
    memory_selector_client = memory_selector_resolver(db, chapter.id) if needs_selector else None
    selector_message = ""
    selector_input_snapshot: dict[str, object] | None = None
    if memory_selector_client is not None:
        from app.services.production_context import freeze_selector_input

        selector_input_snapshot = freeze_selector_input(db, chapter, candidates)
        selector_message = source_selector_user_message(
            chapter, candidates, budget,
            dynamic_fields_by_character=selector_input_snapshot["prior_state"],
            unknown_state_slots=selector_input_snapshot["unknown_state_slots"],
        )
    baseline_text = chapter.draft_text
    baseline_status = "draft_ready" if baseline_text.strip() else "draft"
    job_id = uuid_str()
    run = JobRun(
        id=job_id,
        chapter_id=chapter.id,
        kind="write",
        phase="selecting_memory" if memory_selector_client is not None else "writing",
        bible_sha256=bible_sha256,
        chapter_write_generation=chapter.write_generation,
        model_binding_snapshot={
            "memory_selector": _model_snapshot(memory_selector_client) if memory_selector_client is not None else {"skipped": "reused_reference" if reused_memory is not None else "no_memory_candidates"},
            "writer": _model_snapshot(writer_client),
            "checker": _model_snapshot(checker_client),
        },
    )
    job = WriteJob(
        chapter_id=chapter.id,
        job_id=job_id,
        kind="write",
        memory_selector=(
            MemorySelectorAgent(memory_selector_client, get_persona(db, "memory_selector", book_id=chapter.book_id))
            if memory_selector_client is not None else None
        ),
        writer=WriterAgent(writer_client, get_persona(db, "writer", book_id=chapter.book_id), legacy=True),
        checker=CheckerAgent(checker_client, get_persona(db, "checker", book_id=chapter.book_id)),
        selector_user_message=selector_message,
        memory_candidates=candidates,
        memory_budget=budget,
        baseline_text=baseline_text,
        baseline_status=baseline_status,
        bible_snapshot=bible_snapshot,
        bible_sha256=bible_sha256,
        chapter_write_generation=chapter.write_generation,
        selector_input_snapshot=selector_input_snapshot,
        reused_memory_manifest=reused_memory,
        rewrite_reference_key=reference_key,
    )
    try:
        # Complete fallible input/configuration preparation before replacing
        # a live owner. Transfer the slot atomically, never through an empty
        # interval in which an accept could acquire it.
        if live_job is not None:
            write_registry.reserve(job, replace=live_job)
        else:
            write_registry.reserve(job)
    except WriteJobConflict:
        db.rollback()
        raise HTTPException(status_code=409, detail={"code": "write_running", "message": "写作正在进行"})
    try:
        if live_job is not None and live_job.cancel_event.is_set():
            # No worker join or second writer Session while this request owns
            # SQLite's lock. Both jobs' durable states change together.
            _apply_job_phase(db, live_job.job_id, "cancelled")
            invalidate_writer_inputs(db, [chapter])
            run.chapter_write_generation = chapter.write_generation
            job.chapter_write_generation = chapter.write_generation
        elif live_job is None:
            # A fresh Writer job is also a newer chapter decision. Without
            # this claim, an older failed hidden candidate can remain eligible
            # and later replace the prose this Writer just produced.
            _claim_chapter_operation(db, chapter)
            run.chapter_write_generation = chapter.write_generation
            job.chapter_write_generation = chapter.write_generation
        db.add(run)
        chapter.status = "writing"
        bump_content_revision(chapter)
        db.commit()
        write_registry.launch(job, database.SessionLocal)
    except Exception:
        # Reservation is deliberately published before this transaction
        # commits.  A failed commit or thread launch has no worker to release
        # it, so repair any durable row and end this exact in-memory owner.
        db.rollback()
        try:
            if live_job is not None and live_job.cancel_event.is_set():
                # A rolled-back replacement left the cancelled worker's old
                # durable row alive. Repair its exact generation as well.
                fail_unlaunched_job(
                    database.SessionLocal, live_job, error_code="write_start_failed",
                    error_message="替换写作任务未能启动，原正文已保留，请重试",
                )
            if write_registry.is_current(job):
                fail_unlaunched_job(
                    database.SessionLocal,
                    job,
                    error_code="write_start_failed",
                    error_message="写作任务未能启动，请重试",
                )
        finally:
            if write_registry.is_current(job):
                # A persistent disk/SQLite failure can also make the recovery
                # Session fail.  Its durable row is then handled at startup,
                # but this exact in-memory reservation must never strand the
                # chapter behind write_running.
                job.mark_terminal("failed")
        raise
    return WriteJobStatus(
        chapter_id=chapter.id,
        job_id=job_id,
        kind="write",
        phase="selecting_memory" if memory_selector_client is not None else "writing",
        memory_context={"context_limitations": readiness["context_limitations"]},
    )


@router.get("/chapters/{chapter_id}/job", response_model=WriteJobStatus)
def chapter_job(chapter_id: str, db: Session = Depends(get_db)) -> WriteJobStatus:
    # Read the run before the chapter so a terminal row and its chapter snapshot
    # are observed in the same order used by the worker's atomic terminal commit.
    run = db.scalars(
        select(JobRun)
        .where(JobRun.chapter_id == chapter_id)
        .order_by(JobRun.created_at.desc(), JobRun.id.desc())
    ).first()
    chapter = db.get(Chapter, chapter_id)
    if chapter is None:
        raise HTTPException(status_code=404, detail="chapter not found")
    live_job = write_registry.get_live(chapter_id)
    if live_job is not None and (not live_job.job_id or run is None or run.id != live_job.job_id):
        # reserve() necessarily happens before the request transaction commits.
        # A second client can therefore receive write_running and query /job in
        # the tiny window where the registry knows the new job but SQLite still
        # exposes the previous terminal row. Return a stable non-terminal
        # snapshot so that client can adopt and poll the real job instead of
        # treating the stale row as its outcome.
        draft = live_job.checker_snapshot.get("draft", {}) if isinstance(live_job.checker_snapshot, dict) else {}
        checker_target = (
            "visible_draft" if (live_job.kind == "check" or live_job.protocol_version == VISIBLE_DRAFT_PROTOCOL)
            and draft.get("source") == "chapter"
            else "generated_candidate" if live_job.kind == "check" and draft.get("source") == "candidate"
            else None
        )
        return WriteJobStatus(
            chapter_id=chapter_id,
            job_id=live_job.job_id or None,
            kind=live_job.kind,
            phase=live_job.phase,
            checker_target=checker_target,
        )
    if run is None:
        return WriteJobStatus(chapter_id=chapter_id, kind="write", phase="idle")
    return _job_status_from_run(chapter, run, _visible_checker_result(db, chapter), db)


@router.post("/chapters/{chapter_id}/write/cancel", response_model=ChapterRead)
def cancel_write(
    chapter_id: str, db: Session = Depends(get_db), payload: WriteCancelRequest | None = None,
) -> ChapterRead:
    job = write_registry.get_live(chapter_id)
    if payload is not None and (job is None or job.job_id != payload.job_id):
        chapter = db.get(Chapter, chapter_id)
        if chapter is None:
            raise HTTPException(status_code=404, detail="chapter not found")
        return _chapter_read(chapter)
    if job is not None and job.protocol_version == VISIBLE_DRAFT_PROTOCOL:
        return _cancel_visible_job(chapter_id, db, job)
    job_id = job.job_id if job is not None else ""
    kind = job.kind if job is not None else ""
    generation = job.chapter_write_generation if job is not None else None
    archive_revision_id = job.archive_revision_id if job is not None else ""
    cancelled = False
    if job is not None:
        cancelled = write_registry.cancel(job, discard=True)
        if job.thread is not None:
            job.thread.join(timeout=8)
    db.expire_all()
    _begin_short_write_cas(db)
    chapter = db.get(Chapter, chapter_id)
    if chapter is None:
        raise HTTPException(status_code=404, detail="chapter not found")
    run = db.get(JobRun, job_id) if cancelled and job_id else None
    target_current = run is not None and run.chapter_id == chapter_id and run.kind == kind
    latest_job_id = db.scalar(select(JobRun.id).where(
        JobRun.chapter_id == chapter_id,
    ).order_by(JobRun.created_at.desc(), JobRun.id.desc()).limit(1))
    owns_chapter = target_current and latest_job_id == job_id
    # The cancelled handle is terminal before join starts, so another request
    # can already own this chapter. Only the frozen Writer generation may be
    # invalidated; never perform a chapter-wide cancellation after the wait.
    if owns_chapter and kind == "write" and generation is not None and chapter.write_generation == generation:
        chapter.write_generation += 1
        if chapter.status == "writing":
            chapter.status = "draft_ready" if chapter.draft_text.strip() else "draft"
        bump_content_revision(chapter)
    if target_current and kind == "extract" and archive_revision_id:
        revision = db.get(ChapterArchiveRevision, archive_revision_id)
        if (revision is not None and revision.chapter_id == chapter_id
                and run.archive_revision_id == archive_revision_id
                and revision.status in {"pending", "extracting"}):
            revision.status = "failed"
            revision.error_code = "archive_cancelled"
            revision.error_message = "归档任务已取消"
            revision.finished_at = utc_now()
            latest_revision_id = db.scalar(select(ChapterArchiveRevision.id).where(
                ChapterArchiveRevision.chapter_id == chapter_id,
            ).order_by(ChapterArchiveRevision.revision.desc()).limit(1))
            if owns_chapter and latest_revision_id == archive_revision_id and chapter.status == "finalized":
                chapter.archive_status = "complete" if chapter.active_archive_revision_id else "failed"
                bump_content_revision(chapter)
    # Check cancellation never changes visible prose or acceptance. The exact
    # target's audit terminal is independent of whoever now owns the chapter.
    # Record the terminal row only after the chapter has reached its restored
    # baseline. This ordering makes outcome_current deterministic even when the
    # worker did not finish within the bounded join above.
    db.flush()
    if target_current:
        _apply_job_phase(db, job_id, "cancelled")
    db.commit()
    db.refresh(chapter)
    return _chapter_read(chapter)


def _cancel_visible_job(chapter_id: str, db: Session, job: WriteJob) -> ChapterRead:
    # Use the same SQLite/registry order as admission. A delayed request can
    # affect only this job's durable row and never an intervening owner.
    _begin_short_write_cas(db)
    chapter = db.get(Chapter, chapter_id)
    if chapter is None:
        raise HTTPException(status_code=404, detail="chapter not found")
    run = db.get(JobRun, job.job_id)

    def persist() -> bool:
        if run is None or run.phase in TERMINAL_PHASES:
            return False
        if job.kind == "write" and chapter.write_generation == job.chapter_write_generation and chapter.status == "writing":
            chapter.status = "draft_ready" if chapter.draft_text.strip() else "draft"
            bump_content_revision(chapter)
        _apply_job_phase(db, job.job_id, "cancelled", error_code="job_cancelled", error_message="任务已取消")
        db.commit()
        return True

    if write_registry.finish_if_current(job, persist, phase="cancelled"):
        job.cancel_event.set()
    return _chapter_read(chapter)
