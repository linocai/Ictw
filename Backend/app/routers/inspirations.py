from __future__ import annotations

from fastapi import APIRouter, Depends, HTTPException
from sqlalchemy.orm import Session

from app import db as database
from app.agents.inspiration_creator import InspirationCreatorAgent
from app.db import get_db
from app.llm.base import LLMError
from app.llm.factory import get_inspiration_creator_client
from app.models import Chapter
from app.schemas.chapter import InspirationRequest, InspirationResponse
from app.services.audit import record_llm_call
from app.services.inspiration_context import InspirationContextError, build_inspiration_context
from app.services.personas import get_persona

router = APIRouter(tags=["chapters"])


@router.post("/chapters/{chapter_id}/inspirations", response_model=InspirationResponse)
def create_inspirations(
    chapter_id: str,
    payload: InspirationRequest,
    db: Session = Depends(get_db),
    inspiration_client=Depends(get_inspiration_creator_client),
) -> InspirationResponse:
    chapter = db.get(Chapter, chapter_id)
    if chapter is None:
        raise HTTPException(status_code=404, detail="chapter not found")
    try:
        context = build_inspiration_context(
            db,
            chapter,
            title=payload.title,
            bible=payload.bible,
            pacing_boundary=payload.pacing_boundary,
            selected_character_ids=payload.selected_character_ids,
        )
    except InspirationContextError as exc:
        raise HTTPException(
            status_code=422,
            detail={
                "code": "inspiration_character_invalid",
                "message": "灵感请求包含无效人物选择",
                "details": {},
            },
        ) from exc

    def audit_attempt(duration_ms: int, error_code: str | None, upstream_reason: str | None) -> None:
        record_llm_call(
            database.SessionLocal,
            agent_role="inspiration_creator",
            client=inspiration_client,
            duration_ms=duration_ms,
            error_code=error_code,
            chapter_id=chapter.id,
            upstream_reason=upstream_reason,
        )

    agent = InspirationCreatorAgent(
        inspiration_client,
        get_persona(db, "inspiration_creator", book_id=chapter.book_id),
    )
    try:
        cards = agent.generate(
            context.user_message,
            source_chapter_indexes=context.source_chapter_indexes,
            audit_attempt=audit_attempt,
        )
    except LLMError as exc:
        messages = {
            "inspiration_invalid_response": "这批结果没有整理出至少 3 条可用灵感，请再试一次",
            "llm_timeout": "灵感生成超时，请稍后重试",
            "llm_content_blocked": "上游模型拒绝了本次灵感请求",
        }
        raise HTTPException(
            status_code=502,
            detail={
                "code": exc.code,
                "message": messages.get(exc.code, "灵感生成暂时失败，请稍后重试"),
                "details": exc.safe_details(),
            },
        ) from exc
    return InspirationResponse(
        cards=[
            {
                "title": card.title,
                "body": card.body,
                "history_basis": card.history_basis,
                "note": card.note,
                "history_chapter_indexes": list(card.history_chapter_indexes),
            }
            for card in cards
        ]
    )
