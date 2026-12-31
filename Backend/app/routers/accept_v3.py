"""Version 3 acceptance of the author-visible chapter."""

from __future__ import annotations

import hashlib

from fastapi import APIRouter, Depends, Header, HTTPException
from sqlalchemy import select
from sqlalchemy.orm import Session

from app.db import get_db
from app.models import Chapter, JobRun
from app.models.entities import utc_now, uuid_str
from app.routers.chapter_archives import _ACCEPT_BLOCKING_VIOLATIONS, _violation_summary
from app.routers.chapter_operations import _begin_short_write_cas
from app.routers.chapter_responses import _chapter_read, _current_candidate
from app.schemas.chapter import CheckerAcceptRequest, WriteJobStatus
from app.services.archive_v2 import invalidate_archive_if_input_changed, invalidate_downstream_archives
from app.services.character_state_projection import rebuild_book_projection
from app.services.checker_validation import IDENTITY_ISSUE_KINDS
from app.services.content_revisions import bump_content_revision, require_matching_revision
from app.services.context import draft_fingerprint, draft_violations
from app.services.production_context import (
    PRODUCTION_INPUT_V4,
    _all_characters,
    _name_hits,
    is_frozen_input_current,
    normalized_exemptions,
)
from app.services.search_index import rebuild_book_search_index
from app.services.write_jobs import TERMINAL_PHASES, WriteJob, WriteJobConflict, write_registry


router = APIRouter()


def _current_review(db: Session, chapter: Chapter) -> dict | None:
    candidate = _current_candidate(db, chapter)
    if candidate is None or candidate.draft_text != chapter.draft_text:
        return None
    snapshot = candidate.checker_input_snapshot
    result = candidate.checker_result
    if not isinstance(snapshot, dict) or not isinstance(result, dict):
        return None
    draft = snapshot.get("draft")
    fingerprint = snapshot.get("input_fingerprint")
    verdict = result.get("verdict")
    issues = result.get("issues")
    if (
        snapshot.get("protocol_version") != PRODUCTION_INPUT_V4
        or not isinstance(draft, dict) or draft.get("source") != "chapter"
        or draft.get("sha256") != hashlib.sha256(chapter.draft_text.encode()).hexdigest()
        or not fingerprint or candidate.checker_input_fingerprint != fingerprint
        or not candidate.draft_fingerprint or result.get("draft_fingerprint") != candidate.draft_fingerprint
        or result.get("input_fingerprint") != fingerprint
        or not candidate.latest_checker_attempt_id or result.get("check_attempt_id") != candidate.latest_checker_attempt_id
        or result.get("status") == "unavailable"
        or verdict not in ("passed", "suspect", "violation")
        or not isinstance(issues, list)
        or not isinstance(result.get("name_uses"), list)
    ):
        return None
    if (verdict == "passed" and issues) or (verdict != "passed" and not issues):
        return None
    return result if is_frozen_input_current(db, chapter, snapshot) else None


def _check_acceptance(db: Session, chapter: Chapter, payload: CheckerAcceptRequest) -> dict | None:
    violations = draft_violations(db, chapter, chapter.draft_text, "manual_edit")
    blocking = [item for item in violations if item["code"] in _ACCEPT_BLOCKING_VIOLATIONS]
    if blocking:
        raise HTTPException(status_code=409, detail={
            "code": "accept_preflight_failed",
            "message": f"正文未通过确定性校验，未接受：{_violation_summary(blocking)}",
            "violations": blocking,
        })

    # Use the current name directory and chapter authorization even if this
    # chapter has never had a candidate, review or Reader background.
    hits = _name_hits(
        [("draft", chapter.draft_text), ("bible", chapter.user_prompt)],
        _all_characters(db, chapter),
        {link.character_id for link in chapter.character_links},
        set(normalized_exemptions(chapter.exempted_character_names)),
    )
    review = _current_review(db, chapter)
    if review is not None:
        ordinary_ids = {
            use["hit_id"] for use in review["name_uses"]
            if isinstance(use, dict) and use.get("classification") == "ordinary_word"
            and isinstance(use.get("hit_id"), str)
        }
        identity_failed = (
            ordinary_ids != {hit["hit_id"] for hit in hits}
            or len(review["name_uses"]) != len(hits)
            or bool(review.get("identity_issues"))
            or any(isinstance(issue, dict) and isinstance(issue.get("kind"), str)
                   and issue["kind"] in IDENTITY_ISSUE_KINDS for issue in review["issues"])
        )
        if identity_failed:
            raise HTTPException(status_code=409, detail={
                "code": "accept_identity_unresolved",
                "message": "正文或 Bible 含未解决的人物身份或授权问题，请调整人物选择、豁免或正文后复查",
            })
    if hits and review is None:
        raise HTTPException(status_code=409, detail={
            "code": "checker_identity_check_required",
            "message": "正文或 Bible 含需要辨别的人名，请先完成有效复查。忽略审稿意见不能绕过人物授权",
        })

    passed = review is not None and review["verdict"] == "passed"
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
    had_archive = bool(chapter.active_archive_revision_id or chapter.legacy_archive_eligible)
    if had_archive:
        invalidate_archive_if_input_changed(db, chapter, force=True)
    chapter.archive_status = "direct"
    chapter.archive_input_fingerprint = None
    chapter.status = "finalized"
    chapter.write_generation += 1
    bump_content_revision(chapter)
    if had_archive:
        db.flush()
        for downstream_id in invalidate_downstream_archives(db, chapter.book_id, after_index=chapter.index):
            downstream = db.get(Chapter, downstream_id)
            if downstream is not None:
                bump_content_revision(downstream)
        rebuild_book_projection(db, chapter.book_id)
        rebuild_book_search_index(db, chapter.book_id)

    now = utc_now()
    chapter.updated_at = now
    db.add(JobRun(
        id=job_id, chapter_id=chapter.id, kind="accept", phase="done",
        checker_result=audit, draft_fingerprint=draft_fingerprint(chapter, chapter.draft_text),
        chapter_write_generation=chapter.write_generation, finished_at=now,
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
