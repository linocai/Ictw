from __future__ import annotations

from fastapi import APIRouter, Depends, Header, HTTPException, Request, Response, status
from sqlalchemy import func, select
from sqlalchemy.exc import IntegrityError
from sqlalchemy.orm import Session

from app.db import get_db
from app.llm.factory import resolve_reader_binding
from app.models import (
    AgentModelBinding, AgentPersona, Book, BookAgentModelBinding, BookAgentPersona,
    Chapter, Character, LLMProfile,
)
from app.models.entities import utc_now
from app.schemas.book import BookCreate, BookExportDataRead, BookPatch, BookRead, ProjectImportRead
from app.schemas.settings import (
    BookAgentModelBindingPut, BookAgentModelBindingRead,
    BookAgentPersonaPut, BookAgentPersonaRead,
)
from app.services.personas import AGENT_ROLES, DEFAULT_PERSONAS, effective_persona, settings_program_protocol
from app.services.write_ownership import cancel_local_writer_jobs, chapters_for_book, invalidate_writer_inputs
from app.services.content_revisions import (
    begin_sqlite_write_cas,
    bump_content_revision,
    next_book_override_revision,
    raise_write_conflict,
    require_absent_revision,
    require_matching_revision,
    retain_book_override_revision,
)
from app.services.model_capabilities import (
    effective_binding_settings, requires_bounded_non_thinking, resolve_capabilities,
    sanitized_temperature, supports_reader_thinking,
)
from app.services.project_packages import (
    PROJECT_MEDIA_TYPE,
    ProjectPackageError,
    export_project_package,
    import_project_package,
)
from app.services.search_index import index_book

router = APIRouter(tags=["books"])


def _book_persona_response(
    role: str,
    override: BookAgentPersona | None,
    global_persona: AgentPersona | None,
    db: Session,
    book_id: str,
    *,
    initial_revision: int | None = 0,
) -> dict[str, object]:
    global_value = effective_persona(role, global_persona.system_prompt) if global_persona is not None else DEFAULT_PERSONAS[role]
    if override is not None:
        source, effective = "book", effective_persona(role, override.editable_persona)
    elif global_persona is not None:
        source, effective = "global", global_value
    else:
        source, effective = "default", global_value
    return {
        "agent_role": role,
        "source": source,
        "book_persona": effective if override is not None else None,
        "global_persona": global_value,
        "default_persona": DEFAULT_PERSONAS[role],
        "effective_persona": effective,
        "program_protocol": settings_program_protocol(role),
        "updated_at": override.updated_at if override is not None else None,
        "content_revision": override.content_revision if override is not None else (
            (next_book_override_revision(db, book_id, "persona", role) - 1) or initial_revision
        ),
    }


def _binding_value(binding, profile: LLMProfile | None, *, effective_profile_id: bool = False) -> dict[str, object]:
    capabilities = resolve_capabilities(profile.model_name if profile else None, profile.base_url if profile else None)
    thinking, effort = effective_binding_settings(binding, profile)
    bounded = requires_bounded_non_thinking(binding.agent_role)
    available = profile is not None
    if bounded:
        available = available and capabilities.thinking_can_disable
        thinking, effort = (False, None) if available else (None, None)
    elif binding.agent_role == "reader":
        available = available and supports_reader_thinking(capabilities)
    profile_id = binding.llm_profile_id
    if effective_profile_id:
        profile_id = profile.id if available else None
    return {
        "llm_profile_id": profile_id,
        "thinking_enabled": False if bounded else binding.thinking_enabled,
        "reasoning_effort": None if bounded else binding.reasoning_effort,
        "temperature": binding.temperature,
        "effective_thinking_enabled": thinking,
        "effective_reasoning_effort": effort,
        "effective_temperature": (
            sanitized_temperature(binding.temperature, thinking, capabilities)
            if available else None
        ),
        "content_revision": getattr(binding, "content_revision", None),
    }


