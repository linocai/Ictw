"""Chapter lifecycle, inspiration and registration of task routes."""

from __future__ import annotations

import time

from fastapi import APIRouter, Depends, Header, HTTPException, Response, status
from sqlalchemy import func, select
from sqlalchemy.exc import IntegrityError, OperationalError
from sqlalchemy.orm import Session

from app import db as database
from app.agents.inspiration_creator import InspirationCreatorAgent
from app.db import get_db
from app.llm.base import LLMError
from app.llm.factory import get_inspiration_creator_client
from app.models import Book, Chapter, ChapterArchiveRevision, ChapterCharacter, Character
from app.models.entities import utc_now
from app.routers import accept_v3, chapter_archives, chapter_checks, chapter_writing, writing_v3
from app.routers.chapter_operations import _begin_short_write_cas
from app.routers.chapter_responses import _chapter_read
from app.schemas.chapter import (
    ChapterCreate,
    ChapterImportRequest,
    ChapterPatch,
    ChapterRead,
    ChapterSummary,
    ProductionReadinessRead,
    InspirationRequest,
    InspirationResponse,
    RewriteImpactChapter,
    RewriteImpactPreview,
)
from app.services.archive_v2 import (
    ARCHIVE_CONTRACT_VERSION,
    archive_input_fingerprint,
    archive_health_summaries,
    invalidate_downstream_archives,
    invalidate_archive_if_input_changed,
    stale_archives_for_reopen,
)
from app.services.audit import record_llm_call
from app.services.character_state_projection import rebuild_book_projection
from app.services.content_revisions import bump_content_revision, require_matching_revision
from app.services.inspiration_context import InspirationContextError, build_inspiration_context
from app.services.personas import get_persona
from app.services.search_index import rebuild_book_search_index
from app.services.write_jobs import write_registry
from app.services.write_ownership import cancel_local_writer_jobs, invalidate_writer_inputs


router = APIRouter(tags=["chapters"])


_CHAPTER_CREATE_RETRIES = 3


def _replace_links(db: Session, chapter: Chapter, links: list) -> None:
    chapter.character_links.clear()
    db.flush()
    seen: set[str] = set()
    for item in links:
        if item.character_id in seen:
            continue
        character = db.get(Character, item.character_id)
        if character is None or character.book_id != chapter.book_id:
            raise HTTPException(status_code=400, detail=f"invalid character_id {item.character_id}")
        # The archive fingerprint is recalculated before this transaction is
        # committed. Bind the already-loaded Character as well as its ID so
        # the in-memory relationship is immediately usable by that calculation.
        chapter.character_links.append(
            ChapterCharacter(character_id=item.character_id, character=character)
        )
        seen.add(item.character_id)
    # Relationship-only edits do not otherwise issue an UPDATE for chapters,
    # so explicitly advance the authoritative version used by /job
    # outcome_current reconciliation.
    chapter.updated_at = utc_now()


def _is_chapter_index_conflict(exc: IntegrityError) -> bool:
    detail = str(getattr(exc, "orig", exc)).lower()
    return "chapters.book_id, chapters.index" in detail or "uq_chapters_book_index" in detail


def _is_sqlite_busy(exc: OperationalError) -> bool:
    detail = str(getattr(exc, "orig", exc)).lower()
    return "database is locked" in detail or "database is busy" in detail


def _apply_author_note(chapter: Chapter, author_note: str | None) -> None:
    if author_note is not None:
        chapter.author_note = author_note


@router.get("/books/{book_id}/chapters", response_model=list[ChapterSummary])
def list_chapters(book_id: str, db: Session = Depends(get_db)) -> list[ChapterSummary]:
    chapters = list(db.scalars(select(Chapter).where(Chapter.book_id == book_id).order_by(Chapter.index)).all())
    health = archive_health_summaries(db, chapters)
    return [
        ChapterSummary.model_validate(chapter).model_copy(update=health.get(chapter.id, {}))
        for chapter in chapters
    ]


