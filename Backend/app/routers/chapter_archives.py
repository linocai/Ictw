"""Acceptance and independent archive launch, compensation and retry."""

from __future__ import annotations

import hashlib
from collections.abc import Callable

from fastapi import APIRouter, Depends, Header, HTTPException, Request
from sqlalchemy import select
from sqlalchemy.orm import Session

from app import db as database
from app.agents.extractor import ExtractorAgent
from app.db import get_db
from app.llm.factory import LLMConfigurationError, get_extractor_client
from app.models import Chapter, ChapterArchiveRevision, JobRun
from app.models.entities import uuid_str
from app.routers.chapter_operations import _begin_short_write_cas, _model_snapshot
from app.routers.chapter_responses import (
    _chapter_read,
    _current_candidate,
    _job_status_from_run,
    _redacted_checker_result,
)
from app.schemas.chapter import ArchiveRetryRequest, CheckerAcceptRequest, WriteJobStatus
from app.services.archive_v2 import (
    archive_input_fingerprint,
    build_archive_user_message,
    create_archive_revision,
)
from app.services.character_state_projection import projected_state_before_chapter
from app.services.checker_validation import public_context_limitations
from app.services.content_revisions import bump_content_revision, require_matching_revision
from app.services.context import draft_fingerprint, draft_violations
from app.services.personas import get_persona
from app.services.write_jobs import WriteJob, WriteJobConflict, _apply_job_phase, write_registry


router = APIRouter()


# Deterministic violations that no override may wave through on accept: an
# unattributable character name corrupts the archive rather than expressing an
# authorial choice. Length-class codes stay overridable on purpose.
_ACCEPT_BLOCKING_VIOLATIONS = {"empty_body", "unselected_character", "ambiguous_character"}


def _require_legacy_archive_eligible(chapter: Chapter) -> None:
    if chapter.archive_status == "direct":
        raise HTTPException(status_code=409, detail={
            "code": "archive_not_applicable",
            "message": "章节已直接定稿，无需整理旧版记忆",
        })


def get_lazy_extractor_resolver(request: Request) -> Callable[[Session, str], object]:
    """Resolve Extractor only after an accepted chapter is committed.

    FastAPI resolves ordinary dependencies before entering a route, which made
    an Extractor configuration error reject an otherwise valid acceptance.
    Keep the established ``get_extractor_client`` override usable by tests and
    supervised fixtures while making the actual client resolution lazy.
    """
    override = request.app.dependency_overrides.get(get_extractor_client)
    if override is not None:
        return lambda _db, _chapter_id: override()
    return lambda session, chapter_id: get_extractor_client(chapter_id=chapter_id, db=session)


def _violation_summary(violations: list[dict]) -> str:
    """Fold the deterministic messages into the top-level 409 message.

    Clients that predate the `violations` key still render `message`, so the
    offending character name has to travel in the sentence itself rather than
    only in the structured payload.
    """
    return "；".join(
        item["message"] for item in violations if isinstance(item.get("message"), str)
    )


def _has_current_checker_override(
    db: Session,
    chapter: Chapter,
    snapshot: dict,
) -> bool:
    """Return whether the user already approved this exact writing input.

    Extractor failures must not erase a deliberate Bible-check override.  The
    approval is kept in the existing immutable JobRun audit trail and scoped
    by the frozen production-input fingerprint.  This includes history,
    projection and selected-character dependencies that a draft fingerprint
    alone cannot see.
    """
    runs = db.scalars(
        select(JobRun)
        .where(
            JobRun.chapter_id == chapter.id,
            JobRun.kind == "extract",
        )
        .order_by(JobRun.created_at.desc(), JobRun.id.desc())
    ).all()
    for run in runs:
        if (run.checker_result or {}).get("override") is not True:
            continue
        if (run.checker_result or {}).get("input_fingerprint") == snapshot.get("input_fingerprint"):
            return True
    return False


