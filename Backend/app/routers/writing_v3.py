"""Start current writing and Reader operations using the chapter revision."""

from __future__ import annotations

from fastapi import APIRouter, Depends, Header, HTTPException, Request
from sqlalchemy.orm import Session

from app import db as database
from app.db import get_db
from app.llm import factory
from app.models import Chapter, JobRun
from app.models.entities import uuid_str
from app.routers.chapter_operations import _claim_chapter_operation, _model_snapshot
from app.routers.chapter_responses import _chapter_read
from app.schemas.chapter import ChapterTaskRequest, ReaderBackgroundRead, WriteJobStatus, WriteRequest
from app.services.content_revisions import begin_sqlite_write_cas, bump_content_revision, require_matching_revision
from app.services.personas import get_persona
from app.services.reader_context import has_reader_history, reader_background, reader_input_key
from app.services.write_jobs import (
    VISIBLE_DRAFT_PROTOCOL,
    WriteJobConflict,
    _apply_job_phase,
    fail_unlaunched_job,
    write_registry,
)
from app.services.writing_v3 import VisibleDraftJob, bind_manual_check, run_visible_draft_job

router = APIRouter()


def _get_chapter(db: Session, chapter_id: str) -> Chapter:
    chapter = db.get(Chapter, chapter_id)
    if chapter is None:
        raise HTTPException(status_code=404, detail="chapter not found")
    return chapter


def _model_resolver(request: Request):
    providers = {"reader": factory.get_reader_client, "writer": factory.get_writer_client, "checker": factory.get_checker_client}
    overrides = {role: request.app.dependency_overrides.get(provider) for role, provider in providers.items()}

    def resolve(role: str, db: Session, chapter: Chapter):
        override = overrides[role]
        client = override() if override is not None else providers[role](chapter_id=chapter.id, db=db)
        return client, get_persona(db, role, book_id=chapter.book_id), _model_snapshot(client)

    return resolve


def _start(
    chapter_id: str, request: Request, db: Session, if_match: str | None, *, kind: str,
    replace_draft: bool = False,
) -> WriteJobStatus:
    begin_sqlite_write_cas(db)
    chapter = _get_chapter(db, chapter_id)
    if not require_matching_revision(chapter, if_match, resource_type="chapter", resource_id=chapter_id, db=db):
        raise HTTPException(status_code=428, detail={"code": "write_precondition_required", "message": "请先同步当前章节版本"})
    if chapter.status == "finalized" and kind != "reader":
        raise HTTPException(status_code=409, detail={"code": "chapter_finalized", "message": "请先重新编辑本章"})
    if kind == "check" and not chapter.draft_text.strip():
        raise HTTPException(status_code=409, detail={"code": "empty_body", "message": "请先填写正文"})
    live = write_registry.get_live(chapter_id)
    running = HTTPException(status_code=409, detail={"code": "write_running", "message": "本章已有任务正在进行"})
    if live is not None and (kind != "write" or not replace_draft or live.kind not in {"write", "check"}):
        raise running

    key = reader_input_key(db, chapter)
    has_history = has_reader_history(db, chapter)
    background = None
    if kind != "reader":
        if has_history:
            cached = reader_background(db, chapter, key=key)
            if not cached["stale"]:
                background = cached["text"]
        else:
            background = ""
    if kind == "check" and background is None:
        raise HTTPException(status_code=409, detail={
            "code": "reader_background_required", "message": "请先刷新本章背景，再复查当前正文",
        })

    resolve_model = _model_resolver(request)
    if has_history and background is None:
        # Surface a missing/incompatible Reader immediately before reserving
        # this chapter. The worker re-resolves inside its frozen-input proof.
        resolve_model("reader", db, chapter)
    job = VisibleDraftJob(
        chapter, uuid_str(), kind, key=key, has_history=has_history, background=background,
        resolve_model=resolve_model,
    )
    try:
        write_registry.reserve(job, replace=live)
    except WriteJobConflict:
        raise running from None

    phase = job.phase
    start_chapter = None
    try:
        if live is not None and live.cancel_event.is_set():
            _apply_job_phase(db, live.job_id, "cancelled", error_code="job_replaced", error_message="旧任务已替换")
        if kind in {"write", "check"}:
            _claim_chapter_operation(db, chapter)
            job.chapter_write_generation = chapter.write_generation
        run = JobRun(
            id=job.job_id, chapter_id=chapter_id, kind=kind, phase=phase,
            bible_sha256=job.bible_sha256, chapter_write_generation=job.chapter_write_generation,
            model_binding_snapshot={"protocol_version": VISIBLE_DRAFT_PROTOCOL},
        )
        db.add(run)
        if kind == "write":
            chapter.status = "writing"
            bump_content_revision(chapter)
        elif kind == "check":
            db.flush()
            bind_manual_check(db, chapter, job, run)
            start_chapter = _chapter_read(chapter)
        db.commit()
        write_registry.launch(job, database.SessionLocal, target=run_visible_draft_job)
    except Exception:
        db.rollback()
        try:
            for target in (live, job):
                if target is job or (target is not None and target.cancel_event.is_set()):
                    fail_unlaunched_job(
                        database.SessionLocal, target, error_code="writing_start_failed", error_message="任务未能启动，请重试",
                    )
        finally:
            job.mark_terminal("failed")
        raise

    return WriteJobStatus(
        chapter_id=chapter_id, job_id=job.job_id, kind=kind, phase=phase,
        checker_target="visible_draft" if kind == "check" else None, chapter=start_chapter,
    )


@router.post("/chapters/{chapter_id}/v3/write", response_model=WriteJobStatus)
def start_write(
    chapter_id: str, request: Request, payload: WriteRequest = WriteRequest(), db: Session = Depends(get_db),
    if_match: str | None = Header(default=None, alias="If-Match"),
) -> WriteJobStatus:
    return _start(chapter_id, request, db, if_match, kind="write", replace_draft=payload.replace_draft)


@router.post("/chapters/{chapter_id}/v3/check/start", response_model=WriteJobStatus)
def start_check(
    chapter_id: str, request: Request, _payload: ChapterTaskRequest = ChapterTaskRequest(), db: Session = Depends(get_db),
    if_match: str | None = Header(default=None, alias="If-Match"),
) -> WriteJobStatus:
    return _start(chapter_id, request, db, if_match, kind="check")


@router.post("/chapters/{chapter_id}/v3/background/refresh", response_model=WriteJobStatus)
def refresh_background(
    chapter_id: str, request: Request, _payload: ChapterTaskRequest = ChapterTaskRequest(), db: Session = Depends(get_db),
    if_match: str | None = Header(default=None, alias="If-Match"),
) -> WriteJobStatus:
    return _start(chapter_id, request, db, if_match, kind="reader")


@router.get("/chapters/{chapter_id}/v3/background", response_model=ReaderBackgroundRead)
def read_background(chapter_id: str, db: Session = Depends(get_db)) -> ReaderBackgroundRead:
    return ReaderBackgroundRead(**reader_background(db, _get_chapter(db, chapter_id)))