@router.post("/books/{book_id}/chapters", response_model=ChapterRead, status_code=status.HTTP_201_CREATED)
def create_chapter(book_id: str, payload: ChapterCreate, db: Session = Depends(get_db)) -> ChapterRead:
    if db.get(Book, book_id) is None:
        raise HTTPException(status_code=404, detail="book not found")
    for attempt in range(_CHAPTER_CREATE_RETRIES):
        next_index = (db.scalar(select(func.max(Chapter.index)).where(Chapter.book_id == book_id)) or 0) + 1
        chapter = Chapter(
            book_id=book_id,
            index=next_index,
            title=payload.title,
            user_prompt=payload.user_prompt,
            target_word_count=payload.target_word_count,
            author_note=payload.author_note or "",
            archive_status="stale",
            legacy_archive_eligible=False,
        )
        try:
            db.add(chapter)
            db.flush()
            _replace_links(db, chapter, payload.character_links)
            rebuild_book_search_index(db, book_id)
            db.commit()
            db.refresh(chapter)
            return _chapter_read(chapter)
        except IntegrityError as exc:
            db.rollback()
            if not _is_chapter_index_conflict(exc) or attempt + 1 == _CHAPTER_CREATE_RETRIES:
                if _is_chapter_index_conflict(exc):
                    raise HTTPException(
                        status_code=409,
                        detail={"code": "chapter_index_busy", "message": "章节编号正在被其他编辑占用，请重试"},
                    ) from exc
                raise
        except OperationalError as exc:
            db.rollback()
            if not _is_sqlite_busy(exc) or attempt + 1 == _CHAPTER_CREATE_RETRIES:
                if _is_sqlite_busy(exc):
                    raise HTTPException(
                        status_code=409,
                        detail={"code": "chapter_index_busy", "message": "章节编号正在被其他编辑占用，请重试"},
                    ) from exc
                raise
        time.sleep(0.01 * (attempt + 1))
    raise AssertionError("unreachable chapter creation retry")


@router.get("/chapters/{chapter_id}", response_model=ChapterRead)
def get_chapter(chapter_id: str, db: Session = Depends(get_db)) -> ChapterRead:
    chapter = db.get(Chapter, chapter_id)
    if chapter is None:
        raise HTTPException(status_code=404, detail="chapter not found")
    return _chapter_read(chapter)


@router.get("/chapters/{chapter_id}/production-readiness", response_model=ProductionReadinessRead)
def chapter_production_readiness(chapter_id: str, db: Session = Depends(get_db)) -> ProductionReadinessRead:
    chapter = db.get(Chapter, chapter_id)
    if chapter is None:
        raise HTTPException(status_code=404, detail="chapter not found")
    from app.services.production_context import production_readiness

    readiness = production_readiness(db, chapter)

    def limitation(item: dict) -> dict:
        return {
            "chapter_id": item["chapter_id"],
            "index": item["chapter_index"],
            "title": item["title"],
            "reason": item["reason"],
            "effective_status": item["kind"],
        }

    recommendation = readiness["recommended_recovery"]
    return ProductionReadinessRead(
        context_token=readiness["context_token"],
        limitations=[limitation(item) for item in readiness["context_limitations"]],
        recommended_recovery=(
            {
                "chapter_id": recommendation["chapter_id"],
                "index": recommendation["chapter_index"],
                "title": recommendation["title"],
                "reason": recommendation["reason"],
            }
            if recommendation is not None else None
        ),
    )


