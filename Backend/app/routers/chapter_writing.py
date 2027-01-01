"""Chapter task progress and cancellation by task identity."""

from __future__ import annotations

from fastapi import APIRouter, Depends, HTTPException
from sqlalchemy import select
from sqlalchemy.orm import Session

from app.db import get_db
from app.models import Chapter, JobRun
from app.routers.chapter_responses import _chapter_read, _job_status_from_run, _visible_checker_result
from app.schemas.chapter import ChapterRead, WriteCancelRequest, WriteJobStatus
from app.services.content_revisions import begin_sqlite_write_cas, bump_content_revision
from app.services.write_jobs import TERMINAL_PHASES, VISIBLE_DRAFT_PROTOCOL, _apply_job_phase, write_registry


router = APIRouter()


@router.get("/chapters/{chapter_id}/job", response_model=WriteJobStatus)
def chapter_job(chapter_id: str, db: Session = Depends(get_db)) -> WriteJobStatus:
    # Observe the latest run before the chapter it may have updated.
    run = db.scalars(
        select(JobRun)
        .where(
            JobRun.chapter_id == chapter_id,
            (JobRun.kind == "accept") | (
                JobRun.model_binding_snapshot["protocol_version"].as_string() == VISIBLE_DRAFT_PROTOCOL
            ),
        )
        .order_by(JobRun.created_at.desc(), JobRun.id.desc())
    ).first()
    chapter = db.get(Chapter, chapter_id)
    if chapter is None:
        raise HTTPException(status_code=404, detail="chapter not found")
    live = write_registry.get_live(chapter_id)
    if live is not None and (run is None or run.id != live.job_id):
        # Admission reserves the registry slot before its database commit.
        return WriteJobStatus(
            chapter_id=chapter_id, job_id=live.job_id, kind=live.kind, phase=live.phase,
            checker_target="visible_draft" if live.kind == "check" else None,
        )
    if run is None:
        return WriteJobStatus(chapter_id=chapter_id, kind="write", phase="idle",
                              visible_checker_result=_visible_checker_result(db, chapter))
    return _job_status_from_run(chapter, run, _visible_checker_result(db, chapter))


@router.post("/chapters/{chapter_id}/write/cancel", response_model=ChapterRead)
def cancel_write(chapter_id: str, payload: WriteCancelRequest, db: Session = Depends(get_db)) -> ChapterRead:
    live = write_registry.get_live(chapter_id)
    if live is not None and live.job_id == payload.job_id and live.kind in {"write", "check", "reader"}:
        begin_sqlite_write_cas(db)
    chapter = db.get(Chapter, chapter_id)
    if chapter is None:
        raise HTTPException(status_code=404, detail="chapter not found")
    if live is None or live.job_id != payload.job_id or live.kind not in {"write", "check", "reader"}:
        return _chapter_read(chapter)

    def persist() -> bool:
        run = db.get(JobRun, live.job_id)
        if run is None or run.phase in TERMINAL_PHASES or run.chapter_id != chapter.id:
            return False
        if live.kind == "write" and chapter.write_generation == live.chapter_write_generation and chapter.status == "writing":
            chapter.status = "draft_ready" if chapter.draft_text.strip() else "draft"
            bump_content_revision(chapter)
        _apply_job_phase(db, run.id, "cancelled", error_code="job_cancelled", error_message="任务已取消")
        db.commit()
        return True

    if write_registry.finish_if_current(live, persist, phase="cancelled"):
        live.cancel_event.set()
    return _chapter_read(chapter)