def _book_binding_response(
    role: str,
    book_id: str,
    override: BookAgentModelBinding | None,
    global_binding: AgentModelBinding | None,
    db: Session,
    *,
    initial_revision: int | None = 0,
) -> dict[str, object]:
    # seed_defaults creates all bindings, but keep a deterministic empty
    # representation for a database created outside the application lifespan.
    global_binding = global_binding or AgentModelBinding(agent_role=role, llm_profile_id=None)
    global_profile = db.get(LLMProfile, global_binding.llm_profile_id) if global_binding.llm_profile_id else None
    override_profile = db.get(LLMProfile, override.llm_profile_id) if override and override.llm_profile_id else None
    effective = override if override is not None and override_profile is not None else global_binding
    effective_profile = override_profile if effective is override else global_profile
    source = "book" if effective is override else ("global" if global_binding.llm_profile_id else "default")
    if role == "reader":
        _, global_profile, _ = resolve_reader_binding(db)
        effective, effective_profile, source = resolve_reader_binding(db, book_id=book_id)
        if effective is override:
            override_profile = effective_profile
    capabilities = resolve_capabilities(
        effective_profile.model_name if effective_profile else None,
        effective_profile.base_url if effective_profile else None,
    )
    return {
        "agent_role": role,
        "source": source,
        "book_binding": _binding_value(override, override_profile) if override is not None else None,
        "global_binding": _binding_value(global_binding, global_profile),
        "effective_binding": _binding_value(effective, effective_profile, effective_profile_id=role == "reader" or requires_bounded_non_thinking(role)),
        "capabilities": capabilities.as_dict(),
        "content_revision": override.content_revision if override is not None else (
            (next_book_override_revision(db, book_id, "model_binding", role) - 1) or initial_revision
        ),
    }


def _require_book(db: Session, book_id: str) -> Book:
    book = db.get(Book, book_id)
    if book is None:
        from fastapi import HTTPException

        raise HTTPException(status_code=404, detail="book not found")
    return book


@router.get("/books/{book_id}/agent-personas", response_model=list[BookAgentPersonaRead])
def list_book_personas(book_id: str, db: Session = Depends(get_db)) -> list[dict[str, object]]:
    _require_book(db, book_id)
    overrides = {
        item.agent_role: item
        for item in db.scalars(select(BookAgentPersona).where(BookAgentPersona.book_id == book_id)).all()
    }
    globals_by_role = {item.agent_role: item for item in db.scalars(select(AgentPersona)).all()}
    # Build81 encodes its first conditional PUT only after it decodes null.
    return [
        _book_persona_response(role, overrides.get(role), globals_by_role.get(role), db, book_id, initial_revision=None)
        for role in AGENT_ROLES
    ]


@router.get("/books/{book_id}/agent-personas/{agent_role}", response_model=BookAgentPersonaRead)
def get_book_persona(book_id: str, agent_role: str, db: Session = Depends(get_db)) -> dict[str, object]:
    _require_book(db, book_id)
    if agent_role not in AGENT_ROLES:
        raise HTTPException(status_code=404, detail="agent role not found")
    override = db.scalars(select(BookAgentPersona).where(
        BookAgentPersona.book_id == book_id, BookAgentPersona.agent_role == agent_role
    )).first()
    return _book_persona_response(
        agent_role, override, db.get(AgentPersona, agent_role), db, book_id, initial_revision=None,
    )


@router.put("/books/{book_id}/agent-personas/{agent_role}", response_model=BookAgentPersonaRead)
def put_book_persona(
    book_id: str,
    agent_role: str,
    payload: BookAgentPersonaPut,
    db: Session = Depends(get_db),
    if_match: str | None = Header(default=None, alias="If-Match"),
) -> dict[str, object]:
    begin_sqlite_write_cas(db)
    _require_book(db, book_id)
    if agent_role not in AGENT_ROLES:
        from fastapi import HTTPException

        raise HTTPException(status_code=404, detail="agent role not found")
    override = db.scalars(
        select(BookAgentPersona).where(
            BookAgentPersona.book_id == book_id,
            BookAgentPersona.agent_role == agent_role,
        )
    ).first()
    if override is None:
        next_revision = next_book_override_revision(db, book_id, "persona", agent_role)
        submitted = require_absent_revision(
            if_match, current_revision=next_revision - 1,
            resource_type="book_agent_persona", resource_id=agent_role,
        )
        try:
            with db.begin_nested():
                override = BookAgentPersona(book_id=book_id, agent_role=agent_role, editable_persona=payload.value,
                    content_revision=next_revision)
                db.add(override)
                db.flush()
        except IntegrityError:
            db.expire_all()
            override = db.scalars(select(BookAgentPersona).where(
                BookAgentPersona.book_id == book_id, BookAgentPersona.agent_role == agent_role
            )).first()
            if override is None:
                raise
            if submitted is not None:
                raise_write_conflict(
                    resource_type="book_agent_persona",
                    resource_id=override.id,
                    submitted_revision=submitted,
                    current_revision=override.content_revision,
                )
            override.editable_persona = payload.value
            bump_content_revision(override)
    else:
        require_matching_revision(
            override, if_match, resource_type="book_agent_persona", resource_id=override.id, db=db
        )
        override.editable_persona = payload.value
        bump_content_revision(override)
    db.commit()
    db.refresh(override)
    return _book_persona_response(agent_role, override, db.get(AgentPersona, agent_role), db, book_id)