def _archive_start_error(exc: Exception) -> tuple[str, str, dict]:
    if isinstance(exc, LLMConfigurationError):
        return exc.code, exc.message, {"agent_role": "extractor"}
    if isinstance(exc, HTTPException):
        detail = exc.detail if isinstance(exc.detail, dict) else {}
        return str(detail.get("code") or "archive_start_failed"), str(
            detail.get("message") or "归档配置暂时不可用，请修复后重试整理"
        ), {"agent_role": "extractor"}
    return "archive_start_failed", "归档暂时无法启动，请修复配置后重试整理", {"agent_role": "extractor"}


def _mark_archive_start_failed(job_id: str, code: str, message: str, context: dict) -> tuple[Chapter, JobRun]:
    """Finish a committed pending archive attempt without touching prose."""
    session = database.SessionLocal()
    try:
        # Reserve before the first proof read: a reopen or newer archive must
        # not commit between our ownership check and failure write-back.
        _begin_short_write_cas(session)
        run = session.get(JobRun, job_id)
        if run is None:
            raise RuntimeError("registered archive job disappeared")
        chapter = session.get(Chapter, run.chapter_id)
        revision = session.get(ChapterArchiveRevision, run.archive_revision_id)
        if chapter is None or revision is None:
            raise RuntimeError("registered archive data disappeared")
        latest_id = session.scalar(select(ChapterArchiveRevision.id).where(
            ChapterArchiveRevision.chapter_id == chapter.id,
        ).order_by(ChapterArchiveRevision.revision.desc()).limit(1))
        if not (
            run.phase in {"pending", "extracting"}
            and chapter.status == "finalized"
            and revision.chapter_id == chapter.id
            and revision.status in {"pending", "extracting"}
            and latest_id == revision.id
        ):
            return chapter, run
        from app.services.archive_v2 import mark_revision_failed

        mark_revision_failed(revision, chapter, error_code=code, error_message=message)
        bump_content_revision(chapter)
        _apply_job_phase(
            session, job_id, "failed", error_code=code, error_message=message,
            error_context={**context, "failure_stage": "extracting", "manuscript_state": "accepted"},
        )
        session.commit()
        session.refresh(chapter)
        session.refresh(run)
        return chapter, run
    finally:
        session.close()


