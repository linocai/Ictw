"""Versioned, self-contained project packages for author-visible data."""

from __future__ import annotations

import hashlib
import io
import json
import zipfile
import zlib
from collections.abc import Set
from datetime import datetime, timezone
from typing import Any

from sqlalchemy import select
from sqlalchemy.orm import Session

from app.models import Book, BookAgentModelBinding, BookAgentPersona, Chapter, ChapterCharacter, Character, LLMProfile
from app.persona_contract import EDITABLE_PERSONA_MAX_LENGTH
from app.services.personas import AGENT_ROLES
from app.services.search_index import rebuild_book_search_index


PROJECT_MEDIA_TYPE = "application/vnd.ictw.project+zip"
PROJECT_FORMAT_VERSION = 6
PROJECT_ENTRY_NAMES = (
    "book.json",
    "characters.json",
    "chapters.json",
    "personas.json",
    "model-bindings.json",
)
_MANIFEST_NAME = "manifest.json"
_LEGACY_ARCHIVE = "archives.json"
_LEGACY_ROLES = {"memory_selector", "extractor"}
_MAX_PACKAGE_BYTES = 50 * 1024 * 1024
_MAX_ENTRY_BYTES = 20 * 1024 * 1024
_MAX_TOTAL_UNCOMPRESSED_BYTES = 45 * 1024 * 1024
_CHARACTER_FIELDS = {"id", "name", "role", "fixed_profile"}
_CHAPTER_FIELDS = {
    "id", "index", "title", "user_prompt", "target_word_count", "author_note",
    "draft_text", "status", "source", "character_ids",
}
_LEGACY_CHAPTER_FIELDS = {
    "headline", "long_summary", "state_changes", "unresolved_items", "atomic_memories",
    "exempted_character_names", "legacy_memory", "direct",
}
_PERSONA_FIELDS = {"agent_role", "editable_persona"}
_BINDING_FIELDS = {"agent_role", "llm_profile_id", "thinking_enabled", "reasoning_effort", "temperature"}


class ProjectPackageError(ValueError):
    """Safe, client-displayable package validation failure."""


def _json_bytes(value: object) -> bytes:
    return json.dumps(value, ensure_ascii=False, sort_keys=True, separators=(",", ":"), allow_nan=False).encode("utf-8")


def _json_load(raw: bytes, *, entry_name: str) -> Any:
    def reject_duplicates(items: list[tuple[str, Any]]) -> dict[str, Any]:
        result: dict[str, Any] = {}
        for key, value in items:
            if key in result:
                raise ProjectPackageError(f"{entry_name} contains duplicate key")
            result[key] = value
        return result

    try:
        return json.loads(raw.decode("utf-8"), object_pairs_hook=reject_duplicates)
    except ProjectPackageError:
        raise
    except (ValueError, RecursionError) as exc:
        raise ProjectPackageError(f"{entry_name} is not valid UTF-8 JSON") from exc


def _string(value: object, *, field: str, maximum: int | None = 200_000, allow_empty: bool = True) -> str:
    if (
        not isinstance(value, str) or (maximum is not None and len(value) > maximum)
        or (not allow_empty and not value.strip())
    ):
        raise ProjectPackageError(f"invalid {field}")
    return value


def _int(value: object, *, field: str, minimum: int = 1) -> int:
    if not isinstance(value, int) or isinstance(value, bool) or not minimum <= value <= 2**63 - 1:
        raise ProjectPackageError(f"invalid {field}")
    return value


def _list(value: object, *, field: str) -> list[Any]:
    if not isinstance(value, list) or len(value) > 20_000:
        raise ProjectPackageError(f"invalid {field}")
    return value


def _mapping(
    value: object, *, field: str, fields: set[str], ignored_fields: Set[str] = frozenset(),
) -> dict[str, Any]:
    if not isinstance(value, dict) or not fields <= value.keys() <= fields | ignored_fields:
        raise ProjectPackageError(f"invalid {field} fields")
    return {key: value[key] for key in fields}