@router.delete("/books/{book_id}/agent-personas/{agent_role}", status_code=status.HTTP_204_NO_CONTENT)
def delete_book_persona(
    book_id: str, agent_role: str, db: Session = Depends(get_db),
    if_match: str | None = Header(default=None, alias="If-Match"),
) -> Response:
    begin_sqlite_write_cas(db)
    _require_book(db, book_id)
    if agent_role not in AGENT_ROLES:
        from fastapi import HTTPException

        raise HTTPException(status_code=404, detail="agent role not found")
    override = db.scalars(
        select(BookAgentPersona).where(
            BookAgentPersona.book_id == book_id,
            BookAgentPersona.agent_role == agent_role,
        )
    ).first()
    if override is not None:
        require_matching_revision(
            override, if_match, resource_type="book_agent_persona", resource_id=override.id, db=db
        )
        retain_book_override_revision(db, book_id, "persona", agent_role, override.content_revision + 1)
        db.delete(override)
        db.commit()
    return Response(status_code=status.HTTP_204_NO_CONTENT)


def book_read(db: Session, book: Book) -> BookRead:
    data = BookRead.model_validate(book)
    data.chapter_count = db.scalar(select(func.count()).select_from(Chapter).where(Chapter.book_id == book.id)) or 0
    data.character_count = db.scalar(select(func.count()).select_from(Character).where(Character.book_id == book.id)) or 0
    return data


@router.get("/books", response_model=list[BookRead])
def list_books(db: Session = Depends(get_db)) -> list[BookRead]:
    books = db.scalars(select(Book).order_by(Book.last_opened_at.desc().nullslast(), Book.updated_at.desc())).all()
    return [book_read(db, book) for book in books]


@router.post("/books", response_model=BookRead, status_code=status.HTTP_201_CREATED)
def create_book(payload: BookCreate, db: Session = Depends(get_db)) -> BookRead:
    book = Book(title=payload.title, world_setting=payload.world_setting, last_opened_at=utc_now())
    db.add(book)
    db.flush()
    index_book(db, book)
    db.commit()
    db.refresh(book)
    return book_read(db, book)


@router.get("/books/{book_id}", response_model=BookRead)
def get_book(book_id: str, db: Session = Depends(get_db)) -> BookRead:
    book = db.get(Book, book_id)
    if book is None:
        from fastapi import HTTPException

        raise HTTPException(status_code=404, detail="book not found")
    book.last_opened_at = utc_now()
    db.commit()
    db.refresh(book)
    return book_read(db, book)


@router.patch("/books/{book_id}", response_model=BookRead)
def patch_book(
    book_id: str,
    payload: BookPatch,
    db: Session = Depends(get_db),
    if_match: str | None = Header(default=None, alias="If-Match"),
) -> BookRead:
    begin_sqlite_write_cas(db)
    book = db.get(Book, book_id)
    if book is None:
        from fastapi import HTTPException

        raise HTTPException(status_code=404, detail="book not found")
    require_matching_revision(book, if_match, resource_type="book", resource_id=book.id, db=db)
    updates = payload.model_dump(exclude_unset=True)
    for key, value in updates.items():
        # exclude_unset keeps explicitly-sent nulls, and both columns are NOT
        # NULL; assigning one used to surface as a 500 at flush time.
        if value is None:
            continue
        setattr(book, key, value)
    if updates:
        bump_content_revision(book)
        index_book(db, book)
    invalidated_writer_jobs = invalidate_writer_inputs(db, chapters_for_book(db, book.id)) if "world_setting" in updates else []
    db.commit()
    cancel_local_writer_jobs(invalidated_writer_jobs)
    db.refresh(book)
    return book_read(db, book)


