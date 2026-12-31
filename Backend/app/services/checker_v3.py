"""Review the exact visible draft against the frozen Reader and Writer input."""

from __future__ import annotations

import hashlib
from typing import Any

from app.agents.checker import VisibleCheckerAgent
from app.llm.base import LLMClient
from app.services.checker_validation import (
    CheckerValidationError,
    validate_visible_checker_result,
)
from app.services.production_context import PRODUCTION_INPUT_V4


def check_visible(
    client: LLMClient,
    editable_persona: str,
    snapshot: dict[str, Any],
    draft_text: str,
) -> dict[str, Any]:
    chapter = snapshot.get("chapter")
    draft = snapshot.get("draft")
    bible = snapshot.get("bible")
    reference = snapshot.get("reference_context")
    fingerprint = snapshot.get("input_fingerprint")
    if (
        snapshot.get("protocol_version") != PRODUCTION_INPUT_V4
        or not isinstance(chapter, dict) or not isinstance(chapter.get("title"), str)
        or not isinstance(bible, str) or not isinstance(reference, str)
        or not isinstance(fingerprint, str) or not fingerprint
        or not isinstance(draft, dict) or draft.get("source") != "chapter"
        or draft.get("sha256") != hashlib.sha256(draft_text.encode()).hexdigest()
    ):
        raise CheckerValidationError("可见稿审阅输入无效", reason_code="invalid_source_catalog")

    sections = [
        reference,
        f"# 本章标题与 Bible 原文\n{chapter['title']}\n\n{bible}",
        f"# 当前正文原文\n{draft_text}",
    ]
    raw = VisibleCheckerAgent(client, editable_persona).check("\n\n".join(sections))
    return validate_visible_checker_result(raw, snapshot)
