"""Rebuildable projection of author-visible content. It excludes AI candidates and archives."""

from __future__ import annotations

import re

from sqlalchemy import delete, select
from sqlalchemy.orm import Session

from app.models import Book, Chapter, Character, SearchDocument


def _book_documents(book: Book) -> list[SearchDocument]:
    return [
        SearchDocument(
            id=f"{field}:{book.id}", book_id=book.id, result_type="book",
            field=field, title=book.title, body=body,
        )
        for field, body in (("book_title", book.title), ("worldview", book.world_setting))
        if body.strip()
    ]


def _chapter_documents(chapter: Chapter) -> list[SearchDocument]:
    return [
        SearchDocument(
            id=f"{field}:{chapter.id}", book_id=chapter.book_id, chapter_id=chapter.id,
            result_type="chapter", field=field, title=chapter.title, body=body,
        )
        for field, body in (
            ("chapter_title", chapter.title), ("bible", chapter.user_prompt),
            ("body", chapter.draft_text), ("author_note", chapter.author_note),
        )
        if body.strip()
    ]


def _character_documents(character: Character) -> list[SearchDocument]:
    body = "\n".join((character.name, character.role, character.fixed_profile))
    if not body.strip():
        return []
    return [SearchDocument(
        id=f"character:{character.id}", book_id=character.book_id, character_id=character.id,
        result_type="character", field="character", title=character.name, body=body,
    )]


def index_book(db: Session, book: Book) -> None:
    """Replace the book's own fields inside the caller's content transaction."""
    db.flush()
    db.execute(delete(SearchDocument).where(
        SearchDocument.book_id == book.id, SearchDocument.result_type == "book",
    ))
    db.add_all(_book_documents(book))


def index_chapter(db: Session, chapter: Chapter) -> None:
    db.flush()
    db.execute(delete(SearchDocument).where(SearchDocument.chapter_id == chapter.id))
    db.add_all(_chapter_documents(chapter))


def index_character(db: Session, character: Character) -> None:
    db.flush()
    db.execute(delete(SearchDocument).where(SearchDocument.character_id == character.id))
    db.add_all(_character_documents(character))


def rebuild_book_search_index(db: Session, book_id: str) -> None:
    """Project an imported book, including all of its content, in one transaction."""
    db.flush()
    book = db.get(Book, book_id)
    db.execute(delete(SearchDocument).where(SearchDocument.book_id == book_id))
    if book is None:
        return
    db.add_all(_book_documents(book))
    for chapter in db.scalars(select(Chapter).where(Chapter.book_id == book_id)):
        db.add_all(_chapter_documents(chapter))
    for character in db.scalars(select(Character).where(Character.book_id == book_id)):
        db.add_all(_character_documents(character))


def snippet_for_query(value: str, query: str, *, limit: int = 220) -> str:
    """Return a bounded context positioned around the match in the indexed field."""
    text = value.strip()
    if len(text) <= limit:
        return text
    match = re.search(re.escape(query), text, flags=re.IGNORECASE)
    if match is None:
        return text[:limit].rstrip() + "…"
    start = max(0, match.start() - min(limit // 3, max(0, limit - len(match.group()))))
    end = min(start + limit, len(text))
    return ("…" if start else "") + text[start:end] + ("…" if end < len(text) else "")