def _start_archive_job(
    db: Session,
    chapter: Chapter,
    extractor_resolver: Callable[[Session, str], object],
    *,
    provenance: str,
    checker_result: dict | None = None,
    draft_check_fingerprint: str | None = None,
    accept_reservation: WriteJob | None = None,
) -> WriteJobStatus:
    """Accept/register first, then resolve and launch the Extractor.

    A rejected model configuration is an archive lifecycle failure, never a
    reason to undo an already authorized chapter acceptance.
    """
    # `/accept` reserves an in-memory admission slot *before* it takes its
    # SQLite final-proof lock.  Do not reacquire the registry while that DB
    # transaction is open; the slot already excludes a concurrent Writer.
    if accept_reservation is None and write_registry.get_live(chapter.id) is not None:
        raise HTTPException(status_code=409, detail={"code": "write_running", "message": "当前任务正在进行"})
    existing = db.scalars(
        select(JobRun)
        .where(
            JobRun.chapter_id == chapter.id,
            JobRun.kind == "extract",
            JobRun.phase.notin_(("done", "failed", "cancelled")),
        )
        .order_by(JobRun.created_at.desc(), JobRun.id.desc())
    ).first()
    if existing is not None:
        raise HTTPException(status_code=409, detail={"code": "archive_running", "message": "归档正在进行"})
    if provenance == "live":
        chapter.legacy_archive_eligible = False
        chapter.archive_status = "stale"
    selected_characters = [(link.character_id, link.character.name) for link in chapter.character_links]
    latest = db.scalars(
        select(ChapterArchiveRevision)
        .where(ChapterArchiveRevision.chapter_id == chapter.id)
        .order_by(ChapterArchiveRevision.revision.desc())
    ).first()
    previous_diagnostics: list[dict] | None = None
    if (
        latest is not None
        and latest.contract_version in {"archive-v2.1", "archive-v2.2"}
        and latest.input_fingerprint == archive_input_fingerprint(chapter, contract_version=latest.contract_version)
        and latest.diagnostics
    ):
        # The archive validator stores whitelist-shaped diagnostics only.  A
        # retry may use those as correction guidance for this unchanged prose,
        # but never an old raw model response or a different chapter input.
        previous_diagnostics = [dict(item) for item in latest.diagnostics if isinstance(item, dict)]
    prior_state, prior_state_uncertainties = projected_state_before_chapter(db, chapter)
    message = build_archive_user_message(
        chapter,
        prior_state,
        previous_diagnostics=previous_diagnostics,
        prior_state_uncertainties=prior_state_uncertainties,
    )
    revision = create_archive_revision(
        db,
        chapter,
        provenance=provenance,
        input_fingerprint=archive_input_fingerprint(chapter),
    )
    job_id = uuid_str()
    run = JobRun(
        id=job_id,
        chapter_id=chapter.id,
        kind="extract",
        phase="pending",
        checker_result=checker_result,
        bible_sha256=hashlib.sha256(chapter.user_prompt.encode()).hexdigest(),
        draft_fingerprint=draft_check_fingerprint,
        archive_revision_id=revision.id,
    )
    db.add(run)
    # This is the durable acceptance transaction.  No model configuration or
    # model call belongs before it.
    chapter.status = "finalized"
    bump_content_revision(chapter)
    db.commit()

    # The durable finalized chapter plus pending extract row now excludes a
    # second accept/write.  Release the admission slot only after that commit,
    # before registering the actual Extractor owner.
    if accept_reservation is not None:
        accept_reservation.mark_terminal("done")

    reserved_job: WriteJob | None = None
    try:
        extractor_client = extractor_resolver(db, chapter.id)
        extractor = ExtractorAgent(extractor_client, get_persona(db, "extractor", book_id=chapter.book_id))
        job = WriteJob(
            chapter_id=chapter.id,
            job_id=job_id,
            kind="extract",
            extractor=extractor,
            extractor_user_message=message,
            selected_characters=selected_characters,
            archive_revision_id=revision.id,
        )
        reserved_job = job
        write_registry.reserve(job)
        # The acceptance commit precedes slow configuration resolution. A
        # reopen/import may have ended this attempt meanwhile; do not trust
        # expire_on_commit=False objects from the acceptance Session.
        _begin_short_write_cas(db)
        db.expire_all()
        persisted = db.get(JobRun, job_id)
        current_chapter = db.get(Chapter, job.chapter_id)
        current_revision = db.get(ChapterArchiveRevision, job.archive_revision_id)
        latest_id = db.scalar(select(ChapterArchiveRevision.id).where(
            ChapterArchiveRevision.chapter_id == job.chapter_id,
        ).order_by(ChapterArchiveRevision.revision.desc()).limit(1))
        if not (
            persisted is not None and persisted.phase == "pending"
            and persisted.archive_revision_id == job.archive_revision_id
            and current_chapter is not None and current_chapter.status == "finalized"
            and current_revision is not None and current_revision.status == "pending"
            and current_revision.chapter_id == job.chapter_id and latest_id == current_revision.id
            and current_revision.input_fingerprint == archive_input_fingerprint(
                current_chapter, contract_version=current_revision.contract_version,
            )
        ):
            raise RuntimeError("archive registration is no longer current")
        persisted.phase = "extracting"
        persisted.model_binding_snapshot = {"extractor": _model_snapshot(extractor_client)}
        db.commit()
        write_registry.launch(job, database.SessionLocal)
    except Exception as exc:
        db.rollback()
        # `reserve()` publishes an in-memory exclusive owner before the
        # second durable registration commit.  A failure in that narrow gap
        # must release this exact owner or every archive retry remains stuck
        # behind write_running until process restart.
        if reserved_job is not None and write_registry.is_current(reserved_job):
            reserved_job.mark_terminal("failed")
        code, failure_message, context = _archive_start_error(exc)
        _mark_archive_start_failed(job_id, code, failure_message, context)
        # `_mark_archive_start_failed` owns and closes its recovery Session.
        # Reopen solely to render the accepted chapter while its relationships
        # are still attached; a detached Chapter must never lazy-load links.
        failure_session = database.SessionLocal()
        try:
            failed_run = failure_session.get(JobRun, job_id)
            failed_chapter = failure_session.get(Chapter, chapter.id)
            if failed_run is None or failed_chapter is None:
                raise RuntimeError("archive failure record disappeared")
            result = _job_status_from_run(failed_chapter, failed_run, db=failure_session)
            # HTTP success means prose is accepted even though the archive
            # start itself failed.
            result.chapter = _chapter_read(failed_chapter)
            return result
        finally:
            failure_session.close()

    return WriteJobStatus(
        chapter_id=chapter.id,
        job_id=job_id,
        kind="extract",
        phase="extracting",
        checker_result=_redacted_checker_result(run.checker_result),
    )


