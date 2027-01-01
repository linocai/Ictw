"""Book chapter CRUD and registration of the current writing routes."""

from __future__ import annotations

import time

from fastapi import APIRouter, Depends, Header, HTTPException, Response, status
from sqlalchemy import func, select
from sqlalchemy.exc import IntegrityError, OperationalError
from sqlalchemy.orm import Session

from app.db import get_db
from app.models import Book, Chapter, ChapterCharacter, Character
from app.models.entities import utc_now
from app.routers import accept_v3, chapter_writing, writing_v3
from app.routers.chapter_responses import _chapter_read
from app.schemas.chapter import ChapterCreate, ChapterImportRequest, ChapterPatch, ChapterRead, ChapterSummary, RewriteImpactPreview
from app.services.content_revisions import begin_sqlite_write_cas, bump_content_revision, require_matching_revision
from app.services.search_index import index_chapter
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
    return [ChapterSummary.model_validate(chapter) for chapter in chapters]


@router.post("/books/{book_id}/chapters", response_model=ChapterRead, status_code=status.HTTP_201_CREATED)
def create_chapter(book_id: str, payload: ChapterCreate, db: Session = Depends(get_db)) -> ChapterRead:
    for attempt in range(_CHAPTER_CREATE_RETRIES):
        try:
            begin_sqlite_write_cas(db)
            if db.get(Book, book_id) is None:
                raise HTTPException(status_code=404, detail="book not found")
            next_index = (db.scalar(select(func.max(Chapter.index)).where(Chapter.book_id == book_id)) or 0) + 1
            chapter = Chapter(
                book_id=book_id,
                index=next_index,
                title=payload.title,
                user_prompt=payload.user_prompt,
                target_word_count=payload.target_word_count,
                author_note=payload.author_note or "",
            )
            db.add(chapter)
            db.flush()
            _replace_links(db, chapter, payload.character_links)
            index_chapter(db, chapter)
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


@router.patch("/chapters/{chapter_id}", response_model=ChapterRead)
def patch_chapter(
    chapter_id: str,
    payload: ChapterPatch,
    db: Session = Depends(get_db),
    if_match: str | None = Header(default=None, alias="If-Match"),
) -> ChapterRead:
    begin_sqlite_write_cas(db)
    chapter = db.get(Chapter, chapter_id)
    if chapter is None:
        raise HTTPException(status_code=404, detail="chapter not found")
    require_matching_revision(chapter, if_match, resource_type="chapter", resource_id=chapter.id, db=db)
    values = payload.model_dump(
        include={"title", "user_prompt", "target_word_count", "draft_text", "author_note"},
        exclude_unset=True,
        exclude_none=True,
    )
    changes = {key: value for key, value in values.items() if getattr(chapter, key) != value}
    links_changed = payload.character_links is not None and (
        {link.character_id for link in payload.character_links} != {link.character_id for link in chapter.character_links}
    )
    if not changes and not links_changed:
        return _chapter_read(chapter)
    for key, value in changes.items():
        setattr(chapter, key, value)
    if links_changed:
        _replace_links(db, chapter, payload.character_links)
    if chapter.status == "finalized" and (links_changed or {"title", "user_prompt", "draft_text"} & changes.keys()):
        chapter.status = "draft_ready" if chapter.draft_text.strip() else "draft"
    invalidated = invalidate_writer_inputs(db, [chapter])
    bump_content_revision(chapter)
    index_chapter(db, chapter)
    db.commit()
    cancel_local_writer_jobs(invalidated)
    return _chapter_read(chapter)


@router.delete("/chapters/{chapter_id}", status_code=status.HTTP_204_NO_CONTENT)
def delete_chapter(
    chapter_id: str,
    db: Session = Depends(get_db),
    if_match: str | None = Header(default=None, alias="If-Match"),
) -> Response:
    begin_sqlite_write_cas(db)
    chapter = db.get(Chapter, chapter_id)
    if chapter is None:
        return Response(status_code=status.HTTP_204_NO_CONTENT)
    require_matching_revision(chapter, if_match, resource_type="chapter", resource_id=chapter.id, db=db)
    last_index = db.scalar(select(func.max(Chapter.index)).where(Chapter.book_id == chapter.book_id))
    if chapter.index != last_index:
        raise HTTPException(
            status_code=409,
            detail={
                "code": "chapter_not_last",
                "message": "只能删除全书最后一章",
                "details": {"index": chapter.index, "last_index": last_index},
            },
        )
    invalidated = invalidate_writer_inputs(db, [chapter])
    db.delete(chapter)
    db.commit()
    cancel_local_writer_jobs(invalidated)
    return Response(status_code=status.HTTP_204_NO_CONTENT)


@router.post("/chapters/{chapter_id}/import", response_model=ChapterRead)
def import_chapter(
    chapter_id: str,
    payload: ChapterImportRequest,
    db: Session = Depends(get_db),
    if_match: str | None = Header(default=None, alias="If-Match"),
) -> ChapterRead:
    begin_sqlite_write_cas(db)
    chapter = db.get(Chapter, chapter_id)
    if chapter is None:
        raise HTTPException(status_code=404, detail="chapter not found")
    require_matching_revision(chapter, if_match, resource_type="chapter", resource_id=chapter.id, db=db)
    chapter.draft_text = payload.draft_text
    chapter.source = "imported"
    for key in ("title", "user_prompt", "target_word_count"):
        value = getattr(payload, key)
        if value is not None:
            setattr(chapter, key, value)
    _apply_author_note(chapter, payload.author_note)
    if payload.character_links is not None:
        _replace_links(db, chapter, payload.character_links)
    chapter.status = "draft_ready" if chapter.draft_text.strip() else "draft"
    invalidated = invalidate_writer_inputs(db, [chapter])
    bump_content_revision(chapter)
    index_chapter(db, chapter)
    db.commit()
    cancel_local_writer_jobs(invalidated)
    return _chapter_read(chapter)


@router.get("/chapters/{chapter_id}/rewrite-preview", response_model=RewriteImpactPreview)
def rewrite_preview(chapter_id: str, db: Session = Depends(get_db)) -> RewriteImpactPreview:
    """Compatibility response for 3.0 clients presenting a reopen confirmation."""
    chapter = db.get(Chapter, chapter_id)
    if chapter is None:
        raise HTTPException(status_code=404, detail="chapter not found")
    return RewriteImpactPreview(chapter_id=chapter.id, index=chapter.index, affected_chapters=[])


@router.post("/chapters/{chapter_id}/reopen", response_model=ChapterRead)
def reopen_chapter(
    chapter_id: str,
    db: Session = Depends(get_db),
    if_match: str | None = Header(default=None, alias="If-Match"),
) -> ChapterRead:
    begin_sqlite_write_cas(db)
    chapter = db.get(Chapter, chapter_id)
    if chapter is None:
        raise HTTPException(status_code=404, detail="chapter not found")
    require_matching_revision(chapter, if_match, resource_type="chapter", resource_id=chapter.id, db=db)
    chapter.status = "draft_ready" if chapter.draft_text.strip() else "draft"
    invalidated = invalidate_writer_inputs(db, [chapter])
    bump_content_revision(chapter)
    db.commit()
    cancel_local_writer_jobs(invalidated)
    return _chapter_read(chapter)


router.include_router(chapter_writing.router)
router.include_router(accept_v3.router)
router.include_router(writing_v3.router)
