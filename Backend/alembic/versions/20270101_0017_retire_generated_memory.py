"""Retire generated memory and rebuild search from author-visible records.

Revision ID: 20270101_0017
Revises: 20261002_0016
"""

from alembic import op
import sqlalchemy as sa


revision = "20270101_0017"
down_revision = "20261002_0016"
branch_labels = None
depends_on = None

_LEGACY_ROLES = "('memory_selector', 'extractor')"
_MEMORY_TABLES = (
    "chapter_archive_state_deltas",
    "chapter_archive_fact_participants",
    "chapter_archive_facts",
    "chapter_archive_revisions",
    "character_state_changes",
    "character_field_patches",
    "character_events",
)
_CHAPTER_MEMORY_COLUMNS = (
    "headline", "long_summary", "state_changes", "unresolved_items", "atomic_memories",
    "exempted_character_names", "archive_status", "active_archive_revision_id",
    "archive_input_fingerprint", "legacy_archive_eligible",
)
_JOB_MEMORY_COLUMNS = (
    "archive_revision_id", "parent_job_id", "context_limitations", "updated_character_ids", "added_event_ids",
)


def _check_integrity(connection) -> None:
    if connection.exec_driver_sql("PRAGMA integrity_check").scalars().all() != ["ok"]:
        raise RuntimeError("SQLite integrity check failed")
    if connection.exec_driver_sql("PRAGMA foreign_key_check").first() is not None:
        raise RuntimeError("SQLite foreign-key check failed")


def _retire_jobs(connection) -> None:
    connection.exec_driver_sql("""
        DELETE FROM job_runs
        WHERE kind <> 'accept' AND NOT (
            kind IN ('write', 'check', 'reader')
            AND COALESCE(json_extract(model_binding_snapshot, '$.protocol_version'), '') = 'production-input-v4'
        )
    """)
    # Candidates originally produced by the removed workflow are private even
    # when they still carry an old is_current flag. Never repopulate chapter text.
    connection.exec_driver_sql("""
        DELETE FROM chapter_draft_candidates
        WHERE NOT EXISTS (
            SELECT 1 FROM job_runs
            WHERE id = chapter_draft_candidates.job_id
              AND chapter_id = chapter_draft_candidates.chapter_id
              AND kind IN ('write', 'check')
        )
    """)
    # Build81 stores its Reader cache on write/reader runs. Retain only those
    # two fields so old memory payloads cannot survive inside a kept run.
    connection.exec_driver_sql("""
        UPDATE job_runs SET memory_context = CASE
            WHEN kind IN ('write', 'reader')
             AND json_type(memory_context, '$.reader_key') = 'text'
             AND length(json_extract(memory_context, '$.reader_key')) > 0
             AND json_type(memory_context, '$.reader_background') = 'text'
             AND length(trim(json_extract(memory_context, '$.reader_background'))) > 0
            THEN json_object(
                'reader_key', json_extract(memory_context, '$.reader_key'),
                'reader_background', json_extract(memory_context, '$.reader_background')
            )
            ELSE NULL
        END
        WHERE memory_context IS NOT NULL
    """)
    # Only the retired flow can leave an unaccompanied busy chapter behind.
    # Valid 3.0 in-flight work follows the ordinary startup recovery path.
    connection.exec_driver_sql("""
        UPDATE chapters
        SET status = CASE
                WHEN length(trim(draft_text)) > 0 THEN 'draft_ready' ELSE 'draft'
            END,
            content_revision = content_revision + 1,
            write_generation = write_generation + 1
        WHERE status IN ('writing', 'extracting')
          AND NOT EXISTS (
              SELECT 1 FROM job_runs
              WHERE chapter_id = chapters.id AND phase NOT IN ('done', 'failed', 'cancelled')
          )
    """)


def _retire_roles(connection) -> None:
    for table in (
        "agent_personas", "agent_model_bindings", "book_agent_personas",
        "book_agent_model_bindings", "book_override_revisions", "llm_call_audits",
    ):
        connection.exec_driver_sql(f"DELETE FROM {table} WHERE agent_role IN {_LEGACY_ROLES}")
    # Build81 stored the deleted row's own revision. Issue a distinct absence
    # revision so an editor still holding that row cannot recreate it.
    for kind, table in (("persona", "book_agent_personas"), ("model_binding", "book_agent_model_bindings")):
        connection.exec_driver_sql(f"""
            UPDATE book_override_revisions SET last_revision = last_revision + 1
            WHERE kind = ?
              AND NOT EXISTS (
                  SELECT 1 FROM {table} AS live
                  WHERE live.book_id = book_override_revisions.book_id
                    AND live.agent_role = book_override_revisions.agent_role
              )
        """, (kind,))
    # A deleted Reader Profile previously left a NULL book binding, which
    # inherited the global Reader. 3.1 reserves that NULL for an explicit
    # choice to follow Writer, so keep the old inherited behavior.
    connection.exec_driver_sql("""
        INSERT INTO book_override_revisions(book_id, kind, agent_role, last_revision)
        SELECT book_id, 'model_binding', agent_role, content_revision + 1
        FROM book_agent_model_bindings
        WHERE agent_role = 'reader' AND llm_profile_id IS NULL
        ON CONFLICT(book_id, kind, agent_role) DO UPDATE
        SET last_revision = max(last_revision, excluded.last_revision)
    """)
    connection.exec_driver_sql("""
        DELETE FROM book_agent_model_bindings WHERE agent_role = 'reader' AND llm_profile_id IS NULL
    """)


