from __future__ import annotations

import uuid
from datetime import datetime, timezone
from typing import Any

from sqlalchemy import DateTime, ForeignKey, Index, Integer, String, Text, UniqueConstraint
from sqlalchemy.ext.mutable import MutableDict
from sqlalchemy.orm import Mapped, mapped_column, relationship
from sqlalchemy.types import JSON

from app.db import Base


def utc_now() -> datetime:
    return datetime.now(timezone.utc)


def uuid_str() -> str:
    return str(uuid.uuid4())


class Book(Base):
    __tablename__ = "books"

    id: Mapped[str] = mapped_column(String(36), primary_key=True, default=uuid_str)
    title: Mapped[str] = mapped_column(Text, nullable=False)
    world_setting: Mapped[str] = mapped_column(Text, default="", nullable=False)
    created_at: Mapped[datetime] = mapped_column(DateTime(timezone=True), default=utc_now, nullable=False)
    updated_at: Mapped[datetime] = mapped_column(DateTime(timezone=True), default=utc_now, onupdate=utc_now, nullable=False)
    last_opened_at: Mapped[datetime | None] = mapped_column(DateTime(timezone=True))
    # Server-issued, monotonic edit baseline.  It intentionally differs from
    # updated_at: timestamps are presentation only and cannot safely compare
    # edits made by devices with different clocks.
    content_revision: Mapped[int] = mapped_column(Integer, default=1, server_default="1", nullable=False)

    chapters = relationship("Chapter", back_populates="book", cascade="all, delete-orphan")
    characters = relationship("Character", back_populates="book", cascade="all, delete-orphan")
    agent_personas = relationship("BookAgentPersona", back_populates="book", cascade="all, delete-orphan")
    agent_model_bindings = relationship("BookAgentModelBinding", back_populates="book", cascade="all, delete-orphan")


class Character(Base):
    __tablename__ = "characters"

    id: Mapped[str] = mapped_column(String(36), primary_key=True, default=uuid_str)
    book_id: Mapped[str] = mapped_column(String(36), ForeignKey("books.id", ondelete="CASCADE"), nullable=False)
    name: Mapped[str] = mapped_column(Text, nullable=False)
    role: Mapped[str] = mapped_column(Text, default="", nullable=False)
    fixed_profile: Mapped[str] = mapped_column(Text, default="", nullable=False)
    created_at: Mapped[datetime] = mapped_column(DateTime(timezone=True), default=utc_now, nullable=False)
    updated_at: Mapped[datetime] = mapped_column(DateTime(timezone=True), default=utc_now, onupdate=utc_now, nullable=False)
    content_revision: Mapped[int] = mapped_column(Integer, default=1, server_default="1", nullable=False)

    book = relationship("Book", back_populates="characters")
    chapter_links = relationship("ChapterCharacter", back_populates="character", cascade="all, delete-orphan")


class Chapter(Base):
    __tablename__ = "chapters"
    __table_args__ = (UniqueConstraint("book_id", "index", name="uq_chapters_book_index"),)

    id: Mapped[str] = mapped_column(String(36), primary_key=True, default=uuid_str)
    book_id: Mapped[str] = mapped_column(String(36), ForeignKey("books.id", ondelete="CASCADE"), nullable=False)
    index: Mapped[int] = mapped_column(Integer, nullable=False)
    title: Mapped[str] = mapped_column(Text, default="", nullable=False)
    user_prompt: Mapped[str] = mapped_column(Text, default="", nullable=False)
    target_word_count: Mapped[int] = mapped_column(Integer, default=3000, nullable=False)
    author_note: Mapped[str] = mapped_column(Text, default="", nullable=False)
    draft_text: Mapped[str] = mapped_column(Text, default="", nullable=False)
    status: Mapped[str] = mapped_column(String(32), default="draft", nullable=False)
    # Persistent ownership token for background Writer jobs.  A client-side
    # chapter edit advances it, so a task holding an older token can never
    # promote a candidate or restore its old baseline.
    write_generation: Mapped[int] = mapped_column(Integer, default=0, server_default="0", nullable=False)
    source: Mapped[str] = mapped_column(String(32), default="agent", nullable=False)
    created_at: Mapped[datetime] = mapped_column(DateTime(timezone=True), default=utc_now, nullable=False)
    updated_at: Mapped[datetime] = mapped_column(DateTime(timezone=True), default=utc_now, onupdate=utc_now, nullable=False)
    content_revision: Mapped[int] = mapped_column(Integer, default=1, server_default="1", nullable=False)

    book = relationship("Book", back_populates="chapters")
    character_links = relationship("ChapterCharacter", back_populates="chapter", cascade="all, delete-orphan")


