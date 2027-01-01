"""Version 3 acceptance of the author-visible chapter."""

from __future__ import annotations

from fastapi import APIRouter, Depends, Header, HTTPException
from sqlalchemy import select
from sqlalchemy.orm import Session

from app.db import get_db
from app.models import Chapter, JobRun
from app.models.entities import utc_now, uuid_str
from app.routers.chapter_operations import _begin_short_write_cas
from app.routers.chapter_responses import _chapter_read, _visible_checker_result
from app.schemas.chapter import CheckerAcceptRequest, WriteJobStatus
from app.services.content_revisions import bump_content_revision, require_matching_revision
from app.services.context import draft_fingerprint, draft_violations
from app.services.search_index import index_chapter
from app.services.write_jobs import TERMINAL_PHASES, VISIBLE_DRAFT_PROTOCOL, WriteJob, WriteJobConflict, write_registry


router = APIRouter()


def _check_acceptance(db: Session, chapter: Chapter, payload: CheckerAcceptRequest) -> dict | None:
    violations = draft_violations(chapter.draft_text, "manual_edit")
    blocking = [item for item in violations if item["code"] == "empty_body"]
    if blocking:
        raise HTTPException(status_code=409, detail={
            "code": "accept_preflight_failed",
            "message": "正文为空，请先填写正文",
            "violations": blocking,
        })

    review = _visible_checker_result(db, chapter)
    passed = review is not None and review.get("verdict") == "passed"
    if not passed and not payload.override_checker:
        raise HTTPException(status_code=409, detail={
            "code": "checker_override_required",
            "message": "当前正文的审稿未通过或没有有效结论，请复查或明确忽略后接受",
        })
    if violations and not payload.allow_short_draft:
        raise HTTPException(status_code=409, detail={
            "code": "short_draft_confirmation_required",
            "message": "正文不足 4000 字，请明确确认接受作者自带短稿",
            "violations": violations,
        })
    audit = {}
    if not passed:
        audit["override"] = True
        if review is not None:
            audit["input_fingerprint"] = review["input_fingerprint"]
    if violations:
        audit["allow_short_draft"] = True
    return audit or None


def _finalize(db: Session, chapter_id: str, job_id: str, payload: CheckerAcceptRequest, if_match: str) -> WriteJobStatus:
    _begin_short_write_cas(db)
    chapter = db.get(Chapter, chapter_id)
    if chapter is None:
        raise HTTPException(status_code=404, detail="chapter not found")
    require_matching_revision(chapter, if_match, resource_type="chapter", resource_id=chapter.id, db=db)
    if chapter.status == "finalized":
        raise HTTPException(status_code=409, detail={"code": "chapter_finalized", "message": "章节已定稿"})
    active_job = db.scalar(select(JobRun.id).where(
        JobRun.chapter_id == chapter_id, JobRun.phase.notin_(TERMINAL_PHASES),
    ).limit(1))
    if active_job is not None:
        raise HTTPException(status_code=409, detail={"code": "write_running", "message": "当前任务正在进行"})

    audit = _check_acceptance(db, chapter, payload)
    chapter.status = "finalized"
    chapter.write_generation += 1
    bump_content_revision(chapter)
    index_chapter(db, chapter)

    now = utc_now()
    chapter.updated_at = now
    db.add(JobRun(
        id=job_id, chapter_id=chapter.id, kind="accept", phase="done",
        checker_result=audit, draft_fingerprint=draft_fingerprint(chapter, chapter.draft_text),
        chapter_write_generation=chapter.write_generation, finished_at=now,
        model_binding_snapshot={"protocol_version": VISIBLE_DRAFT_PROTOCOL},
    ))
    result = WriteJobStatus(
        chapter_id=chapter.id, job_id=job_id, outcome_current=True, kind="accept", phase="done",
        chapter=_chapter_read(chapter), checker_result=audit,
    )
    db.commit()
    return result


@router.post("/chapters/{chapter_id}/v3/accept", response_model=WriteJobStatus)
def accept_visible_draft(
    chapter_id: str,
    payload: CheckerAcceptRequest = CheckerAcceptRequest(),
    db: Session = Depends(get_db),
    if_match: str | None = Header(default=None, alias="If-Match"),
) -> WriteJobStatus:
    if not isinstance(if_match, str) or not if_match.strip():
        raise HTTPException(status_code=428, detail={
            "code": "write_precondition_required", "message": "接受正文需要当前章节版本，请同步后重试",
        })
    reservation = WriteJob(chapter_id=chapter_id, job_id=uuid_str(), kind="accept")
    try:
        write_registry.reserve(reservation)
    except WriteJobConflict as exc:
        raise HTTPException(status_code=409, detail={"code": "write_running", "message": "当前任务正在进行"}) from exc

    result: WriteJobStatus | None = None

    def finalize() -> None:
        nonlocal result
        result = _finalize(db, chapter_id, reservation.job_id, payload, if_match)

    try:
        if not write_registry.finish_if_current(reservation, finalize, phase="done") or result is None:
            raise HTTPException(status_code=409, detail={"code": "accept_cancelled", "message": "接受操作已取消"})
        return result
    except Exception:
        db.rollback()
        reservation.mark_terminal("failed")
        raise
