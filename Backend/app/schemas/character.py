from __future__ import annotations

from datetime import datetime

from pydantic import BaseModel

from app.schemas.common import ORMModel


class CharacterCreate(BaseModel):
    name: str
    role: str = ""
    fixed_profile: str = ""


class CharacterPatch(BaseModel):
    name: str | None = None
    role: str | None = None
    fixed_profile: str | None = None


class CharacterImportItem(BaseModel):
    name: str
    role: str = ""
    fixed_profile: str


class CharacterImportRequest(BaseModel):
    items: list[CharacterImportItem]


class CharacterRead(ORMModel):
    id: str
    book_id: str
    name: str
    role: str
    fixed_profile: str
    created_at: datetime
    updated_at: datetime
    content_revision: int = 1