def _accept_chapter_after_reservation(
    chapter_id: str,
    payload: CheckerAcceptRequest,
    db: Session,
    extractor_resolver: Callable[[Session, str], object],
    *,
    if_match: str | None,
    accept_reservation: WriteJob,
) -> WriteJobStatus:
    # Keep every deterministic acceptance proof and the durable finalized /
    # pending-archive transition in one short transaction.  In SQLite a
    # SELECT-only Session is not a transaction, so this must precede the
    # first Chapter/Candidate read rather than merely the final UPDATE.
    _begin_short_write_cas(db)
    chapter = db.get(Chapter, chapter_id)
    if chapter is None:
        raise HTTPException(status_code=404, detail="chapter not found")
    require_matching_revision(
        chapter, if_match, resource_type="chapter", resource_id=chapter.id, db=db
    )
    _require_legacy_archive_eligible(chapter)
    if not chapter.draft_text.strip():
        raise HTTPException(status_code=409, detail="chapter has no draft text")
    from app.services.production_context import freeze_manual_checker_input, is_frozen_input_current

    candidate = _current_candidate(db, chapter)
    fingerprint = draft_fingerprint(chapter, chapter.draft_text)
    current_snapshot: dict | None = None
    current_check_evidence = False
    identity_resolved = False
    checker_current = False
    if candidate is not None and candidate.draft_text == chapter.draft_text:
        result = candidate.checker_result or {}
        snapshot = candidate.checker_input_snapshot
        snapshot_current = (
            isinstance(snapshot, dict)
            and candidate.checker_input_fingerprint == snapshot.get("input_fingerprint")
            and hashlib.sha256(candidate.draft_text.encode()).hexdigest() == snapshot.get("draft", {}).get("sha256")
            and is_frozen_input_current(db, chapter, snapshot)
        )
        if snapshot_current:
            current_snapshot = snapshot
        current_check_evidence = bool(
            snapshot_current
            and result.get("verdict") in {"passed", "suspect", "violation"}
            and result.get("input_fingerprint") == snapshot.get("input_fingerprint")
            and result.get("check_attempt_id") == candidate.latest_checker_attempt_id
            and result.get("draft_fingerprint") == candidate.draft_fingerprint
        )
        checker_current = (
            current_check_evidence
            and result.get("verdict") == "passed"
        )
    # An override remains an authorial choice only for checker availability or
    # prose-length.  It cannot make an unresolved known name safe: that must
    # be classified by Checker or explicitly exempted/selected first.
    if current_snapshot is None:
        current_snapshot = freeze_manual_checker_input(db, chapter, chapter.draft_text)
    if current_check_evidence:
        name_uses = result.get("name_uses", [])
        hit_ids = {item.get("hit_id") for item in current_snapshot.get("name_hits", []) if isinstance(item, dict)}
        resolved_ids = {
            item.get("hit_id") for item in name_uses
            if isinstance(item, dict) and item.get("classification") == "ordinary_word"
        }
        identity_resolved = resolved_ids == hit_ids and len(name_uses) == len(hit_ids)
        if any(
            isinstance(issue, dict) and issue.get("kind") in {"unselected_character", "ambiguous_character"}
            for issue in result.get("issues", [])
        ):
            identity_resolved = False
    if current_check_evidence and not identity_resolved:
        raise HTTPException(
            status_code=409,
            detail={"code": "accept_identity_unresolved", "message": "正文含未解决的人物身份或白名单问题；请调整人物选择、豁免或正文后重新检查"},
        )
    checker_override = payload.override_checker or _has_current_checker_override(db, chapter, current_snapshot)
    # Candidate absence is no historical-compatibility marker: a newly pasted
    # draft has no candidate until its first check.  Already-finalized prose is
    # only re-entering the archive lifecycle, so it does not need a new check.
    if chapter.status != "finalized" and not checker_current and not checker_override:
        raise HTTPException(status_code=409, detail={"code": "checker_override_required", "message": "Bible 检查未通过、失效或不可用；请明确忽略后接受"})
    if chapter.status != "finalized" and not checker_current and checker_override and current_snapshot.get("name_hits") and not identity_resolved:
        raise HTTPException(
            status_code=409,
            detail={"code": "checker_identity_check_required", "message": "正文或 Bible 含需要辨别的人名；请先完成有效检查，忽略参数不能绕过人物白名单"},
        )

    # A chapter only grows a candidate row once a write job runs or /check gets
    # past its preflight, so pasting a short draft and accepting it used to skip
    # every deterministic check on the server. The client hides the accept
    # action in that state, but that is a client-side rule, and this text
    # becomes a memory source for every later chapter.
    #
    # The two violation classes are not equivalent. Character-whitelist
    # failures are a correctness matter — unselected names cannot be attributed
    # by Extractor and silently degrade to chapter-level facts — so they are
    # refused outright; the recorded way through is to exempt the name. Length
    # is a product judgement about the author's own manuscript, so a deliberate
    # short chapter stays possible behind an explicit override.
    violations = draft_violations(db, chapter, chapter.draft_text, "manual_edit")
    blocking = [item for item in violations if item["code"] in _ACCEPT_BLOCKING_VIOLATIONS]
    if blocking:
        raise HTTPException(
            status_code=409,
            detail={
                "code": "accept_preflight_failed",
                "message": f"正文未通过确定性校验，未接受：{_violation_summary(blocking)}",
                "violations": blocking,
            },
        )
    short_draft = any(item["code"] in {"minimum_length", "length_truncated"} for item in violations)
    if short_draft and not (payload.allow_short_draft or payload.override_checker):
        raise HTTPException(
            status_code=409,
            detail={
                "code": "short_draft_confirmation_required",
                "message": "正文不足 4000 字；请先明确确认这是作者自带短稿后接受",
                "violations": [item for item in violations if item["code"] in {"minimum_length", "length_truncated"}],
            },
        )
    if violations and candidate is None and not checker_override:
        raise HTTPException(
            status_code=409,
            detail={
                "code": "accept_override_required",
                "message": f"正文未通过确定性校验：{_violation_summary(violations)}；请明确忽略后接受",
                "violations": violations,
            },
        )
    was_finalized = chapter.status == "finalized"
    override_applied = not checker_current and checker_override
    return _start_archive_job(
        db,
        chapter,
        extractor_resolver,
        provenance="manual_retry" if was_finalized else "live",
        checker_result=(
            {
                "override": True,
                "draft_fingerprint": fingerprint,
                "input_fingerprint": current_snapshot.get("input_fingerprint"),
                "context_limitations": public_context_limitations(current_snapshot.get("context_limitations")),
            }
            if override_applied else None
        ),
        draft_check_fingerprint=fingerprint,
        accept_reservation=accept_reservation,
    )