@router.post("/chapters/{chapter_id}/inspirations", response_model=InspirationResponse)
def create_inspirations(
    chapter_id: str,
    payload: InspirationRequest,
    db: Session = Depends(get_db),
    inspiration_client=Depends(get_inspiration_creator_client),
) -> InspirationResponse:
    chapter = db.get(Chapter, chapter_id)
    if chapter is None:
        raise HTTPException(status_code=404, detail="chapter not found")
    try:
        context = build_inspiration_context(
            db,
            chapter,
            title=payload.title,
            bible=payload.bible,
            pacing_boundary=payload.pacing_boundary,
            selected_character_ids=payload.selected_character_ids,
        )
    except InspirationContextError as exc:
        raise HTTPException(
            status_code=422,
            detail={
                "code": "inspiration_character_invalid",
                "message": "灵感请求包含无效人物选择",
                "details": {},
            },
        ) from exc

    def audit_attempt(duration_ms: int, error_code: str | None, upstream_reason: str | None) -> None:
        record_llm_call(
            database.SessionLocal,
            agent_role="inspiration_creator",
            client=inspiration_client,
            duration_ms=duration_ms,
            error_code=error_code,
            chapter_id=chapter.id,
            upstream_reason=upstream_reason,
        )

    agent = InspirationCreatorAgent(
        inspiration_client,
        get_persona(db, "inspiration_creator", book_id=chapter.book_id),
    )
    try:
        cards = agent.generate(
            context.user_message,
            source_chapter_indexes=context.source_chapter_indexes,
            known_characters=context.known_characters,
            selected_character_ids=set(context.selected_character_ids),
            audit_attempt=audit_attempt,
        )
    except LLMError as exc:
        messages = {
            "inspiration_invalid_response": "这批结果没有整理出至少 3 条可用灵感，请再试一次",
            "inspiration_unselected_character": "这批灵感提到了本章未选择的已有角色，已按人物白名单拒绝",
            "llm_timeout": "灵感生成超时，请稍后重试",
            "llm_content_blocked": "上游模型拒绝了本次灵感请求",
        }
        raise HTTPException(
            status_code=502,
            detail={
                "code": exc.code,
                "message": messages.get(exc.code, "灵感生成暂时失败，请稍后重试"),
                "details": exc.safe_details(),
            },
        ) from exc
    return InspirationResponse(
        cards=[
            {
                "title": card.title,
                "body": card.body,
                "history_basis": card.history_basis,
                "note": card.note,
                "history_chapter_indexes": list(card.history_chapter_indexes),
            }
            for card in cards
        ]
    )


def _cancel_local_job_ids(chapter_id: str, job_ids: list[str]) -> None:
    for job_id in job_ids:
        write_registry.cancel_by_id(chapter_id, job_id, discard=True)


def _reopen_archive_lifecycle(db: Session, chapter: Chapter, previous_fingerprint: str) -> list[str]:
    """Apply the same archive invalidation transaction to every reopen path."""
    job_ids = stale_archives_for_reopen(db, chapter)
    chapter.status = "draft_ready"
    invalidate_archive_if_input_changed(
        db, chapter, previous_fingerprint=previous_fingerprint, force=True,
    )
    invalidated_downstream = invalidate_downstream_archives(db, chapter.book_id, after_index=chapter.index)
    for downstream_id in invalidated_downstream:
        downstream = db.get(Chapter, downstream_id)
        if downstream is not None:
            bump_content_revision(downstream)
    rebuild_book_projection(db, chapter.book_id)
    return job_ids


