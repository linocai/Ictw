from __future__ import annotations

from fastapi import APIRouter, Depends, Header, HTTPException, Response, status
from sqlalchemy import select
from sqlalchemy.orm import Session

from app.db import get_db
from app.models import Book, Character
from app.schemas.character import CharacterCreate, CharacterImportRequest, CharacterPatch, CharacterRead
from app.services.content_revisions import begin_sqlite_write_cas, bump_content_revision, require_matching_revision
from app.services.search_index import index_character
from app.services.write_ownership import cancel_local_writer_jobs, chapters_for_character, invalidate_writer_inputs

router = APIRouter(tags=["characters"])


@router.get("/books/{book_id}/characters", response_model=list[CharacterRead])
def list_characters(book_id: str, db: Session = Depends(get_db)) -> list[CharacterRead]:
    rows = db.scalars(select(Character).where(Character.book_id == book_id).order_by(Character.created_at)).all()
    return [CharacterRead.model_validate(row) for row in rows]


@router.post("/books/{book_id}/characters", response_model=CharacterRead, status_code=status.HTTP_201_CREATED)
def create_character(book_id: str, payload: CharacterCreate, db: Session = Depends(get_db)) -> CharacterRead:
    if db.get(Book, book_id) is None:
        raise HTTPException(status_code=404, detail="book not found")
    character = Character(book_id=book_id, **payload.model_dump())
    db.add(character)
    db.flush()
    index_character(db, character)
    db.commit()
    return CharacterRead.model_validate(character)


@router.post("/books/{book_id}/characters/import", response_model=list[CharacterRead])
def import_characters(book_id: str, payload: CharacterImportRequest, db: Session = Depends(get_db)) -> list[CharacterRead]:
    if db.get(Book, book_id) is None:
        raise HTTPException(status_code=404, detail="book not found")
    characters = [Character(book_id=book_id, **item.model_dump()) for item in payload.items]
    db.add_all(characters)
    db.flush()
    for character in characters:
        index_character(db, character)
    db.commit()
    return [CharacterRead.model_validate(character) for character in characters]


@router.get("/characters/{character_id}", response_model=CharacterRead)
def get_character(character_id: str, db: Session = Depends(get_db)) -> CharacterRead:
    character = db.get(Character, character_id)
    if character is None:
        raise HTTPException(status_code=404, detail="character not found")
    return CharacterRead.model_validate(character)


@router.patch("/characters/{character_id}", response_model=CharacterRead)
def patch_character(
    character_id: str,
    payload: CharacterPatch,
    db: Session = Depends(get_db),
    if_match: str | None = Header(default=None, alias="If-Match"),
) -> CharacterRead:
    begin_sqlite_write_cas(db)
    character = db.get(Character, character_id)
    if character is None:
        raise HTTPException(status_code=404, detail="character not found")
    require_matching_revision(character, if_match, resource_type="character", resource_id=character.id, db=db)
    changes = payload.model_dump(exclude_unset=True, exclude_none=True)
    invalidated = []
    if any(getattr(character, key) != value for key, value in changes.items()):
        for key, value in changes.items():
            setattr(character, key, value)
        invalidated = invalidate_writer_inputs(db, chapters_for_character(db, character.id))
        bump_content_revision(character)
        index_character(db, character)
    db.commit()
    cancel_local_writer_jobs(invalidated)
    return CharacterRead.model_validate(character)


@router.delete("/characters/{character_id}", status_code=status.HTTP_204_NO_CONTENT)
def delete_character(
    character_id: str,
    db: Session = Depends(get_db),
    if_match: str | None = Header(default=None, alias="If-Match"),
) -> Response:
    begin_sqlite_write_cas(db)
    character = db.get(Character, character_id)
    if character is not None:
        require_matching_revision(character, if_match, resource_type="character", resource_id=character.id, db=db)
        affected_chapters = chapters_for_character(db, character.id)
        invalidated = invalidate_writer_inputs(db, affected_chapters)
        for chapter in affected_chapters:
            bump_content_revision(chapter)
        db.delete(character)
        db.commit()
        cancel_local_writer_jobs(invalidated)
    return Response(status_code=status.HTTP_204_NO_CONTENT)