class ChapterCharacter(Base):
    __tablename__ = "chapter_characters"
    __table_args__ = (UniqueConstraint("chapter_id", "character_id", name="uq_chapter_character"),)

    id: Mapped[str] = mapped_column(String(36), primary_key=True, default=uuid_str)
    chapter_id: Mapped[str] = mapped_column(String(36), ForeignKey("chapters.id", ondelete="CASCADE"), nullable=False)
    character_id: Mapped[str] = mapped_column(String(36), ForeignKey("characters.id", ondelete="CASCADE"), nullable=False)
    chapter = relationship("Chapter", back_populates="character_links")
    character = relationship("Character", back_populates="chapter_links")


class AgentPersona(Base):
    __tablename__ = "agent_personas"

    agent_role: Mapped[str] = mapped_column(String(32), primary_key=True)
    system_prompt: Mapped[str] = mapped_column(Text, nullable=False)
    updated_at: Mapped[datetime] = mapped_column(DateTime(timezone=True), default=utc_now, onupdate=utc_now, nullable=False)
    content_revision: Mapped[int] = mapped_column(Integer, default=1, server_default="1", nullable=False)


class BookAgentPersona(Base):
    """A book-scoped editable persona override.

    The absence of a row deliberately means "follow the current global
    persona".  Model bindings and program protocols never live in this table.
    """

    __tablename__ = "book_agent_personas"
    __table_args__ = (UniqueConstraint("book_id", "agent_role", name="uq_book_agent_persona_role"),)

    id: Mapped[str] = mapped_column(String(36), primary_key=True, default=uuid_str)
    book_id: Mapped[str] = mapped_column(String(36), ForeignKey("books.id", ondelete="CASCADE"), nullable=False, index=True)
    agent_role: Mapped[str] = mapped_column(String(32), nullable=False)
    editable_persona: Mapped[str] = mapped_column(Text, nullable=False)
    created_at: Mapped[datetime] = mapped_column(DateTime(timezone=True), default=utc_now, nullable=False)
    updated_at: Mapped[datetime] = mapped_column(DateTime(timezone=True), default=utc_now, onupdate=utc_now, nullable=False)
    content_revision: Mapped[int] = mapped_column(Integer, default=1, server_default="1", nullable=False)

    book = relationship("Book", back_populates="agent_personas")


class BookOverrideRevision(Base):
    """Retain the last deleted override revision to prevent delete/recreate ABA."""
    __tablename__ = "book_override_revisions"
    book_id: Mapped[str] = mapped_column(String(36), ForeignKey("books.id", ondelete="CASCADE"), primary_key=True)
    kind: Mapped[str] = mapped_column(String(32), primary_key=True)
    agent_role: Mapped[str] = mapped_column(String(32), primary_key=True)
    last_revision: Mapped[int] = mapped_column(Integer, nullable=False, default=0)


class LLMProfile(Base):
    __tablename__ = "llm_profiles"

    id: Mapped[str] = mapped_column(String(36), primary_key=True, default=uuid_str)
    name: Mapped[str] = mapped_column(Text, nullable=False)
    provider: Mapped[str] = mapped_column(Text, default="openai-compatible", nullable=False)
    base_url: Mapped[str] = mapped_column(Text, nullable=False)
    api_key_encrypted: Mapped[str] = mapped_column(Text, nullable=False)
    model_name: Mapped[str] = mapped_column(Text, nullable=False)
    created_at: Mapped[datetime] = mapped_column(DateTime(timezone=True), default=utc_now, nullable=False)
    updated_at: Mapped[datetime] = mapped_column(DateTime(timezone=True), default=utc_now, onupdate=utc_now, nullable=False)
    content_revision: Mapped[int] = mapped_column(Integer, default=1, server_default="1", nullable=False)


class AgentModelBinding(Base):
    __tablename__ = "agent_model_bindings"

    agent_role: Mapped[str] = mapped_column(String(32), primary_key=True)
    llm_profile_id: Mapped[str | None] = mapped_column(String(36), ForeignKey("llm_profiles.id", ondelete="SET NULL"))
    thinking_enabled: Mapped[bool | None] = mapped_column(nullable=True)
    reasoning_effort: Mapped[str | None] = mapped_column(String(32), nullable=True)
    temperature: Mapped[float | None] = mapped_column(nullable=True)
    updated_at: Mapped[datetime] = mapped_column(DateTime(timezone=True), default=utc_now, onupdate=utc_now, nullable=False)
    content_revision: Mapped[int] = mapped_column(Integer, default=1, server_default="1", nullable=False)