@router.patch("/chapters/{chapter_id}", response_model=ChapterRead)
def patch_chapter(
    chapter_id: str,
    payload: ChapterPatch,
    db: Session = Depends(get_db),
    if_match: str | None = Header(default=None, alias="If-Match"),
) -> ChapterRead:
    _begin_short_write_cas(db)
    chapter = db.get(Chapter, chapter_id)
    if chapter is None:
        raise HTTPException(status_code=404, detail="chapter not found")
    require_matching_revision(chapter, if_match, resource_type="chapter", resource_id=chapter.id, db=db)
    active_archive = db.get(ChapterArchiveRevision, chapter.active_archive_revision_id) if chapter.active_archive_revision_id else None
    # Metadata-only saves must compare the same contract on both sides of an
    # edit, including archives retained from before the current default.
    previous_archive_fingerprint = archive_input_fingerprint(
        chapter, contract_version=active_archive.contract_version if active_archive else ARCHIVE_CONTRACT_VERSION,
    )
    was_finalized = chapter.status == "finalized"
    prior_check_inputs = {
        key: getattr(chapter, key)
        for key in ("title", "user_prompt", "draft_text", "exempted_character_names")
    }
    prior_link_ids = sorted(link.character_id for link in chapter.character_links)
    updates = payload.model_dump(
        exclude_unset=True,
        exclude={"character_links", "author_note", "chapter_style", "summary", "long_summary"},
    )
    for key, value in updates.items():
        setattr(chapter, key, value)
    summary_is_set = "summary" in payload.model_fields_set
    long_summary_is_set = "long_summary" in payload.model_fields_set
    if summary_is_set or long_summary_is_set:
        current = chapter.long_summary
        legacy_value = payload.summary or ""
        canonical_value = payload.long_summary or ""
        if summary_is_set and long_summary_is_set:
            if legacy_value == canonical_value:
                chosen = canonical_value
            elif canonical_value == current:
                # A v1.6.2 client edited its visible legacy synopsis field.
                chosen = legacy_value
            else:
                # New canonical field wins when both values were edited.
                chosen = canonical_value
        elif long_summary_is_set:
            chosen = canonical_value
        else:
            chosen = legacy_value
        chapter.long_summary = chosen
    if "author_note" in payload.model_fields_set or "chapter_style" in payload.model_fields_set:
        _apply_author_note(chapter, payload.author_note)
    if payload.character_links is not None:
        _replace_links(db, chapter, payload.character_links)
    check_inputs_changed = any(
        key in payload.model_fields_set and getattr(chapter, key) != prior_check_inputs[key]
        for key in prior_check_inputs
    ) or (
        payload.character_links is not None
        and sorted(link.character_id for link in chapter.character_links) != prior_link_ids
    )
    # A PATCH is allowed for compatibility with existing clients, but a new
    # accepted chapter must never remain `finalized` merely because that
    # client did not make a separate /reopen call first.  These are exactly
    # the fields in the frozen Checker input (or its name authorization), so
    # treat a finalized edit as a reopen and require a current check again.
    reopened_by_input_edit = was_finalized and check_inputs_changed
    archive_job_ids: list[str] = []
    if reopened_by_input_edit:
        archive_job_ids = _reopen_archive_lifecycle(db, chapter, previous_archive_fingerprint)
    writer_job_ids: list[str] = []
    if payload.model_fields_set:
        writer_job_ids = [job.job_id for job in invalidate_writer_inputs(db, [chapter])]
    archive_invalidated = not reopened_by_input_edit and invalidate_archive_if_input_changed(
        db, chapter, previous_fingerprint=previous_archive_fingerprint,
    )
    if archive_invalidated:
        invalidated_downstream = invalidate_downstream_archives(db, chapter.book_id, after_index=chapter.index)
        for downstream_id in invalidated_downstream:
            downstream = db.get(Chapter, downstream_id)
            if downstream is not None:
                bump_content_revision(downstream)
        rebuild_book_projection(db, chapter.book_id)
    if payload.model_fields_set:
        bump_content_revision(chapter)
    rebuild_book_search_index(db, chapter.book_id)
    db.commit()
    _cancel_local_job_ids(chapter.id, writer_job_ids + archive_job_ids)
    db.refresh(chapter)
    return _chapter_read(chapter)



