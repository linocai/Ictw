"""Shared revision checks, task ownership and model snapshots."""

from __future__ import annotations

from fastapi import Depends, Header, HTTPException
from sqlalchemy import text, update
from sqlalchemy.orm import Session

from app.db import get_db
from app.models import Chapter
from app.models.entities import utc_now
from app.services.content_revisions import require_matching_revision


def _begin_short_write_cas(db: Session) -> None:
    """Make SQLite proof reads and their durable decision indivisible.

    SQLite's legacy Python driver does not start a transaction for a SELECT.
    The routes below therefore reserve a write transaction before their first
    proof read, while all model work remains outside this short window.
    """
    if db.bind is None or db.bind.dialect.name != "sqlite":
        return
    # `require_matching_revision()` may already have acquired this exact
    # SQLite reservation for a request carrying If-Match.  SQLAlchemy's
    # `Session.in_transaction()` is not useful here: a read-only SELECT
    # autobegins its bookkeeping transaction while the sqlite DB-API driver
    # still reports no actual transaction.  Query the driver state so an
    # If-Match accept keeps its existing lock, while a legacy read-only route
    # upgrades to the required immediate transaction exactly once.
    connection = db.connection()
    raw = connection.connection
    driver = getattr(raw, "driver_connection", raw)
    if getattr(driver, "in_transaction", False):
        return
    db.execute(text("BEGIN IMMEDIATE"))


def _memory_context_incomplete(readiness: dict) -> HTTPException:
    return HTTPException(
        status_code=409,
        detail={
            "code": "memory_context_incomplete",
            "message": "本次写作或检查将缺少前章记忆；请先恢复或明确知情继续",
            "details": {
                "context_token": readiness["context_token"],
                "limitations": readiness["context_limitations"],
                "recommended_recovery": readiness["recommended_recovery"],
            },
        },
    )


def _require_task_revision(
    chapter_id: str,
    if_match: str | None = Header(default=None, alias="If-Match"),
    db: Session = Depends(get_db),
) -> None:
    chapter = db.get(Chapter, chapter_id)
    if chapter is None:
        raise HTTPException(status_code=404, detail="chapter not found")
    require_matching_revision(
        chapter, if_match, resource_type="chapter", resource_id=chapter.id, db=db
    )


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
    """Give a new Writer or Checker operation the durable ownership token.

    Every new write or check makes a later decision about this chapter.
    Advancing the existing ownership generation makes it invalidate an older
    hidden candidate without adding a second, migration-only marker. It does
    not change prose or its public content revision.
    """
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