@router.post("/chapters/{chapter_id}/accept", response_model=WriteJobStatus)
def accept_chapter(
    chapter_id: str,
    payload: CheckerAcceptRequest = CheckerAcceptRequest(),
    db: Session = Depends(get_db),
    if_match: str | None = Header(default=None, alias="If-Match"),
    extractor_resolver: Callable[[Session, str], object] = Depends(get_lazy_extractor_resolver),
) -> WriteJobStatus:
    """Reserve admission before the final SQLite acceptance proof.

    Writer completion takes its per-job state lock and then a short DB CAS.
    Acceptance must therefore admit itself through the registry first, before
    it obtains the matching DB transaction; no code in the proof-to-finalize
    interval re-enters the registry.  The durable pending Extractor row
    replaces this temporary owner immediately after the acceptance commit.
    """
    reservation = WriteJob(chapter_id=chapter_id, job_id=uuid_str(), kind="accept")
    try:
        write_registry.reserve(reservation)
    except WriteJobConflict:
        raise HTTPException(
            status_code=409,
            detail={"code": "write_running", "message": "写作正在进行，不能接受旧草稿"},
        )
    try:
        return _accept_chapter_after_reservation(
            chapter_id,
            payload,
            db,
            extractor_resolver,
            if_match=if_match,
            accept_reservation=reservation,
        )
    except Exception:
        # Do not retain the DB lock while touching the registry.  If the
        # durable acceptance commit succeeded, `_start_archive_job` already
        # marked this slot terminal before any Extractor registration.
        db.rollback()
        if write_registry.is_current(reservation):
            reservation.mark_terminal("failed")
        raise