@router.delete("/books/{book_id}", status_code=status.HTTP_204_NO_CONTENT)
def delete_book(
    book_id: str, db: Session = Depends(get_db),
    if_match: str | None = Header(default=None, alias="If-Match"),
) -> Response:
    begin_sqlite_write_cas(db)
    book = db.get(Book, book_id)
    if book is not None:
        require_matching_revision(book, if_match, resource_type="book", resource_id=book.id, db=db)
        invalidated_writer_jobs = invalidate_writer_inputs(db, chapters_for_book(db, book.id))
        db.delete(book)
        db.commit()
        cancel_local_writer_jobs(invalidated_writer_jobs)
    return Response(status_code=status.HTTP_204_NO_CONTENT)


@router.get("/books/{book_id}/project-export")
def export_book_project(book_id: str, db: Session = Depends(get_db)) -> Response:
    """Return a complete, author-visible, portable ICTW project package."""
    book = _require_book(db, book_id)
    try:
        payload = export_project_package(db, book)
    except ProjectPackageError as exc:
        raise HTTPException(status_code=422, detail={"code": "project_export_invalid", "message": str(exc)}) from exc
    return Response(
        payload,
        media_type=PROJECT_MEDIA_TYPE,
        headers={"Content-Disposition": 'attachment; filename="ICTW-project.ictwbook"'},
    )


@router.post("/books/project-import", response_model=ProjectImportRead, status_code=status.HTTP_201_CREATED)
async def import_book_project(request: Request, db: Session = Depends(get_db)) -> dict[str, object]:
    """Restore a package as a new book; existing books are never overwritten."""
    try:
        book, warnings = import_project_package(db, await request.body())
    except ProjectPackageError as exc:
        raise HTTPException(status_code=422, detail={"code": "project_import_invalid", "message": str(exc)}) from exc
    return {"book_id": book.id, "title": book.title, "warnings": warnings}


@router.get("/books/{book_id}/export-data", response_model=BookExportDataRead)
def export_book_data(book_id: str, db: Session = Depends(get_db)) -> dict[str, object]:
    """One aggregate read for client-side prose export composition.

    It intentionally contains only author-visible fields needed by the legacy
    plain/Markdown and per-chapter file options; clients no longer need a GET
    for every chapter just to prepare an export.
    """
    book = _require_book(db, book_id)
    chapters = db.scalars(
        select(Chapter).where(Chapter.book_id == book_id).order_by(Chapter.index, Chapter.id)
    ).all()
    characters = db.scalars(
        select(Character).where(Character.book_id == book_id).order_by(Character.created_at, Character.id)
    ).all()
    return {
        "book_id": book.id,
        "title": book.title,
        "world_setting": book.world_setting,
        "chapters": [
            {
                "id": chapter.id,
                "index": chapter.index,
                "title": chapter.title,
                "user_prompt": chapter.user_prompt,
                "draft_text": chapter.draft_text,
                "status": chapter.status,
            }
            for chapter in chapters
        ],
        "characters": [
            {
                "id": character.id,
                "name": character.name,
                "role": character.role,
                "fixed_profile": character.fixed_profile,
            }
            for character in characters
        ],
    }


@router.get("/books/{book_id}/agent-model-bindings", response_model=list[BookAgentModelBindingRead])
def list_book_model_bindings(book_id: str, db: Session = Depends(get_db)) -> list[dict[str, object]]:
    _require_book(db, book_id)
    overrides = {
        item.agent_role: item
        for item in db.scalars(select(BookAgentModelBinding).where(BookAgentModelBinding.book_id == book_id)).all()
    }
    globals_by_role = {item.agent_role: item for item in db.scalars(select(AgentModelBinding)).all()}
    return [
        _book_binding_response(role, book_id, overrides.get(role), globals_by_role.get(role), db, initial_revision=None)
        for role in AGENT_ROLES
    ]


@router.get("/books/{book_id}/agent-model-bindings/{agent_role}", response_model=BookAgentModelBindingRead)
def get_book_model_binding(book_id: str, agent_role: str, db: Session = Depends(get_db)) -> dict[str, object]:
    _require_book(db, book_id)
    if agent_role not in AGENT_ROLES:
        raise HTTPException(status_code=404, detail="agent role not found")
    override = db.scalars(select(BookAgentModelBinding).where(
        BookAgentModelBinding.book_id == book_id, BookAgentModelBinding.agent_role == agent_role
    )).first()
    return _book_binding_response(
        agent_role, book_id, override, db.get(AgentModelBinding, agent_role), db, initial_revision=None,
    )


