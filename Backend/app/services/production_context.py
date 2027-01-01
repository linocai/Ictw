"""Freeze author inputs for one visible-draft operation and prove ownership."""

from __future__ import annotations

import hashlib
import json
from typing import Any

from sqlalchemy.orm import Session

from app.models import Chapter, Character
from app.services.context import reader_author_context


PRODUCTION_INPUT_V4 = "production-input-v4"
_PROOF_FIELDS = ("protocol_version", "chapter", "draft", "reader_key", "reader_background_sha256")


def _sha256(value: str) -> str:
    return hashlib.sha256(value.encode("utf-8")).hexdigest()


def _stable_json(value: Any) -> str:
    return json.dumps(value, ensure_ascii=False, sort_keys=True, separators=(",", ":"))


def reader_selected_characters(chapter: Chapter) -> list[Character]:
    return sorted(
        (link.character for link in chapter.character_links if link.character.book_id == chapter.book_id),
        key=lambda character: character.id,
    )


def _chapter_identity(chapter: Chapter) -> dict[str, str | int]:
    return {"id": chapter.id, "index": chapter.index, "title": chapter.title}


def _draft_identity(text: str) -> dict[str, str]:
    return {"sha256": _sha256(text), "source": "chapter"}


def _input_fingerprint(snapshot: dict[str, Any]) -> str:
    if "reader_background_sha256" in snapshot:
        payload = {key: snapshot[key] for key in _PROOF_FIELDS}
    else:
        # Build81 persisted the whole frozen snapshot, including its source catalog.
        payload = {key: value for key, value in snapshot.items() if key != "input_fingerprint"}
    return _sha256(_stable_json(payload))


def input_proof(snapshot: dict[str, Any]) -> dict[str, Any]:
    """Persist the identity of the input without keeping another copy of prose."""
    return {key: snapshot[key] for key in (*_PROOF_FIELDS, "input_fingerprint")}


def freeze_reader_input(
    chapter: Chapter, draft_text: str, *, key: str, background: str | None,
) -> dict[str, Any]:
    """Capture the same author materials for both Writer and Checker."""
    reference = "\n\n".join([
        reader_author_context(chapter, reader_selected_characters(chapter)),
        "# 前文背景（仅供承接参考）\n" + (background or "（无）"),
    ])
    snapshot: dict[str, Any] = {
        "protocol_version": PRODUCTION_INPUT_V4,
        "chapter": _chapter_identity(chapter),
        "draft": _draft_identity(draft_text),
        "reader_key": key,
        "reader_background_sha256": _sha256(background or ""),
        "bible": chapter.user_prompt,
        "reference_context": reference,
    }
    snapshot["input_fingerprint"] = _input_fingerprint(snapshot)
    return snapshot


def is_frozen_input_current(db: Session, chapter: Chapter, snapshot: dict[str, Any]) -> bool:
    """Recheck the exact chapter, prose, author inputs and effective Reader context."""
    from app.services.reader_context import reader_input_key

    if not isinstance(snapshot, dict) or snapshot.get("protocol_version") != PRODUCTION_INPUT_V4:
        return False
    if snapshot.get("chapter") != _chapter_identity(chapter) or snapshot.get("draft") != _draft_identity(chapter.draft_text):
        return False
    try:
        if snapshot.get("input_fingerprint") != _input_fingerprint(snapshot):
            return False
    except (KeyError, TypeError, ValueError):
        return False
    return snapshot.get("reader_key") == reader_input_key(db, chapter)