def _package_entries(db: Session, book: Book) -> dict[str, bytes]:
    chapters = db.scalars(
        select(Chapter).where(Chapter.book_id == book.id).order_by(Chapter.index, Chapter.id)
    ).all()
    characters = db.scalars(
        select(Character).where(Character.book_id == book.id).order_by(Character.created_at, Character.id)
    ).all()
    links_by_chapter: dict[str, list[str]] = {}
    for chapter_id, character_id in db.execute(
        select(ChapterCharacter.chapter_id, ChapterCharacter.character_id)
        .join(Chapter)
        .where(Chapter.book_id == book.id)
        .order_by(ChapterCharacter.chapter_id, ChapterCharacter.character_id)
    ):
        links_by_chapter.setdefault(chapter_id, []).append(character_id)
    personas = db.scalars(
        select(BookAgentPersona)
        .where(BookAgentPersona.book_id == book.id, BookAgentPersona.agent_role.in_(AGENT_ROLES))
        .order_by(BookAgentPersona.agent_role)
    ).all()
    bindings = db.scalars(
        select(BookAgentModelBinding)
        .where(BookAgentModelBinding.book_id == book.id, BookAgentModelBinding.agent_role.in_(AGENT_ROLES))
        .order_by(BookAgentModelBinding.agent_role)
    ).all()
    return {
        "book.json": _json_bytes({"title": book.title, "world_setting": book.world_setting}),
        "characters.json": _json_bytes([
            {key: getattr(character, key) for key in _CHARACTER_FIELDS} for character in characters
        ]),
        "chapters.json": _json_bytes([
            {
                **{key: getattr(chapter, key) for key in _CHAPTER_FIELDS - {"character_ids"}},
                "character_ids": links_by_chapter.get(chapter.id, []),
            }
            for chapter in chapters
        ]),
        "personas.json": _json_bytes([{key: getattr(item, key) for key in _PERSONA_FIELDS} for item in personas]),
        "model-bindings.json": _json_bytes([{key: getattr(item, key) for key in _BINDING_FIELDS} for item in bindings]),
    }


def export_project_package(db: Session, book: Book) -> bytes:
    entries = _package_entries(db, book)
    manifest = {
        "format": "ictwbook",
        "format_version": PROJECT_FORMAT_VERSION,
        "created_at": datetime.now(timezone.utc).isoformat(),
        "entries": {
            name: {"sha256": hashlib.sha256(data).hexdigest(), "size": len(data)}
            for name, data in sorted(entries.items())
        },
    }
    buffer = io.BytesIO()
    with zipfile.ZipFile(buffer, mode="w", compression=zipfile.ZIP_DEFLATED, compresslevel=6) as archive:
        archive.writestr(_MANIFEST_NAME, _json_bytes(manifest))
        for name, data in sorted(entries.items()):
            archive.writestr(name, data)
    package = buffer.getvalue()
    _validated_records(*_read_project_package(package))
    return package


