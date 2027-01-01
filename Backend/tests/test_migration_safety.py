from __future__ import annotations

import hashlib
import json
import shutil
import sqlite3
import uuid
from contextlib import closing
from datetime import UTC, datetime, timedelta
from pathlib import Path

import pytest
from alembic import command
from alembic.config import Config
from sqlalchemy.exc import IntegrityError

from app.config import get_settings
from app.migration_safety import (
    CONFIRMATION_ENV,
    DOWNGRADE_CONFIRMATION,
    MANIFEST_ENV,
    MANIFEST_VERSION,
)


def _sha256(path: Path) -> str:
    digest = hashlib.sha256()
    with path.open("rb") as handle:
        for block in iter(lambda: handle.read(1024 * 1024), b""):
            digest.update(block)
    return digest.hexdigest()


def _manifest(database: Path, backup: Path, revisions: list[str]) -> dict[str, object]:
    digest = _sha256(database)
    now = datetime.now(UTC)
    return {
        "manifest_version": MANIFEST_VERSION,
        "purpose": "ictw-destructive-downgrade",
        "confirmation": DOWNGRADE_CONFIRMATION,
        "operation_id": str(uuid.uuid4()),
        "issued_at": now.isoformat(),
        "expires_at": (now + timedelta(minutes=10)).isoformat(),
        "service": {"stopped": True, "stopped_at": now.isoformat()},
        "source_database_sha256": digest,
        "backup": {"path": str(backup), "sha256": digest, "size_bytes": backup.stat().st_size},
        "approved_revisions": revisions,
    }


def _table_names(database: Path) -> set[str]:
    connection = sqlite3.connect(database)
    try:
        return {
            row[0]
            for row in connection.execute("SELECT name FROM sqlite_master WHERE type = 'table'").fetchall()
        }
    finally:
        connection.close()


def _revision(database: Path) -> str:
    connection = sqlite3.connect(database)
    try:
        return connection.execute("SELECT version_num FROM alembic_version").fetchone()[0]
    finally:
        connection.close()


def _upgrade_to(tmp_path: Path, monkeypatch, revision: str) -> tuple[Path, Config]:
    database = tmp_path / f"{revision}.db"
    monkeypatch.setenv("DATABASE_URL", f"sqlite:///{database}")
    monkeypatch.delenv(CONFIRMATION_ENV, raising=False)
    monkeypatch.delenv(MANIFEST_ENV, raising=False)
    get_settings.cache_clear()
    config = Config("alembic.ini")
    command.upgrade(config, revision)
    return database, config


def _authorize(monkeypatch, database: Path, revisions: list[str]) -> None:
    backup = database.with_name(f"{database.stem}.backup.db")
    shutil.copy2(database, backup)
    manifest = database.with_name(f"{database.stem}.manifest.json")
    manifest.write_text(json.dumps(_manifest(database, backup, revisions)), encoding="utf-8")
    monkeypatch.setenv(CONFIRMATION_ENV, DOWNGRADE_CONFIRMATION)
    monkeypatch.setenv(MANIFEST_ENV, str(manifest))


def test_book_persona_downgrade_fails_before_ddl_without_recovery_proof(tmp_path, monkeypatch) -> None:
    database, config = _upgrade_to(tmp_path, monkeypatch, "20260814_0012")
    before = _sha256(database)

    with pytest.raises(RuntimeError, match="destructive downgrade refused"):
        command.downgrade(config, "20260809_0011")

    assert _sha256(database) == before
    assert "book_agent_personas" in _table_names(database)
    assert _revision(database) == "20260814_0012"


def test_book_persona_downgrade_accepts_only_a_verified_stopped_service_backup(tmp_path, monkeypatch) -> None:
    database, config = _upgrade_to(tmp_path, monkeypatch, "20260814_0012")
    _authorize(monkeypatch, database, ["20260814_0012"])

    command.downgrade(config, "20260809_0011")

    assert "book_agent_personas" not in _table_names(database)
    assert _revision(database) == "20260809_0011"