@router.delete("/chapters/{chapter_id}", status_code=status.HTTP_204_NO_CONTENT)
def delete_chapter(
    chapter_id: str,
    db: Session = Depends(get_db),
    if_match: str | None = Header(default=None, alias="If-Match"),
) -> Response:
    # Order matters. Lookup first, then the gate, and only then any side
    # effect: an earlier build cancelled the live write job before checking
    # anything, so a request that was about to be refused still killed the
    # author's running generation.
    chapter = db.get(Chapter, chapter_id)
    if chapter is None:
        # Deleting an already-deleted chapter stays idempotent, so this has to
        # precede the gate: a client retrying a successful delete must not be
        # told the (now absent) chapter is not the last one.
        return Response(status_code=status.HTTP_204_NO_CONTENT)
    require_matching_revision(chapter, if_match, resource_type="chapter", resource_id=chapter.id, db=db)
    book_id = chapter.book_id
    old_index = chapter.index
    # Only the final chapter of a book may be deleted. This is a product guard
    # against destroying the wrong chapter; nothing below is allowed to lean on
    # it for correctness. Asking whether a later chapter exists is equivalent to
    # comparing against max(index) -- uq_chapters_book_index rules out
    # duplicates within a book -- but it stops at the first hit on the index and
    # skips the aggregate on the way through.
    has_following = db.scalar(
        select(Chapter.id)
        .where(Chapter.book_id == book_id, Chapter.index > old_index)
        .limit(1)
    )
    if has_following is not None:
        last_index = db.scalar(
            select(func.max(Chapter.index)).where(Chapter.book_id == book_id)
        )
        raise HTTPException(
            status_code=409,
            detail={
                "code": "chapter_not_last",
                "message": "只能删除全书最后一章",
                "details": {"index": old_index, "last_index": last_index},
            },
        )
    # Past the gate the request is committed, so cancelling the live write job
    # is now a consequence of an accepted delete rather than of a rejected one.
    job = write_registry.get_live(chapter_id)
    if job is not None:
        write_registry.cancel(job, discard=True)
        if job.thread is not None:
            job.thread.join(timeout=8)
    db.delete(chapter)
    db.flush()
    # On the normal path the gate above leaves this empty, but "normally" is not
    # "never": the gate's SELECT runs outside any transaction, because pysqlite
    # opens one only at the first DML statement. A chapter created by another
    # session in the window between the gate and the `db.delete` above is
    # therefore real, and this loop really renumbers it.
    following = db.scalars(
        select(Chapter)
        .where(Chapter.book_id == book_id, Chapter.index > old_index)
        .order_by(Chapter.index)
    ).all()
    for item in following:
        item.index -= 1
        db.flush()
    # M6 (audit), fixed here rather than argued away: a renumbered chapter can
    # still hold an in-flight write job keyed to its pre-reindex position. The
    # gate makes that rare, not impossible -- see the race described above -- so
    # this follows the same shape as `import_chapter`: advance the persistent
    # generation inside this transaction, prompt the local registry only after
    # it commits.
    invalidated_writer_jobs = invalidate_writer_inputs(db, following)
    invalidate_downstream_archives(db, book_id, after_index=old_index - 1)
    rebuild_book_projection(db, book_id)
    rebuild_book_search_index(db, book_id)
    db.commit()
    cancel_local_writer_jobs(invalidated_writer_jobs)
    return Response(status_code=status.HTTP_204_NO_CONTENT)


@router.post("/chapters/{chapter_id}/import", response_model=ChapterRead)
def import_chapter(
    chapter_id: str,
    payload: ChapterImportRequest,
    db: Session = Depends(get_db),
    if_match: str | None = Header(default=None, alias="If-Match"),
) -> ChapterRead:
    _begin_short_write_cas(db)
    chapter = db.get(Chapter, chapter_id)
    if chapter is None:
        raise HTTPException(status_code=404, detail="chapter not found")
    require_matching_revision(chapter, if_match, resource_type="chapter", resource_id=chapter.id, db=db)
    previous_archive_fingerprint = archive_input_fingerprint(chapter)
    chapter.draft_text = payload.draft_text
    chapter.source = "imported"
    for key in ("title", "user_prompt", "target_word_count"):
        value = getattr(payload, key)
        if value is not None:
            setattr(chapter, key, value)
    if "author_note" in payload.model_fields_set or "chapter_style" in payload.model_fields_set:
        _apply_author_note(chapter, payload.author_note)
    if payload.character_links is not None:
        _replace_links(db, chapter, payload.character_links)
    writer_job_ids = [job.job_id for job in invalidate_writer_inputs(db, [chapter])]
    archive_job_ids = _reopen_archive_lifecycle(db, chapter, previous_archive_fingerprint)
    bump_content_revision(chapter)
    rebuild_book_search_index(db, chapter.book_id)
    db.commit()
    _cancel_local_job_ids(chapter.id, writer_job_ids + archive_job_ids)
    db.refresh(chapter)
    return _chapter_read(chapter)


router.include_router(chapter_writing.router)
router.include_router(chapter_checks.router)
router.include_router(chapter_archives.router)
router.include_router(accept_v3.router)
router.include_router(writing_v3.router)