def _read_project_package(payload: bytes) -> tuple[int, dict[str, Any]]:
    if not payload or len(payload) > _MAX_PACKAGE_BYTES:
        raise ProjectPackageError("project package exceeds size limit")
    required = {_MANIFEST_NAME, *PROJECT_ENTRY_NAMES}
    try:
        with zipfile.ZipFile(io.BytesIO(payload)) as archive:
            infos = archive.infolist()
            names = {item.filename for item in infos}
            if len(names) != len(infos) or names not in (required, required | {_LEGACY_ARCHIVE}):
                raise ProjectPackageError("project package contains unsupported entries")
            if any(item.file_size > _MAX_ENTRY_BYTES for item in infos):
                raise ProjectPackageError("project package contains oversized entries")
            if sum(item.file_size for item in infos) > _MAX_TOTAL_UNCOMPRESSED_BYTES:
                raise ProjectPackageError("project package exceeds uncompressed size limit")
            manifest = _mapping(
                _json_load(archive.read(_MANIFEST_NAME), entry_name=_MANIFEST_NAME),
                field="manifest", fields={"format", "format_version", "created_at", "entries"},
            )
            version = _int(manifest["format_version"], field="package format version")
            if manifest["format"] != "ictwbook" or version > PROJECT_FORMAT_VERSION:
                raise ProjectPackageError("unsupported project package format")
            _string(manifest["created_at"], field="manifest creation time", maximum=100, allow_empty=False)
            expected = set(PROJECT_ENTRY_NAMES)
            if version < PROJECT_FORMAT_VERSION:
                expected.add(_LEGACY_ARCHIVE)
            if names != {_MANIFEST_NAME, *expected}:
                raise ProjectPackageError("project package entry list does not match its version")
            entries = _mapping(manifest["entries"], field="manifest entries", fields=expected)
            decoded: dict[str, Any] = {}
            for name in sorted(expected):
                metadata = _mapping(entries[name], field=f"manifest entry {name}", fields={"sha256", "size"})
                raw = archive.read(name)
                if metadata["sha256"] != hashlib.sha256(raw).hexdigest() or metadata["size"] != len(raw):
                    raise ProjectPackageError(f"project package integrity check failed for {name}")
                if name != _LEGACY_ARCHIVE:
                    decoded[name] = _json_load(raw, entry_name=name)
    except (zipfile.BadZipFile, OSError, RuntimeError, EOFError, zlib.error) as exc:
        raise ProjectPackageError("project package is not a supported ZIP") from exc
    return version, decoded


def _validated_roles(
    items: object, *, fields: set[str], name: str, legacy_package: bool,
) -> list[dict[str, Any]]:
    records: list[dict[str, Any]] = []
    roles: set[str] = set()
    for item in _list(items, field=name):
        row = _mapping(item, field=name, fields=fields)
        role = _string(row["agent_role"], field=f"{name} role", maximum=64, allow_empty=False)
        if legacy_package and role in _LEGACY_ROLES:
            continue
        if role not in AGENT_ROLES or role in roles:
            raise ProjectPackageError(f"duplicate or unsupported {name} role")
        roles.add(role)
        records.append(row)
    return records