def test_v220_contract_downgrade_fails_before_ddl_without_recovery_proof(tmp_path, monkeypatch) -> None:
    database, config = _upgrade_to(tmp_path, monkeypatch, "20260923_0014")
    before = _sha256(database)

    with pytest.raises(RuntimeError, match="destructive downgrade refused"):
        command.downgrade(config, "20260830_0013")

    assert _sha256(database) == before
    connection = sqlite3.connect(database)
    try:
        candidate_columns = {row[1] for row in connection.execute("PRAGMA table_info(chapter_draft_candidates)")}
        revision_columns = {row[1] for row in connection.execute("PRAGMA table_info(chapter_archive_revisions)")}
    finally:
        connection.close()
    assert {"checker_input_snapshot", "latest_checker_attempt_id"}.issubset(candidate_columns)
    assert {"diagnostics", "state_uncertainties"}.issubset(revision_columns)
    assert _revision(database) == "20260923_0014"


def test_archive_ledger_downgrade_fails_before_ddl_without_recovery_proof(tmp_path, monkeypatch) -> None:
    database, config = _upgrade_to(tmp_path, monkeypatch, "20260805_0010")
    before = _sha256(database)

    with pytest.raises(RuntimeError, match="destructive downgrade refused"):
        command.downgrade(config, "20260804_0009")

    assert _sha256(database) == before
    assert "chapter_archive_revisions" in _table_names(database)
    assert _revision(database) == "20260805_0010"


def test_archive_ledger_downgrade_accepts_a_verified_backup(tmp_path, monkeypatch) -> None:
    database, config = _upgrade_to(tmp_path, monkeypatch, "20260805_0010")
    _authorize(monkeypatch, database, ["20260805_0010"])

    command.downgrade(config, "20260804_0009")

    assert "chapter_archive_revisions" not in _table_names(database)
    assert _revision(database) == "20260804_0009"


def test_one_verified_manifest_can_cover_a_single_multi_revision_command(tmp_path, monkeypatch) -> None:
    database, config = _upgrade_to(tmp_path, monkeypatch, "20260814_0012")
    _authorize(monkeypatch, database, ["20260814_0012", "20260809_0011", "20260805_0010"])

    command.downgrade(config, "20260804_0009")

    tables = _table_names(database)
    assert "book_agent_personas" not in tables
    assert "chapter_archive_revisions" not in tables
    assert _revision(database) == "20260804_0009"


def test_every_existing_logical_data_loss_downgrade_uses_the_guard() -> None:
    versions = Path("alembic/versions")
    protected = {
        "20260709_0001_initial.py",
        "20260710_0002_v1_agent_chain.py",
        "20260710_0003_v1_1_jobs_audit_exemptions.py",
        "20260711_0004_binding_temperature.py",
        "20260711_0005_character_field_patches.py",
        "20260711_0006_error_context.py",
        "20260801_0007_v1_6_agent_foundation.py",
        "20260804_0009_character_state_projection.py",
        "20260805_0010_archive_v2_ledger.py",
        "20260809_0011_writer_generation.py",
        "20260814_0012_book_agent_personas.py",
        "20260830_0013_reliable_sync_search_models.py",
        "20260923_0014_v220_production_contract.py",
    }
    for filename in protected:
        source = (versions / filename).read_text(encoding="utf-8")
        downgrade = source[source.index("def downgrade()") :]
        assert "require_destructive_downgrade_authorization" in downgrade, filename


_V3_0_HEAD = "20261002_0016"
_V3_1_HEAD = "20270101_0017"


