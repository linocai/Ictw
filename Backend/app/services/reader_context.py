from __future__ import annotations

import hashlib
from typing import Any

from sqlalchemy import select
from sqlalchemy.orm import Session

from app.agents.reader import reader_system_prompt
from app.llm.base import LLMError
from app.llm.factory import reader_model_identity
from app.models import Chapter, JobRun
from app.services.context import reader_author_context
from app.services.personas import get_persona
from app.services.production_context import (
    _sha256,
    _stable_json,
    freeze_reader_input as make_snapshot,
    normalized_exemptions,
    reader_selected_characters,
)


_READER_INPUT_VERSION = "reader-input-v1"
_HISTORY_HEADER = "# 本书前文定稿（按章序提供完整原文）"


def _prior_finalized(chapter: Chapter):
    return (
        Chapter.book_id == chapter.book_id,
        Chapter.index < chapter.index,
        Chapter.status == "finalized",
    )


def has_reader_history(db: Session, chapter: Chapter) -> bool:
    query = select(Chapter.id).where(*_prior_finalized(chapter)).exists()
    return bool(db.scalar(select(query)))


def _reader_input(db: Session, chapter: Chapter, *, render: bool) -> dict[str, Any]:
    selected = reader_selected_characters(chapter)
    exemptions = normalized_exemptions(chapter.exempted_character_names or [])
    persona = get_persona(db, "reader", book_id=chapter.book_id)
    digest = hashlib.sha256()
    digest.update(_stable_json({
        "version": _READER_INPUT_VERSION,
        "book_id": chapter.book_id,
        "chapter": [chapter.id, chapter.index, chapter.title],
        "selected": [[item.id, item.name, item.role, item.fixed_profile] for item in selected],
        "exemptions": exemptions,
        "world": chapter.book.world_setting,
        "bible": chapter.user_prompt,
        "system_prompt": reader_system_prompt(persona),
        "model": reader_model_identity(db, book_id=chapter.book_id),
    }).encode("utf-8"))

    parts = [_HISTORY_HEADER] if render else []
    has_history = False
    history = select(Chapter.id, Chapter.index, Chapter.title, Chapter.draft_text).where(
        *_prior_finalized(chapter),
    ).order_by(Chapter.index, Chapter.id)
    for source_id, index, title, text in db.execute(history).yield_per(16):
        has_history = True
        digest.update(_stable_json([source_id, index, title, _sha256(text)]).encode("utf-8"))
        if render:
            if not text.strip():
                raise LLMError(f"第 {index} 章定稿缺少正文，无法完整整理背景", code="reader_history_incomplete")
            parts.append(f"## 第 {index} 章　{title}\n{text}")
    if render:
        parts.append(f"# 本章任务\n第 {chapter.index} 章　{chapter.title}\n\n## 本章 Bible（原文）\n{chapter.user_prompt}")
        parts.append(reader_author_context(chapter, selected, exemptions))

    return {
        "key": digest.hexdigest(),
        "user_message": "\n\n".join(parts),
        "has_history": has_history,
    }


def reader_input_key(db: Session, chapter: Chapter) -> str:
    """Prove current content without constructing a full Reader prompt."""
    return _reader_input(db, chapter, render=False)["key"]


def prepare_reader_input(db: Session, chapter: Chapter) -> dict[str, Any]:
    """Prepare the entire history request in memory, leaving storage untouched."""
    return _reader_input(db, chapter, render=True)


def _cached_background(db: Session, chapter: Chapter, key: str | None = None) -> dict[str, str] | None:
    key_column = JobRun.memory_context["reader_key"].as_string()
    text_column = JobRun.memory_context["reader_background"].as_string()
    query = select(JobRun.memory_context).where(
        JobRun.chapter_id == chapter.id,
        JobRun.kind.in_(("write", "reader")),
        key_column.is_not(None) if key is None else key_column == key,
        text_column.is_not(None),
    ).order_by(JobRun.created_at.desc(), JobRun.id.desc())
    for value in db.scalars(query).yield_per(8):
        if not isinstance(value, dict):
            continue
        saved_key, text = value.get("reader_key"), value.get("reader_background")
        if isinstance(saved_key, str) and saved_key and isinstance(text, str) and text.strip():
            return {"reader_key": saved_key, "reader_background": text}
    return None


def reader_background(db: Session, chapter: Chapter, *, key: str | None = None) -> dict[str, Any]:
    """Read the latest usable cache, preserving stale text for inspection."""
    latest = _cached_background(db, chapter)
    if latest is None:
        return {"text": None, "stale": False}
    if key is None:
        key = reader_input_key(db, chapter)
    if latest["reader_key"] == key:
        return {"text": latest["reader_background"], "stale": False}
    matching = _cached_background(db, chapter, key)
    if matching is not None:
        return {"text": matching["reader_background"], "stale": False}
    return {"text": latest["reader_background"], "stale": True}


def writer_message(snapshot: dict[str, Any]) -> str:
    return "\n\n".join([
        snapshot["reference_context"],
        "# 本章剧情 Bible（原文，情节最高权威）\n"
        f"标题：{snapshot['chapter']['title']}\n\n{snapshot['bible']}",
        (
            "# 输出要求\n"
            "只输出完整小说正文。正文至少 4000 个去空白字符，自然结束，无产品字数上限。"
        ),
    ])
