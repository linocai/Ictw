from __future__ import annotations

from datetime import datetime

from pydantic import BaseModel, ConfigDict, Field, model_validator

from app.schemas.common import ORMModel


class ChapterCharacterLink(BaseModel):
    character_id: str
    # Tolerate old link payloads and return an empty note.
    chapter_note: str = ""


class _AuthorNoteCompat(BaseModel):
    author_note: str | None = None
    chapter_style: str | None = None

    @model_validator(mode="after")
    def mirror_legacy_author_note(self):
        if self.author_note is None and self.chapter_style is not None:
            self.author_note = self.chapter_style
        return self


class ChapterCreate(_AuthorNoteCompat):
    title: str = ""
    user_prompt: str = ""
    target_word_count: int = Field(default=3000, gt=0)
    character_links: list[ChapterCharacterLink] = Field(default_factory=list)


class ChapterPatch(_AuthorNoteCompat):
    title: str | None = None
    user_prompt: str | None = None
    target_word_count: int | None = Field(default=None, gt=0)
    draft_text: str | None = None
    character_links: list[ChapterCharacterLink] | None = None


class ChapterImportRequest(_AuthorNoteCompat):
    draft_text: str
    title: str | None = None
    user_prompt: str | None = None
    target_word_count: int | None = Field(default=None, gt=0)
    character_links: list[ChapterCharacterLink] | None = None


class ChapterSummary(ORMModel):
    id: str
    book_id: str
    index: int
    title: str
    status: str
    source: str
    updated_at: datetime
    content_revision: int = 1


class RewriteImpactChapter(BaseModel):
    id: str
    index: int
    title: str


class RewriteImpactPreview(BaseModel):
    """Compatibility wire shape for the read-only rewrite preview."""

    chapter_id: str
    index: int
    affected_chapters: list[RewriteImpactChapter]


class ChapterRead(ORMModel):
    id: str
    book_id: str
    index: int
    title: str
    user_prompt: str
    target_word_count: int
    author_note: str
    # Compatibility mirror for earlier apps.
    chapter_style: str
    draft_text: str
    # Build81 requires the field when decoding a chapter.
    summary: str = ""
    status: str
    source: str
    created_at: datetime
    updated_at: datetime
    content_revision: int = 1
    character_links: list[ChapterCharacterLink] = Field(default_factory=list)


class WriteRequest(BaseModel):
    replace_draft: bool = False


class WriteCancelRequest(BaseModel):
    job_id: str = Field(min_length=1, max_length=36)


class ChapterTaskRequest(BaseModel):
    model_config = ConfigDict(extra="forbid")


class ReaderBackgroundRead(BaseModel):
    text: str | None = None
    stale: bool = False


class InspirationRequest(BaseModel):
    model_config = ConfigDict(extra="forbid")

    title: str = ""
    bible: str = ""
    pacing_boundary: str = Field(default="", max_length=500)
    selected_character_ids: list[str] = Field(default_factory=list)


class InspirationCardRead(BaseModel):
    title: str
    body: str
    history_basis: str | None = None
    note: str | None = None
    history_chapter_indexes: list[int] = Field(default_factory=list)


class InspirationResponse(BaseModel):
    cards: list[InspirationCardRead]


class CheckerAcceptRequest(BaseModel):
    # Required if there is no valid passing Checker verdict.
    override_checker: bool = False
    # Writer output stays subject to its own minimum-length gate.  An author
    # may deliberately accept a shorter manuscript only in this request.
    allow_short_draft: bool = False


class WriteJobStatus(BaseModel):
    chapter_id: str
    # Reconcile cold-start and cross-device task outcomes by exact identity.
    job_id: str | None = None
    outcome_current: bool | None = None
    kind: str
    phase: str
    attempt: int | None = None
    error_code: str | None = None
    error_message: str | None = None
    error_context: dict | None = None
    violations: list[dict] | None = None
    chapter: ChapterRead | None = None
    checker_result: dict | None = None
    # The Checker result that belongs to the currently visible chapter text.
    # Rejected candidate text and metadata remain backend-only.
    visible_checker_result: dict | None = None
    checker_target: str | None = None
