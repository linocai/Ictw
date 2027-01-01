"""Author input rendering and deterministic draft validation."""

from __future__ import annotations

import hashlib
import json
import unicodedata
from typing import Any

from app.models import Chapter, Character


MIN_DRAFT_NONSPACE_CHARS = 4000


def nonspace_len(text: str) -> int:
    return sum(1 for ch in text if not ch.isspace())


def draft_fingerprint(chapter: Chapter, text: str, *, bible: str | None = None) -> str:
    """Identify the draft together with the author inputs used to write it."""
    selected = sorted((link.character for link in chapter.character_links), key=lambda character: character.id)
    payload = {
        "bible": chapter.user_prompt if bible is None else bible,
        "chapter_title": chapter.title,
        "world_setting": chapter.book.world_setting,
        "selected_characters": [
            {
                "id": character.id,
                "name": character.name,
                "fixed_profile": character.fixed_profile,
                "role": character.role,
            }
            for character in selected
        ],
        "draft_text": text,
    }
    serialized = json.dumps(payload, ensure_ascii=False, sort_keys=True, separators=(",", ":"))
    return hashlib.sha256(serialized.encode("utf-8")).hexdigest()


def truncate_to_nonspace(text: str, n: int) -> str:
    """Hard-truncate so the result contains at most ``n`` non-space characters."""
    if n <= 0:
        return ""
    count = 0
    end = 0
    for index, ch in enumerate(text):
        if not ch.isspace():
            count += 1
            if count > n:
                break
            end = index + 1
    else:
        return text
    return text[:end]


def normalize_text(value: str) -> str:
    return unicodedata.normalize("NFKC", value or "")


def reader_author_context(chapter: Chapter, selected: list[Character]) -> str:
    """The author's selection supplies reference material, never a cast list."""
    cards = "\n\n".join(
        f"## {character.name}（{character.role}）\n{character.fixed_profile}" for character in selected
    )
    return "\n\n".join([
        "# 世界观（原文）\n" + (chapter.book.world_setting or "（无）"),
        "# 本章参考人物卡（原文）\n" + (cards or "（无）"),
    ])


def draft_violations(text: str, finish_reason: str) -> list[dict[str, Any]]:
    violations: list[dict[str, Any]] = []
    chars = nonspace_len(text)
    if not text.strip():
        violations.append({"code": "empty_body", "message": "正文为空"})
    # A local edit has no upstream completion record.  The check endpoint
    # marks it explicitly as manual_edit, which is a normal local completion
    # semantic rather than a truncated model response.
    normal_finish_reasons = {"stop", "end_turn", "completed", "complete", "stream_done", "manual_edit"}
    if finish_reason not in normal_finish_reasons:
        violations.append({"code": "length_truncated", "message": f"上游未完整结束（{finish_reason}）"})
    if chars < MIN_DRAFT_NONSPACE_CHARS:
        violations.append(
            {"code": "minimum_length", "message": f"正文 {chars} 字，少于最低要求 {MIN_DRAFT_NONSPACE_CHARS} 字", "current_chars": chars}
        )
    return violations