def _seed_generated_memory_fixture(database: Path) -> None:
    with closing(sqlite3.connect(database)) as connection, connection:
        connection.executescript("""
            PRAGMA foreign_keys=ON;
            INSERT INTO books (id, title, world_setting, created_at, updated_at, content_revision)
            VALUES ('book', '合成书', '作者世界观', '2026-12-31', '2026-12-31', 7);
            INSERT INTO characters (id, book_id, name, role, fixed_profile, dynamic_fields, created_at, updated_at)
            VALUES ('card', 'book', '合成人物', '朋友', '作者人设',
                    '{"persistent":"retired-state-marker"}', '2026-12-31', '2026-12-31');
            INSERT INTO chapters (
                id, book_id, "index", title, user_prompt, target_word_count, author_note, draft_text,
                headline, long_summary, status, source, created_at, updated_at, archive_status,
                legacy_archive_eligible, active_archive_revision_id, content_revision, write_generation
            ) VALUES
                ('old', 'book', 1, '旧章名', '旧章 Bible', 3333, '作者备注', '作者旧定稿',
                 'retired-headline-marker', 'retired-summary-marker', 'finalized', 'imported',
                 '2026-12-31', '2026-12-31', 'complete', 1, 'archive', 11, 13),
                ('visible', 'book', 2, '新章名', '新章 Bible', 4000, '新章备注', '三点零可见正文',
                 '', '', 'draft_ready', 'agent', '2026-12-31', '2026-12-31', 'stale', 0, NULL, 4, 5);
            INSERT INTO chapter_characters (id, chapter_id, character_id)
            VALUES ('link', 'old', 'card'), ('link2', 'visible', 'card');
            INSERT INTO character_events
                (id, book_id, character_id, chapter_id, event_type, event_text, created_at, updated_at)
            VALUES ('event', 'book', 'card', 'old', 'story', 'retired-event-marker', '2026-12-31', '2026-12-31');
            INSERT INTO character_field_patches
                (id, book_id, chapter_id, character_id, prior_values, prior_missing, created_at, updated_at)
            VALUES ('patch', 'book', 'old', 'card', '{"key":"retired-patch-marker"}', '[]', '2026-12-31', '2026-12-31');
            INSERT INTO character_state_changes
                (id, book_id, chapter_id, character_id, scope, slot, operation, value, evidence, created_at, updated_at)
            VALUES ('state', 'book', 'old', 'card', 'persistent', '当前目标', 'set',
                    'retired-projection-marker', 'evidence', '2026-12-31', '2026-12-31');
            INSERT INTO chapter_archive_revisions
                (id, chapter_id, revision, provenance, input_fingerprint, status, is_active, summary, created_at, updated_at)
            VALUES ('archive', 'old', 1, 'live', 'legacy-fingerprint', 'complete', 1,
                    'retired-archive-marker', '2026-12-31', '2026-12-31');
            INSERT INTO chapter_archive_facts
                (id, revision_id, position, fact_ref, fact_type, importance, fact_text, start_id, end_id, created_at)
            VALUES ('fact', 'archive', 1, 'F1', '剧情', 1, 'retired-fact-marker', 'P1', 'P1', '2026-12-31');
            INSERT INTO chapter_archive_fact_participants (id, fact_id, character_id, position)
            VALUES ('participant', 'fact', 'card', 1);
            INSERT INTO chapter_archive_state_deltas
                (id, revision_id, fact_id, position, character_id, scope, slot, operation, value, created_at, updated_at)
            VALUES ('delta', 'archive', 'fact', 1, 'card', 'persistent', '当前目标', 'set',
                    'retired-delta-marker', '2026-12-31', '2026-12-31');
            INSERT INTO job_runs
                (id, chapter_id, kind, phase, memory_context, model_binding_snapshot,
                 input_snapshot, candidate_id, chapter_write_generation, created_at, updated_at)
            VALUES
                ('old-write', 'old', 'write', 'done', '{"selector":"retired-duplicate-marker"}',
                 '{"protocol_version":"production-input-v3"}', '{}', 'old-reject', 13, '2026-12-31', '2026-12-31'),
                ('extract', 'old', 'extract', 'extracting', NULL, NULL, NULL, NULL, 13, '2026-12-31', '2026-12-31'),
                ('modern', 'visible', 'write', 'done',
                 '{"reader_key":"synthetic-cache-key","reader_background":"有效 Reader 背景","old":"retired-cache-marker"}',
                 '{"protocol_version":"production-input-v4"}',
                 '{"protocol_version":"production-input-v4","input_fingerprint":"proof-31"}',
                 'visible-candidate', 5, '2026-12-31', '2026-12-31'),
                ('accept', 'old', 'accept', 'done', NULL, NULL, NULL, NULL, 13, '2026-12-31', '2026-12-31');
            INSERT INTO chapter_draft_candidates
                (id, chapter_id, job_id, attempt, draft_text, non_whitespace_count,
                 checker_input_snapshot, latest_checker_attempt_id, is_current, created_at, updated_at)
            VALUES
                ('old-reject', 'old', 'old-write', 1, 'retired-old-rejected-draft', 8, '{}',
                 'old-write', 1, '2026-12-31', '2026-12-31'),
                ('visible-candidate', 'visible', 'modern', 1, '三点零可见正文', 8,
                 '{"protocol_version":"production-input-v4","input_fingerprint":"proof-31"}',
                 'modern', 1, '2026-12-31', '2026-12-31');
            INSERT INTO llm_profiles
                (id, name, provider, base_url, api_key_encrypted, model_name, created_at, updated_at)
            VALUES ('profile', '合成模型', 'openai', 'https://example.invalid', 'synthetic-unusable', 'synthetic',
                    '2026-12-31', '2026-12-31');
            INSERT OR REPLACE INTO agent_personas (agent_role, system_prompt, updated_at)
            VALUES ('writer', '作者全局人格', '2026-12-31'),
                   ('extractor', 'retired-persona-marker', '2026-12-31');
            INSERT OR REPLACE INTO agent_model_bindings (agent_role, llm_profile_id, updated_at)
            VALUES ('writer', 'profile', '2026-12-31'), ('memory_selector', 'profile', '2026-12-31');
            INSERT INTO book_agent_personas
                (id, book_id, agent_role, editable_persona, created_at, updated_at, content_revision)
            VALUES ('persona', 'book', 'writer', '作者单书人格', '2026-12-31', '2026-12-31', 7),
                   ('retired', 'book', 'extractor', 'retired-book-persona-marker', '2026-12-31', '2026-12-31', 1);
            INSERT INTO book_agent_model_bindings
                (id, book_id, agent_role, llm_profile_id, created_at, updated_at, content_revision)
            VALUES ('valid-binding', 'book', 'writer', 'profile', '2026-12-31', '2026-12-31', 4),
                   ('old-reader', 'book', 'reader', NULL, '2026-12-31', '2026-12-31', 5);
            INSERT INTO book_override_revisions (book_id, kind, agent_role, last_revision)
            VALUES ('book', 'persona', 'extractor', 3),
                   ('book', 'persona', 'checker', 8),
                   ('book', 'model_binding', 'checker', 9),
                   ('book', 'persona', 'writer', 3),
                   ('book', 'model_binding', 'writer', 2);
            INSERT INTO search_documents (id, book_id, chapter_id, result_type, title, body, updated_at)
            VALUES ('legacy-search', 'book', 'old', 'character_event', 'old', 'retired-search-marker', '2026-12-31');
        """)


