from __future__ import annotations

from typing import Literal

from pydantic import BaseModel, Field


SearchResultType = Literal["book", "chapter", "character"]
SearchField = Literal["book_title", "chapter_title", "bible", "body", "character", "worldview", "author_note"]


class SearchResultRead(BaseModel):
    id: str
    book_id: str
    chapter_id: str | None = None
    character_id: str | None = None
    result_type: SearchResultType
    field: SearchField
    title: str
    snippet: str


class SearchResponse(BaseModel):
    query: str
    total: int
    items: list[SearchResultRead] = Field(default_factory=list)