def _rebuild_search(connection) -> None:
    for suffix in ("au", "ad", "ai"):
        connection.exec_driver_sql(f"DROP TRIGGER search_documents_fts_{suffix}")
    connection.exec_driver_sql("DROP TABLE search_documents_fts")
    op.drop_table("search_documents")
    op.create_table(
        "search_documents",
        sa.Column("id", sa.String(160), primary_key=True),
        sa.Column("book_id", sa.String(36), sa.ForeignKey("books.id", ondelete="CASCADE"), nullable=False),
        sa.Column("chapter_id", sa.String(36), sa.ForeignKey("chapters.id", ondelete="CASCADE")),
        sa.Column("character_id", sa.String(36), sa.ForeignKey("characters.id", ondelete="CASCADE")),
        sa.Column("result_type", sa.String(24), nullable=False),
        sa.Column("field", sa.String(20), nullable=False),
        sa.Column("title", sa.Text(), nullable=False),
        sa.Column("body", sa.Text(), nullable=False),
        sa.Column("updated_at", sa.DateTime(timezone=True), nullable=False),
    )
    op.create_index("ix_search_documents_book_type", "search_documents", ["book_id", "result_type"])
    op.create_index("ix_search_documents_chapter", "search_documents", ["chapter_id"])
    op.create_index("ix_search_documents_character", "search_documents", ["character_id"])

    fields = (
        ("books", "book", "book_title", "title"),
        ("books", "book", "worldview", "world_setting"),
        ("chapters", "chapter", "chapter_title", "title"),
        ("chapters", "chapter", "bible", "user_prompt"),
        ("chapters", "chapter", "body", "draft_text"),
        ("chapters", "chapter", "author_note", "author_note"),
        ("characters", "character", "character", "name || char(10) || role || char(10) || fixed_profile"),
    )
    for table, result_type, field, body in fields:
        book_id = "id" if table == "books" else "book_id"
        chapter_id = "id" if table == "chapters" else "NULL"
        character_id = "id" if table == "characters" else "NULL"
        title = "name" if table == "characters" else "title"
        connection.exec_driver_sql(f"""
            INSERT INTO search_documents(id, book_id, chapter_id, character_id, result_type, field, title, body, updated_at)
            SELECT '{field}:' || id, {book_id}, {chapter_id}, {character_id}, '{result_type}', '{field}',
                   {title}, {body}, updated_at
            FROM {table}
            WHERE length(trim({body}, char(9, 10, 11, 12, 13, 32, 12288))) > 0
        """)
    connection.exec_driver_sql("""
        CREATE VIRTUAL TABLE search_documents_fts USING fts5(
            title, body, content='search_documents', content_rowid='rowid', tokenize='trigram'
        )
    """)
    connection.exec_driver_sql("""
        CREATE TRIGGER search_documents_fts_ai AFTER INSERT ON search_documents BEGIN
            INSERT INTO search_documents_fts(rowid, title, body) VALUES (new.rowid, new.title, new.body);
        END
    """)
    connection.exec_driver_sql("""
        CREATE TRIGGER search_documents_fts_ad AFTER DELETE ON search_documents BEGIN
            INSERT INTO search_documents_fts(search_documents_fts, rowid, title, body)
            VALUES ('delete', old.rowid, old.title, old.body);
        END
    """)
    connection.exec_driver_sql("""
        CREATE TRIGGER search_documents_fts_au AFTER UPDATE ON search_documents BEGIN
            INSERT INTO search_documents_fts(search_documents_fts, rowid, title, body)
            VALUES ('delete', old.rowid, old.title, old.body);
            INSERT INTO search_documents_fts(rowid, title, body) VALUES (new.rowid, new.title, new.body);
        END
    """)
    connection.exec_driver_sql("INSERT INTO search_documents_fts(search_documents_fts) VALUES ('rebuild')")
    connection.exec_driver_sql("""
        INSERT INTO search_documents_fts(search_documents_fts, rank) VALUES ('integrity-check', 1)
    """)


def upgrade() -> None:
    connection = op.get_bind()
    if connection.dialect.name != "sqlite":
        raise RuntimeError("ICTW memory retirement requires SQLite")
    version = connection.exec_driver_sql("SELECT sqlite_version()").scalar_one()
    if tuple(int(part) for part in version.split(".")) < (3, 35):
        raise RuntimeError("ICTW memory retirement requires SQLite 3.35 or newer")

    connection.exec_driver_sql("PRAGMA foreign_keys=ON")
    if connection.exec_driver_sql("PRAGMA foreign_keys").scalar_one() != 1:
        raise RuntimeError("SQLite foreign keys must be enabled before memory retirement")
    connection.exec_driver_sql("PRAGMA secure_delete=ON")
    if not connection.connection.driver_connection.in_transaction:
        connection.exec_driver_sql("BEGIN IMMEDIATE")
    _check_integrity(connection)

    for table in _MEMORY_TABLES:
        op.drop_table(table)
    _retire_jobs(connection)
    _retire_roles(connection)
    op.drop_index("ix_chapters_active_archive_revision_id", table_name="chapters")
    op.drop_index("ix_job_runs_archive_revision_id", table_name="job_runs")
    op.drop_index("ix_job_runs_parent_job_id", table_name="job_runs")

    # Native DROP COLUMN keeps the parent tables in place, avoiding SQLite's
    # ON DELETE CASCADE during a batch table rebuild.
    for table, columns in (
        ("chapters", _CHAPTER_MEMORY_COLUMNS),
        ("characters", ("dynamic_fields",)),
        ("job_runs", _JOB_MEMORY_COLUMNS),
    ):
        for column in columns:
            op.drop_column(table, column)
    _rebuild_search(connection)
    _check_integrity(connection)


def downgrade() -> None:
    raise RuntimeError("generated memory was removed; use the verified pre-upgrade backup for recovery")