class BookAgentModelBinding(Base):
    """A complete per-book model binding override.

    There is no field-level inheritance: no row means follow the global
    binding, and a row contains every user-configurable binding field.
    """

    __tablename__ = "book_agent_model_bindings"
    __table_args__ = (UniqueConstraint("book_id", "agent_role", name="uq_book_agent_model_binding_role"),)

    id: Mapped[str] = mapped_column(String(36), primary_key=True, default=uuid_str)
    book_id: Mapped[str] = mapped_column(String(36), ForeignKey("books.id", ondelete="CASCADE"), nullable=False, index=True)
    agent_role: Mapped[str] = mapped_column(String(32), nullable=False)
    # SET NULL preserves the author's per-book choice for inspection if a
    # global profile is removed; resolution safely falls back to global.
    llm_profile_id: Mapped[str | None] = mapped_column(String(36), ForeignKey("llm_profiles.id", ondelete="SET NULL"))
    thinking_enabled: Mapped[bool | None] = mapped_column(nullable=True)
    reasoning_effort: Mapped[str | None] = mapped_column(String(32), nullable=True)
    temperature: Mapped[float | None] = mapped_column(nullable=True)
    content_revision: Mapped[int] = mapped_column(Integer, default=1, server_default="1", nullable=False)
    created_at: Mapped[datetime] = mapped_column(DateTime(timezone=True), default=utc_now, nullable=False)
    updated_at: Mapped[datetime] = mapped_column(DateTime(timezone=True), default=utc_now, onupdate=utc_now, nullable=False)

    book = relationship("Book", back_populates="agent_model_bindings")


class SearchDocument(Base):
    """Rebuildable, user-visible search projection; never stores candidates."""

    __tablename__ = "search_documents"
    __table_args__ = (
        Index("ix_search_documents_book_type", "book_id", "result_type"),
        Index("ix_search_documents_chapter", "chapter_id"),
        Index("ix_search_documents_character", "character_id"),
    )

    id: Mapped[str] = mapped_column(String(160), primary_key=True)
    book_id: Mapped[str] = mapped_column(String(36), ForeignKey("books.id", ondelete="CASCADE"), nullable=False)
    chapter_id: Mapped[str | None] = mapped_column(String(36), ForeignKey("chapters.id", ondelete="CASCADE"), nullable=True)
    character_id: Mapped[str | None] = mapped_column(String(36), ForeignKey("characters.id", ondelete="CASCADE"), nullable=True)
    result_type: Mapped[str] = mapped_column(String(24), nullable=False)
    field: Mapped[str] = mapped_column(String(20), nullable=False)
    title: Mapped[str] = mapped_column(Text, default="", nullable=False)
    body: Mapped[str] = mapped_column(Text, default="", nullable=False)
    updated_at: Mapped[datetime] = mapped_column(DateTime(timezone=True), default=utc_now, onupdate=utc_now, nullable=False)


class JobRun(Base):
    __tablename__ = "job_runs"

    id: Mapped[str] = mapped_column(String(36), primary_key=True, default=uuid_str)
    chapter_id: Mapped[str] = mapped_column(
        String(36), ForeignKey("chapters.id", ondelete="CASCADE"), index=True, nullable=False
    )
    kind: Mapped[str] = mapped_column(String(16), nullable=False)
    phase: Mapped[str] = mapped_column(String(32), nullable=False)
    attempt: Mapped[int | None] = mapped_column(Integer, nullable=True)
    error_code: Mapped[str | None] = mapped_column(String(64), nullable=True)
    error_message: Mapped[str | None] = mapped_column(Text, nullable=True)
    error_context: Mapped[dict | None] = mapped_column(JSON, nullable=True)
    violations: Mapped[list | None] = mapped_column(JSON, nullable=True)
    memory_context: Mapped[dict | None] = mapped_column(JSON, nullable=True)
    checker_result: Mapped[dict | None] = mapped_column(JSON, nullable=True)
    # The durable check-attempt record.  Candidate text remains server-only;
    # these references let a retry reuse exactly the candidate and frozen
    # production input that produced it without holding a transaction open
    # during an LLM call.
    candidate_id: Mapped[str | None] = mapped_column(String(36), nullable=True, index=True)
    input_snapshot: Mapped[dict | None] = mapped_column(JSON, nullable=True)
    input_fingerprint: Mapped[str | None] = mapped_column(String(64), nullable=True, index=True)
    # No endpoint/key is retained here. This documents the exact effective
    # model settings captured when an in-flight task was started.
    model_binding_snapshot: Mapped[dict | None] = mapped_column(JSON, nullable=True)
    bible_sha256: Mapped[str | None] = mapped_column(String(64), nullable=True)
    draft_fingerprint: Mapped[str | None] = mapped_column(String(64), nullable=True)
    chapter_write_generation: Mapped[int | None] = mapped_column(Integer, nullable=True)
    created_at: Mapped[datetime] = mapped_column(DateTime(timezone=True), default=utc_now, nullable=False)
    updated_at: Mapped[datetime] = mapped_column(DateTime(timezone=True), default=utc_now, onupdate=utc_now, nullable=False)
    finished_at: Mapped[datetime | None] = mapped_column(DateTime(timezone=True), nullable=True)