@router.get("/chapters/{chapter_id}/rewrite-preview", response_model=RewriteImpactPreview)
def rewrite_preview(chapter_id: str, db: Session = Depends(get_db)) -> RewriteImpactPreview:
    """Dry-run the archive cascade a rewrite of this chapter would cause.

    This deliberately runs the real `invalidate_archive_if_input_changed` +
    `invalidate_downstream_archives` and throws the transaction away, rather
    than reimplementing the staleness rule. A second copy of that rule is the
    exact failure this endpoint exists to prevent: the answer depends on each
    later chapter's `prior_state` fingerprint, so an independent story line
    that shares no characters with this chapter must not be reported.

    The price of reusing them is that a read-only request briefly takes SQLite's
    write lock, because `invalidate_downstream_archives` flushes. If that
    contention ever becomes a real problem, the fix is to split that function
    into a "decide" half and a "persist" half and let both callers share the
    decide half -- never to grow a second copy of the decision in here.

    Read-only is enforced by construction: the function never commits, and the
    `finally` rolls back whatever the two real functions wrote.
    """
    chapter = db.get(Chapter, chapter_id)
    if chapter is None:
        raise HTTPException(status_code=404, detail="chapter not found")
    chapter_index = chapter.index
    book_id = chapter.book_id
    try:
        previous_archive_fingerprint = archive_input_fingerprint(chapter)
        # `force=True` mirrors reopen: a rewrite discards this chapter's own
        # archive whether or not its inputs happen to have changed already.
        invalidate_archive_if_input_changed(
            db, chapter, previous_fingerprint=previous_archive_fingerprint, force=True
        )
        invalidated_ids = invalidate_downstream_archives(
            db, book_id, after_index=chapter_index
        )
        # Read the answer out as plain values *before* the rollback; rolling
        # back expires every ORM object these functions touched.
        affected: list[RewriteImpactChapter] = []
        if invalidated_ids:
            rows = db.scalars(
                select(Chapter)
                .where(Chapter.id.in_(invalidated_ids))
                .order_by(Chapter.index, Chapter.id)
            ).all()
            affected = [
                RewriteImpactChapter(id=row.id, index=row.index, title=row.title) for row in rows
            ]
    except OperationalError as exc:
        if not _is_sqlite_busy(exc):
            raise
        # The flush inside the cascade wants SQLite's write lock, which a live
        # Writer or Extractor commit can be holding. Report that in the same
        # structured shape `create_chapter` uses for the same collision instead
        # of a bare 500: the clients fall back to the conservative confirmation
        # wording, and a preview failure must stay diagnosable.
        raise HTTPException(
            status_code=409,
            detail={
                "code": "rewrite_preview_busy",
                "message": "数据库正忙，暂时取不到影响范围，请稍后重试",
                "details": {},
            },
        ) from exc
    finally:
        # No commit anywhere above, and `get_db` only closes, so this undoes
        # the whole dry run; the rollback also expires every ORM object the two
        # functions touched. `stale_archives_for_reopen` (JobRun bookkeeping)
        # and `rebuild_book_projection` (pure write) are intentionally skipped:
        # neither changes which chapters come back as affected.
        db.rollback()
    return RewriteImpactPreview(
        chapter_id=chapter_id, index=chapter_index, affected_chapters=affected
    )


@router.post("/chapters/{chapter_id}/reopen", response_model=ChapterRead)
def reopen_chapter(
    chapter_id: str,
    db: Session = Depends(get_db),
    if_match: str | None = Header(default=None, alias="If-Match"),
) -> ChapterRead:
    _begin_short_write_cas(db)
    chapter = db.get(Chapter, chapter_id)
    if chapter is None:
        raise HTTPException(status_code=404, detail="chapter not found")
    require_matching_revision(chapter, if_match, resource_type="chapter", resource_id=chapter.id, db=db)
    previous_archive_fingerprint = archive_input_fingerprint(chapter)
    writer_job_ids = [job.job_id for job in invalidate_writer_inputs(db, [chapter])]
    archive_job_ids = _reopen_archive_lifecycle(db, chapter, previous_archive_fingerprint)
    bump_content_revision(chapter)
    rebuild_book_search_index(db, chapter.book_id)
    db.commit()
    _cancel_local_job_ids(chapter.id, writer_job_ids + archive_job_ids)
    db.refresh(chapter)
    return _chapter_read(chapter)