@router.put("/books/{book_id}/agent-model-bindings/{agent_role}", response_model=BookAgentModelBindingRead)
def put_book_model_binding(
    book_id: str,
    agent_role: str,
    payload: BookAgentModelBindingPut,
    db: Session = Depends(get_db),
    if_match: str | None = Header(default=None, alias="If-Match"),
) -> dict[str, object]:
    begin_sqlite_write_cas(db)
    _require_book(db, book_id)
    if agent_role not in AGENT_ROLES:
        raise HTTPException(status_code=404, detail="agent role not found")
    override = db.scalars(select(BookAgentModelBinding).where(
        BookAgentModelBinding.book_id == book_id, BookAgentModelBinding.agent_role == agent_role
    )).first()
    from app.routers.settings import validate_model_binding

    values = validate_model_binding(agent_role, payload, db, book_id=book_id)
    if override is None:
        next_revision = next_book_override_revision(db, book_id, "model_binding", agent_role)
        submitted = require_absent_revision(
            if_match, current_revision=next_revision - 1,
            resource_type="book_agent_model_binding", resource_id=agent_role,
        )
        try:
            with db.begin_nested():
                override = BookAgentModelBinding(book_id=book_id, agent_role=agent_role, **values,
                    content_revision=next_revision)
                db.add(override)
                db.flush()
        except IntegrityError:
            db.expire_all()
            override = db.scalars(select(BookAgentModelBinding).where(
                BookAgentModelBinding.book_id == book_id, BookAgentModelBinding.agent_role == agent_role
            )).first()
            if override is None:
                raise
            if submitted is not None:
                raise_write_conflict(
                    resource_type="book_agent_model_binding",
                    resource_id=override.id,
                    submitted_revision=submitted,
                    current_revision=override.content_revision,
                )
            for key, value in values.items():
                setattr(override, key, value)
            bump_content_revision(override)
    else:
        require_matching_revision(
            override, if_match, resource_type="book_agent_model_binding", resource_id=override.id, db=db
        )
        for key, value in values.items():
            setattr(override, key, value)
        bump_content_revision(override)
    db.commit()
    db.refresh(override)
    return _book_binding_response(agent_role, book_id, override, db.get(AgentModelBinding, agent_role), db)


@router.delete("/books/{book_id}/agent-model-bindings/{agent_role}", status_code=status.HTTP_204_NO_CONTENT)
def delete_book_model_binding(
    book_id: str,
    agent_role: str,
    db: Session = Depends(get_db),
    if_match: str | None = Header(default=None, alias="If-Match"),
) -> Response:
    begin_sqlite_write_cas(db)
    _require_book(db, book_id)
    if agent_role not in AGENT_ROLES:
        raise HTTPException(status_code=404, detail="agent role not found")
    override = db.scalars(select(BookAgentModelBinding).where(
        BookAgentModelBinding.book_id == book_id, BookAgentModelBinding.agent_role == agent_role
    )).first()
    if override is not None:
        require_matching_revision(
            override, if_match, resource_type="book_agent_model_binding", resource_id=override.id, db=db
        )
        retain_book_override_revision(db, book_id, "model_binding", agent_role, override.content_revision + 1)
        db.delete(override)
        db.commit()
    return Response(status_code=status.HTTP_204_NO_CONTENT)


@router.get("/books/{book_id}/export.txt")
def export_book(book_id: str, db: Session = Depends(get_db)) -> Response:
    book = db.get(Book, book_id)
    if book is None:
        from fastapi import HTTPException

        raise HTTPException(status_code=404, detail="book not found")
    chapters = db.scalars(
        select(Chapter).where(Chapter.book_id == book_id, Chapter.status == "finalized").order_by(Chapter.index)
    ).all()
    parts = [book.title, ""]
    for chapter in chapters:
        parts.extend([f"第 {chapter.index} 章 {chapter.title}".strip(), "", chapter.draft_text, ""])
    return Response("\n".join(parts), media_type="text/plain; charset=utf-8")