class ChapterDraftCandidate(Base):
    __tablename__ = "chapter_draft_candidates"

    id: Mapped[str] = mapped_column(String(36), primary_key=True, default=uuid_str)
    chapter_id: Mapped[str] = mapped_column(
        String(36), ForeignKey("chapters.id", ondelete="CASCADE"), index=True, nullable=False
    )
    job_id: Mapped[str | None] = mapped_column(
        String(36), ForeignKey("job_runs.id", ondelete="SET NULL"), index=True, nullable=True
    )
    attempt: Mapped[int] = mapped_column(Integer, nullable=False)
    draft_text: Mapped[str] = mapped_column(Text, nullable=False)
    non_whitespace_count: Mapped[int] = mapped_column(Integer, nullable=False)
    finish_reason: Mapped[str | None] = mapped_column(String(64), nullable=True)
    deterministic_violations: Mapped[list | None] = mapped_column(JSON, nullable=True)
    checker_result: Mapped[dict | None] = mapped_column(JSON, nullable=True)
    # Mutable aggregate for the newest completed checker attempt.  Every
    # individual attempt is immutable in JobRun; this row is only updated by
    # a compare-and-set against `latest_checker_attempt_id`.
    checker_input_snapshot: Mapped[dict[str, Any]] = mapped_column(
        MutableDict.as_mutable(JSON), default=dict, nullable=False, server_default="{}"
    )
    checker_input_fingerprint: Mapped[str | None] = mapped_column(String(64), nullable=True)
    latest_checker_attempt_id: Mapped[str | None] = mapped_column(String(36), nullable=True, index=True)
    bible_sha256: Mapped[str | None] = mapped_column(String(64), nullable=True)
    draft_fingerprint: Mapped[str | None] = mapped_column(String(64), nullable=True)
    is_current: Mapped[bool] = mapped_column(default=False, nullable=False)
    created_at: Mapped[datetime] = mapped_column(DateTime(timezone=True), default=utc_now, nullable=False)
    updated_at: Mapped[datetime] = mapped_column(DateTime(timezone=True), default=utc_now, onupdate=utc_now, nullable=False)


class LLMCallAudit(Base):
    __tablename__ = "llm_call_audits"

    # No prompt / body / api_key columns are defined here on purpose.
    id: Mapped[str] = mapped_column(String(36), primary_key=True, default=uuid_str)
    agent_role: Mapped[str] = mapped_column(String(32), nullable=False)
    model_name: Mapped[str] = mapped_column(Text, default="", nullable=False)
    duration_ms: Mapped[int] = mapped_column(Integer, nullable=False)
    prompt_tokens: Mapped[int | None] = mapped_column(Integer, nullable=True)
    completion_tokens: Mapped[int | None] = mapped_column(Integer, nullable=True)
    total_tokens: Mapped[int | None] = mapped_column(Integer, nullable=True)
    finish_reason: Mapped[str | None] = mapped_column(String(64), nullable=True)
    error_code: Mapped[str | None] = mapped_column(String(64), nullable=True)
    # Offline-troubleshooting only; already whitelist-extracted, never a raw body.
    upstream_reason: Mapped[str | None] = mapped_column(Text, nullable=True)
    chapter_id: Mapped[str | None] = mapped_column(String(36), nullable=True)
    job_id: Mapped[str | None] = mapped_column(String(36), nullable=True)
    created_at: Mapped[datetime] = mapped_column(DateTime(timezone=True), default=utc_now, nullable=False)