def _seed_build81_visible_check(database: Path) -> tuple[str, str]:
    from sqlalchemy.orm import Session

    from app.db import make_engine
    from app.models import Chapter, ChapterDraftCandidate, JobRun
    from app.services.context import draft_fingerprint
    from app.services.production_context import _sha256, _stable_json, freeze_reader_input
    from app.services.reader_context import reader_input_key

    engine = make_engine(f"sqlite:///{database}")
    try:
        with Session(engine) as db:
            chapter = db.get(Chapter, "visible")
            run = db.get(JobRun, "modern")
            candidate = db.get(ChapterDraftCandidate, "visible-candidate")
            background = "有效 Reader 背景"
            key = reader_input_key(db, chapter)
            snapshot = freeze_reader_input(chapter, chapter.draft_text, key=key, background=background)
            snapshot.pop("reader_background_sha256")
            snapshot.pop("input_fingerprint")
            snapshot.update(
                world=chapter.book.world_setting,
                selected_characters=[{"id": "card", "name": "合成人物", "role": "朋友", "fixed_profile": "作者人设"}],
                reader_background=background,
            )
            sources = (
                ("draft", "draft", chapter.draft_text),
                ("bible", "bible", chapter.user_prompt),
                ("world", "world", chapter.book.world_setting),
                ("character", "character:card", _stable_json(snapshot["selected_characters"][0])),
                ("history", "reader_background", background),
            )
            snapshot["source_catalog"] = [
                {"kind": kind, "id": source, "semantic_id": f"{kind}:{source}", "text": value,
                 "content_sha256": _sha256(value)}
                for kind, source, value in sources
            ]
            fingerprint = _sha256(_stable_json(snapshot))
            snapshot["input_fingerprint"] = fingerprint
            draft_hash = draft_fingerprint(chapter, chapter.draft_text)
            result = {"verdict": "passed", "issues": [], "draft_fingerprint": draft_hash,
                      "input_fingerprint": fingerprint, "check_attempt_id": run.id}
            run.memory_context = {**run.memory_context, "reader_key": key}
            run.input_snapshot = candidate.checker_input_snapshot = snapshot
            run.input_fingerprint = candidate.checker_input_fingerprint = fingerprint
            run.draft_fingerprint = candidate.draft_fingerprint = draft_hash
            run.bible_sha256 = candidate.bible_sha256 = _sha256(chapter.user_prompt)
            run.checker_result = candidate.checker_result = result
            db.commit()
            return key, fingerprint
    finally:
        engine.dispose()