def _validated_records(version: int, decoded: dict[str, Any]) -> dict[str, Any]:
    legacy_package = version < PROJECT_FORMAT_VERSION
    book = _mapping(decoded["book.json"], field="book", fields={"title", "world_setting"})
    _string(book["title"], field="book title", maximum=10_000, allow_empty=False)
    _string(book["world_setting"], field="world setting")
    characters = [
        _mapping(item, field="character", fields=_CHARACTER_FIELDS)
        for item in _list(decoded["characters.json"], field="characters")
    ]
    character_ids: set[str] = set()
    for row in characters:
        character_id = _string(row["id"], field="character id", maximum=200, allow_empty=False)
        if character_id in character_ids:
            raise ProjectPackageError("duplicate character id")
        character_ids.add(character_id)
        _string(row["name"], field="character name", maximum=10_000, allow_empty=False)
        _string(row["role"], field="character role", maximum=10_000)
        _string(row["fixed_profile"], field="character fixed profile")
    chapters = [
        _mapping(item, field="chapter", fields=_CHAPTER_FIELDS,
                 ignored_fields=_LEGACY_CHAPTER_FIELDS if legacy_package else frozenset())
        for item in _list(decoded["chapters.json"], field="chapters")
    ]
    chapter_ids: set[str] = set()
    chapter_indexes: set[int] = set()
    for row in chapters:
        chapter_id = _string(row["id"], field="chapter id", maximum=200, allow_empty=False)
        index = _int(row["index"], field="chapter index")
        if chapter_id in chapter_ids or index in chapter_indexes:
            raise ProjectPackageError("duplicate chapter id or index")
        chapter_ids.add(chapter_id)
        chapter_indexes.add(index)
        for name in ("title", "user_prompt", "author_note", "draft_text", "source"):
            _string(row[name], field=f"chapter {name}", maximum=None if name == "draft_text" else 200_000)
        _int(row["target_word_count"], field="target word count")
        status = _string(row["status"], field="chapter status", maximum=32, allow_empty=False)
        if status not in {"draft", "draft_ready", "finalized", "writing", "extracting"}:
            raise ProjectPackageError("invalid chapter status")
        links = _list(row["character_ids"], field="chapter character links")
        if any(not isinstance(character_id, str) or character_id not in character_ids for character_id in links):
            raise ProjectPackageError("chapter references an unknown character")
        if len(set(links)) != len(links):
            raise ProjectPackageError("chapter character links are duplicated")
    personas = _validated_roles(
        decoded["personas.json"], fields=_PERSONA_FIELDS, name="persona", legacy_package=legacy_package,
    )
    for row in personas:
        _string(row["editable_persona"], field="editable persona", maximum=EDITABLE_PERSONA_MAX_LENGTH, allow_empty=False)
    bindings = _validated_roles(
        decoded["model-bindings.json"], fields=_BINDING_FIELDS, name="model binding", legacy_package=legacy_package,
    )
    for row in bindings:
        if row["llm_profile_id"] is not None:
            _string(row["llm_profile_id"], field="model binding profile", maximum=200, allow_empty=False)
        if row["thinking_enabled"] is not None and not isinstance(row["thinking_enabled"], bool):
            raise ProjectPackageError("invalid model binding thinking flag")
        if row["reasoning_effort"] is not None:
            _string(row["reasoning_effort"], field="model binding effort", maximum=64, allow_empty=False)
        temperature = row["temperature"]
        if temperature is not None and (
            not isinstance(temperature, (int, float)) or isinstance(temperature, bool) or not 0 <= temperature <= 2
        ):
            raise ProjectPackageError("invalid model binding temperature")
    if legacy_package:
        bindings = [row for row in bindings if row["agent_role"] != "reader" or row["llm_profile_id"] is not None]
    return {"book": book, "characters": characters, "chapters": chapters, "personas": personas, "bindings": bindings}


def import_project_package(db: Session, payload: bytes) -> tuple[Book, list[dict[str, str]]]:
    """Restore validated author data as a new book in one transaction."""
    version, decoded = _read_project_package(payload)
    records = _validated_records(version, decoded)
    warnings: list[dict[str, str]] = []
    profile_ids = {item["llm_profile_id"] for item in records["bindings"] if item["llm_profile_id"] is not None}
    known_profiles = set(db.scalars(select(LLMProfile.id).where(LLMProfile.id.in_(profile_ids)))) if profile_ids else set()
    try:
        book = Book(**records["book"])
        db.add(book)
        db.flush()
        characters: dict[str, Character] = {}
        for item in records["characters"]:
            character = Character(book_id=book.id, name=item["name"], role=item["role"], fixed_profile=item["fixed_profile"])
            characters[item["id"]] = character
        db.add_all(characters.values())
        for item in sorted(records["chapters"], key=lambda row: row["index"]):
            values = {key: item[key] for key in _CHAPTER_FIELDS - {"id", "character_ids"}}
            if values["status"] in {"writing", "extracting"}:
                values["status"] = "draft_ready" if values["draft_text"].strip() else "draft"
            chapter = Chapter(book_id=book.id, **values)
            chapter.character_links = [ChapterCharacter(character=characters[key]) for key in item["character_ids"]]
            db.add(chapter)
        for item in records["personas"]:
            db.add(BookAgentPersona(book_id=book.id, **item))
        for item in records["bindings"]:
            if item["llm_profile_id"] is not None and item["llm_profile_id"] not in known_profiles:
                warnings.append({
                    "code": "model_binding_profile_missing",
                    "message": f"模型覆盖 {item['agent_role']} 引用的 Profile 不存在，已改为跟随全局",
                })
                continue
            db.add(BookAgentModelBinding(book_id=book.id, **item))
        rebuild_book_search_index(db, book.id)
        db.commit()
        return book, warnings
    except Exception:
        db.rollback()
        raise
