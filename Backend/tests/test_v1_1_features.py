from __future__ import annotations

import sqlite3

from alembic import command
from alembic.config import Config
from sqlalchemy import select, text

from app.config import get_settings
from app.db import make_engine
from app.llm.base import LLMError
from app.models import LLMCallAudit
from app.services.context import MIN_DRAFT_NONSPACE_CHARS, draft_violations, nonspace_len, truncate_to_nonspace
from test_v30_flow import _start_response


class FixedText:
    def __init__(self, text: str) -> None:
        self.text = text
        self.calls = 0
        self.last_finish_reason = "stop"
        self.model_name = "test-model"
        self.last_usage = {"prompt_tokens": 3, "completion_tokens": 4, "total_tokens": 7}

    def complete_stream(self, **kwargs):
        self.calls += 1
        yield from self.text

def test_draft_violation_word_count_boundary():
    assert not draft_violations("字" * MIN_DRAFT_NONSPACE_CHARS, "stop")
    assert draft_violations(" 字\n" * (MIN_DRAFT_NONSPACE_CHARS - 1), "stop")[0]["code"] == "minimum_length"
    assert not draft_violations("字" * 10_000, "stop")


def test_llm_audit_records_writer_row_without_secrets(client, auth_headers, wait_for_terminal):
    import app.db as db_module
    from app.llm.factory import get_writer_client

    book = client.post("/api/v1/books", headers=auth_headers, json={"title": "书"}).json()
    chapter = client.post(
        f"/api/v1/books/{book['id']}/chapters",
        headers=auth_headers,
        json={"user_prompt": "行动", "target_word_count": 20},
    ).json()
    client.app.dependency_overrides[get_writer_client] = lambda: FixedText("文" * 4000)
    assert _start_response(client, auth_headers, chapter, "write").status_code == 200
    assert wait_for_terminal(client, chapter["id"], auth_headers)["phase"] == "done"

    db = db_module.SessionLocal()
    try:
        rows = db.scalars(select(LLMCallAudit)).all()
    finally:
        db.close()
    writer_rows = [row for row in rows if row.agent_role == "writer"]
    assert writer_rows
    assert writer_rows[0].model_name == "test-model"
    assert writer_rows[0].total_tokens == 7

    columns = set(LLMCallAudit.__table__.columns.keys())
    assert not (columns & {"api_key", "prompt", "content", "draft_text", "system_prompt", "body"})


def test_llm_audit_records_error_code_on_failure(client, auth_headers, wait_for_terminal):
    import app.db as db_module
    from app.llm.factory import get_writer_client

    class FailingWriter(FixedText):
        def complete_stream(self, **kwargs):
            raise LLMError("upstream", code="llm_upstream_unavailable", retryable=True)
            yield  # pragma: no cover - keep generator

    book = client.post("/api/v1/books", headers=auth_headers, json={"title": "书"}).json()
    chapter = client.post(
        f"/api/v1/books/{book['id']}/chapters",
        headers=auth_headers,
        json={"user_prompt": "行动", "target_word_count": 20},
    ).json()
    client.app.dependency_overrides[get_writer_client] = lambda: FailingWriter("")
    assert _start_response(client, auth_headers, chapter, "write").status_code == 200
    assert wait_for_terminal(client, chapter["id"], auth_headers)["phase"] == "failed"

    db = db_module.SessionLocal()
    try:
        rows = db.scalars(select(LLMCallAudit)).all()
    finally:
        db.close()
    assert any(row.agent_role == "writer" and row.error_code == "llm_upstream_unavailable" for row in rows)


def test_llm_audit_drops_untrusted_upstream_reason_without_prompt_or_key(client, auth_headers, wait_for_terminal):
    import app.db as db_module
    from app.llm.factory import get_writer_client

    class FailingWriter(FixedText):
        def complete_stream(self, **kwargs):
            raise LLMError(
                "upstream rejected",
                code="llm_upstream_rejected",
                status_code=400,
                upstream_reason="PROMPT_ECHO_MARKER",
            )
            yield  # pragma: no cover - keep generator

    book = client.post("/api/v1/books", headers=auth_headers, json={"title": "书"}).json()
    chapter = client.post(
        f"/api/v1/books/{book['id']}/chapters",
        headers=auth_headers,
        json={"user_prompt": "行动", "target_word_count": 20},
    ).json()
    client.app.dependency_overrides[get_writer_client] = lambda: FailingWriter("")
    assert _start_response(client, auth_headers, chapter, "write").status_code == 200
    assert wait_for_terminal(client, chapter["id"], auth_headers)["phase"] == "failed"

    db = db_module.SessionLocal()
    try:
        rows = db.scalars(select(LLMCallAudit)).all()
    finally:
        db.close()
    writer_rows = [row for row in rows if row.agent_role == "writer"]
    assert writer_rows
    assert writer_rows[0].upstream_reason is None

    # Same invariant as test_llm_audit_records_writer_row_without_secrets, re-asserted
    # here because this row came from an upstream failure path.
    columns = set(LLMCallAudit.__table__.columns.keys())
    assert not (columns & {"api_key", "prompt", "content", "draft_text", "system_prompt", "body"})


def test_truncate_to_nonspace_helper():
    assert truncate_to_nonspace("abcdef", 3) == "abc"
    assert nonspace_len(truncate_to_nonspace("字" * 80, 60)) == 60
    assert truncate_to_nonspace("ab", 5) == "ab"
    assert truncate_to_nonspace("anything", 0) == ""


def test_v1_1_migration_upgrades_from_v1_head(tmp_path, monkeypatch):
    database_path = tmp_path / "v1_1_migration.db"
    database_url = f"sqlite:///{database_path}"
    monkeypatch.setenv("DATABASE_URL", database_url)
    get_settings.cache_clear()
    config = Config("alembic.ini")
    command.upgrade(config, "20260710_0002")

    connection = sqlite3.connect(database_path)
    try:
        connection.executescript(
            """
            PRAGMA foreign_keys=ON;
            INSERT INTO books VALUES('b','书','世界','2026-01-01','2026-01-01',NULL);
            INSERT INTO chapters VALUES(
                'c','b',1,'章','Bible',3000,'备注','正文','','','draft','agent','2026-01-01','2026-01-01'
            );
            """
        )
        connection.commit()
    finally:
        connection.close()

    command.upgrade(config, "head")
    engine = make_engine(database_url)
    with engine.connect() as migrated:
        chapter = migrated.execute(text(
            "SELECT title, user_prompt, author_note, draft_text, status FROM chapters WHERE id='c'"
        )).one()
        assert tuple(chapter) == ("章", "Bible", "备注", "正文", "draft")
        job_columns = {row[1] for row in migrated.exec_driver_sql("PRAGMA table_info(job_runs)").fetchall()}
        assert "chapter_write_generation" in job_columns
        assert migrated.exec_driver_sql("PRAGMA foreign_key_check").fetchall() == []
    get_settings.cache_clear()
