"""Admission helpers for chapter tasks."""

from __future__ import annotations

from fastapi import HTTPException
from sqlalchemy import update
from sqlalchemy.orm import Session

from app.models import Chapter
from app.models.entities import utc_now
from app.services.content_revisions import begin_sqlite_write_cas as _begin_short_write_cas


def _model_snapshot(client) -> dict[str, object]:
    """Persist only effective, non-secret runtime configuration."""
    return {
        "model_name": str(getattr(client, "model_name", "") or ""),
        "thinking_enabled": getattr(client, "thinking_enabled", None),
        "reasoning_effort": getattr(client, "reasoning_effort", None),
        "temperature": getattr(client, "temperature_override", None),
        "capability_family": getattr(client, "capability_family", None),
    }


def _claim_chapter_operation(db: Session, chapter: Chapter) -> None:
    """Assign a durable chapter generation before starting a new operation."""
    previous_generation = chapter.write_generation
    claimed = db.execute(
        update(Chapter)
        .where(
            Chapter.id == chapter.id,
            Chapter.write_generation == previous_generation,
        )
        .values(write_generation=previous_generation + 1, updated_at=utc_now())
    )
    if claimed.rowcount != 1:
        db.rollback()
        raise HTTPException(
            status_code=409,
            detail={"code": "checker_input_changed", "message": "检查开始前章节输入已变化，请重新检查"},
        )
    db.refresh(chapter)