def _retained_author_rows(connection) -> list[list[tuple]]:
    queries = (
        "SELECT * FROM books",
        "SELECT id, book_id, name, role, fixed_profile, content_revision FROM characters",
        'SELECT id, book_id, "index", title, user_prompt, target_word_count, author_note, draft_text, '
        'status, source, content_revision, write_generation FROM chapters ORDER BY "index"',
        "SELECT * FROM chapter_characters ORDER BY id",
        "SELECT * FROM llm_profiles",
        "SELECT * FROM agent_personas WHERE agent_role='writer'",
        "SELECT * FROM agent_model_bindings WHERE agent_role='writer'",
        "SELECT * FROM book_agent_personas WHERE agent_role='writer'",
        "SELECT * FROM book_agent_model_bindings WHERE agent_role='writer'",
    )
    return [connection.execute(query).fetchall() for query in queries]


def test_generated_memory_upgrade_preserves_author_data_and_v3_proofs(tmp_path, monkeypatch):
    database, config = _upgrade_to(tmp_path, monkeypatch, _V3_0_HEAD)
    _seed_generated_memory_fixture(database)
    reader_key, proof_fingerprint = _seed_build81_visible_check(database)
    backup = tmp_path / "before-0017.db"
    with closing(sqlite3.connect(database)) as original, closing(sqlite3.connect(backup)) as backup_db:
        author_rows = _retained_author_rows(original)
        original.backup(backup_db)
        assert _retained_author_rows(backup_db) == author_rows
        assert backup_db.execute("PRAGMA integrity_check").fetchone() == ("ok",)
        assert backup_db.execute("PRAGMA foreign_key_check").fetchall() == []

    command.upgrade(config, "head")
    assert _revision(database) == _V3_1_HEAD
    assert {
        "chapter_archive_revisions", "chapter_archive_facts", "chapter_archive_fact_participants",
        "chapter_archive_state_deltas", "character_events", "character_state_changes", "character_field_patches",
    }.isdisjoint(_table_names(database))
    with closing(sqlite3.connect(database)) as upgraded:
        assert upgraded.execute("PRAGMA integrity_check").fetchone() == ("ok",)
        assert upgraded.execute("PRAGMA foreign_key_check").fetchall() == []
        assert _retained_author_rows(upgraded) == author_rows
        assert upgraded.execute("SELECT id, kind, candidate_id FROM job_runs ORDER BY id").fetchall() == [
            ("accept", "accept", None), ("modern", "write", "visible-candidate"),
        ]
        cache, proof = upgraded.execute("SELECT memory_context,input_snapshot FROM job_runs WHERE id='modern'").fetchone()
        assert json.loads(cache) == {"reader_key": reader_key, "reader_background": "有效 Reader 背景"}
        assert json.loads(proof)["input_fingerprint"] == proof_fingerprint
        assert upgraded.execute("SELECT id, draft_text, latest_checker_attempt_id FROM chapter_draft_candidates").fetchall() == [
            ("visible-candidate", "三点零可见正文", "modern"),
        ]
        assert {role for role, in upgraded.execute("SELECT agent_role FROM agent_personas")} <= {"writer", "checker", "reader", "inspiration_creator"}
        assert {role for role, in upgraded.execute("SELECT agent_role FROM agent_model_bindings")} <= {"writer", "checker", "reader", "inspiration_creator"}
        assert upgraded.execute("SELECT agent_role FROM book_agent_personas").fetchall() == [("writer",)]
        assert upgraded.execute("SELECT agent_role FROM book_agent_model_bindings").fetchall() == [("writer",)]
        assert set(upgraded.execute("SELECT kind, agent_role, last_revision FROM book_override_revisions")) == {
            ("model_binding", "reader", 6),
            ("persona", "checker", 9), ("model_binding", "checker", 10),
            ("persona", "writer", 3), ("model_binding", "writer", 2),
        }
        fields = set(upgraded.execute("SELECT field, body FROM search_documents").fetchall())
        assert {("book_title", "合成书"), ("worldview", "作者世界观"), ("chapter_title", "旧章名"),
                ("bible", "旧章 Bible"), ("author_note", "作者备注"), ("body", "作者旧定稿"),
                ("character", "合成人物\n朋友\n作者人设")} <= fields
        assert not any("retired-" in value for _, value in fields)
        assert upgraded.execute(
            "SELECT count(*) FROM search_documents_fts WHERE search_documents_fts MATCH 'retired'"
        ).fetchone() == (0,)
        assert upgraded.execute(
            "SELECT count(*) FROM search_documents_fts WHERE search_documents_fts MATCH '作者旧定稿'"
        ).fetchone() == (1,)
    assert b"retired-search-marker" not in database.read_bytes()
    assert b"retired-old-rejected-draft" not in database.read_bytes()

    with pytest.raises(RuntimeError, match="verified pre-upgrade backup"):
        command.downgrade(config, _V3_0_HEAD)
    assert _revision(database) == _V3_1_HEAD
    restored = tmp_path / "restored-0016.db"
    with closing(sqlite3.connect(backup)) as backup_db, closing(sqlite3.connect(restored)) as restored_db:
        backup_db.backup(restored_db)
        assert _retained_author_rows(restored_db) == author_rows
        assert restored_db.execute("PRAGMA integrity_check").fetchone() == ("ok",)
        assert restored_db.execute("PRAGMA foreign_key_check").fetchall() == []
        assert restored_db.execute("SELECT summary FROM chapter_archive_revisions").fetchone() == ("retired-archive-marker",)
    assert _revision(restored) == _V3_0_HEAD

    import app.db as db_module
    from app.main import create_app
    from fastapi.testclient import TestClient
    from sqlalchemy.orm import sessionmaker

    engine = db_module.make_engine(f"sqlite:///{database}")
    monkeypatch.setattr(db_module, "SessionLocal", sessionmaker(bind=engine, expire_on_commit=False))
    try:
        with TestClient(create_app()) as http:
            headers = {"Authorization": f"Bearer {get_settings().app_token}"}
            assert http.get("/api/v1/health", headers=headers).raise_for_status().json() == {
                "status": "ok", "version": "3.1",
            }
            old = http.get("/api/v1/chapters/old", headers=headers).raise_for_status().json()
            assert old["status"] == "finalized" and old["draft_text"] == "作者旧定稿"
            assert old["summary"] == "" and old["chapter_style"] == "作者备注"
            assert http.get("/api/v1/chapters/old/job", headers=headers).json()["visible_checker_result"] is None
            current = http.get("/api/v1/chapters/visible/job", headers=headers).raise_for_status().json()
            assert current["chapter"]["draft_text"] == "三点零可见正文"
            assert current["visible_checker_result"]["verdict"] == "passed"
            assert current["visible_checker_result"]["input_fingerprint"] == proof_fingerprint
            background = http.get("/api/v1/chapters/visible/v3/background", headers=headers).raise_for_status().json()
            assert background == {"text": "有效 Reader 背景", "stale": False}
            # Before the upgrade, Build81 persisted the revision of the row it
            # deleted. Old editors can still hold that version at cutover.
            for resource, old_revision, payload in (
                ("agent-personas", 8, {"editable_persona": "合成新审稿人格"}),
                ("agent-model-bindings", 9, {"llm_profile_id": "profile"}),
            ):
                path = f"/api/v1/books/book/{resource}/checker"
                old_headers = {**headers, "If-Match": f'"{old_revision}"'}
                assert http.put(path, headers=old_headers, json=payload).status_code == 409
                current_revision = http.get(path, headers=headers).raise_for_status().json()["content_revision"]
                assert current_revision == old_revision + 1
                fresh_headers = {**headers, "If-Match": f'"{current_revision}"'}
                updated = http.put(path, headers=fresh_headers, json=payload).raise_for_status().json()
                assert updated["content_revision"] > current_revision
    finally:
        engine.dispose()


def test_generated_memory_upgrade_rolls_back_schema_and_data_after_failed_job_cleanup(tmp_path, monkeypatch):
    database, config = _upgrade_to(tmp_path, monkeypatch, _V3_0_HEAD)
    _seed_generated_memory_fixture(database)
    with closing(sqlite3.connect(database)) as connection, connection:
        connection.executescript("""
            CREATE TRIGGER fail_job_cleanup BEFORE DELETE ON job_runs
            BEGIN SELECT RAISE(ABORT, 'synthetic cleanup failure'); END;
        """)
    before = _sha256(database)

    with pytest.raises(IntegrityError, match="synthetic cleanup failure"):
        command.upgrade(config, "head")

    assert _revision(database) == _V3_0_HEAD
    assert "chapter_archive_revisions" in _table_names(database)
    assert _sha256(database) == before
    with closing(sqlite3.connect(database)) as connection, connection:
        connection.execute("DROP TRIGGER fail_job_cleanup")
    command.upgrade(config, "head")
    assert _revision(database) == _V3_1_HEAD