@router.post("/chapters/{chapter_id}/archive/retry", response_model=WriteJobStatus)
def retry_chapter_archive(
    chapter_id: str,
    payload: ArchiveRetryRequest = ArchiveRetryRequest(),
    db: Session = Depends(get_db),
    if_match: str | None = Header(default=None, alias="If-Match"),
    extractor_resolver: Callable[[Session, str], object] = Depends(get_lazy_extractor_resolver),
) -> WriteJobStatus:
    # The in-flight check and max(revision)+1 insert share one reservation.
    _begin_short_write_cas(db)
    chapter = db.get(Chapter, chapter_id)
    if chapter is None:
        raise HTTPException(status_code=404, detail="chapter not found")
    _require_legacy_archive_eligible(chapter)
    if chapter.status != "finalized":
        require_matching_revision(chapter, if_match, resource_type="chapter", resource_id=chapter.id, db=db)
        raise HTTPException(
            status_code=409,
            detail={"code": "chapter_not_finalized", "message": "正文尚未接受，不能单独重试归档"},
        )
    running = db.scalars(select(JobRun).where(
        JobRun.chapter_id == chapter_id, JobRun.kind == "extract",
        JobRun.phase.in_(("pending", "extracting")),
    ).order_by(JobRun.created_at.desc(), JobRun.id.desc())).first()
    if running is not None:
        result = _job_status_from_run(chapter, running, db=db)
        if result.phase == "pending":
            result.phase = "extracting"
        result.chapter = _chapter_read(chapter)
        return result
    require_matching_revision(chapter, if_match, resource_type="chapter", resource_id=chapter.id, db=db)
    from app.services.production_context import production_readiness
    readiness = production_readiness(db, chapter)
    recovery = readiness["recommended_recovery"]
    if (
        recovery is not None
        and recovery.get("chapter_index", chapter.index) < chapter.index
        and payload.acknowledged_context_token != readiness["context_token"]
    ):
        raise HTTPException(
            status_code=409,
            detail={
                "code": "archive_prior_recovery_recommended",
                "message": "前章记忆仍不完整；请先恢复，或明确知情后重试本章归档",
                "details": {
                    "context_token": readiness["context_token"],
                    "limitations": public_context_limitations(readiness["context_limitations"]),
                    "recommended_recovery": {
                        "chapter_id": recovery["chapter_id"], "index": recovery["chapter_index"],
                        "title": recovery["title"], "reason": recovery["reason"],
                    },
                },
            },
        )
    if payload.provenance == "selective_reextract":
        actual_draft_sha256 = hashlib.sha256(chapter.draft_text.encode()).hexdigest()
        if payload.expected_draft_sha256 != actual_draft_sha256:
            raise HTTPException(
                status_code=409,
                detail={
                    "code": "archive_report_mismatch",
                    "message": "章节正文已不同于用户确认的候选报告，已拒绝历史重提",
                },
            )
    return _start_archive_job(
        db,
        chapter,
        extractor_resolver,
        provenance=payload.provenance,
        draft_check_fingerprint=draft_fingerprint(chapter, chapter.draft_text),
    )
