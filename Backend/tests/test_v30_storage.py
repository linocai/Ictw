"""3.0 integration boundaries. All content here is synthetic."""

import io
import json
import zipfile

import pytest
from sqlalchemy import select

import app.db as database
from app.main import recover_interrupted_chapters
from app.models import Book, BookAgentModelBinding, BookAgentPersona, Chapter, JobRun
from app.services.archive_v2 import archive_health_summaries, archive_read_model
from app.services.inspiration_context import build_inspiration_context
from app.services.project_packages import (
    ProjectPackageError, _read_project_package, _validated_records,
    export_project_package, import_project_package,
)
from app.services.write_ownership import invalidate_writer_inputs


def test_direct_finalization_roundtrip_and_inspiration(client):
    with database.SessionLocal() as db:
        book = Book(title="fixture")
        db.add(book)
        db.flush()
        rows = [Chapter(book_id=book.id, index=i, status="finalized", archive_status="direct",
                        draft_text=f"direct-{i} "+ "甲" * 4100) for i in (1, 2, 5)]
        current = Chapter(book_id=book.id, index=4, draft_text="exclude-current")
        db.add_all(rows + [current, Chapter(book_id=book.id, index=3, draft_text="exclude-draft")])
        db.commit()
        context = build_inspiration_context(db, current, title="", bible="", pacing_boundary="",
                                            selected_character_ids=[])
        assert context.mode == "continuation"
        assert set(context.source_chapter_indexes.values()) == {1, 2}
        assert "direct-1" in context.user_message and "direct-2" in context.user_message
        assert "direct-5" not in context.user_message and "exclude-" not in context.user_message
        package = export_project_package(db, book)
        with zipfile.ZipFile(io.BytesIO(package)) as z:
            assert json.loads(z.read("manifest.json"))["format_version"] == 5
        copy, warnings = import_project_package(db, package)
        assert not warnings
        db.flush()
        restored = list(db.scalars(select(Chapter).where(Chapter.book_id == copy.id,
                            Chapter.status == "finalized").order_by(Chapter.index)))
        health = archive_health_summaries(db, restored)
        assert [r.draft_text for r in restored] == [r.draft_text for r in rows]
        for r in restored:
            assert r.archive_status == health[r.id]["archive_status"] == "direct"
            assert not health[r.id]["archive_can_retry"]
            assert not archive_read_model(db, r)["can_retry"]
        records = _read_project_package(package)
        records["chapters.json"][0]["status"] = "draft"
        with pytest.raises(ProjectPackageError, match="direct"):
            _validated_records(records)


@pytest.mark.parametrize("kind,phase", [("reader", "selecting_memory"), ("check", "checking"),
                                        ("write", "checking")])
def test_restart_keeps_visible_manuscript(client, kind, phase):
    with database.SessionLocal() as db:
        chapter = Chapter(book=Book(title="fixture"), index=1, draft_text="new", status="draft_ready")
        db.add(chapter)
        db.flush()
        job = JobRun(chapter_id=chapter.id, kind=kind, phase=phase,
                     model_binding_snapshot={"protocol_version": "production-input-v4"})
        db.add(job)
        db.commit()
        recover_interrupted_chapters(db)
        db.refresh(job)
        db.refresh(chapter)
        assert job.phase == "failed" and job.error_code == "interrupted"
        assert chapter.draft_text == "new" and chapter.status == "draft_ready"
        if kind == "reader":
            assert job.error_context["agent_role"] == "reader"
        else:
            assert job.error_context["manuscript_state"] == "visible_draft_retained"
        job.phase = phase
        db.commit()
        invalidated = invalidate_writer_inputs(db, [chapter])
        assert [entry.job_id for entry in invalidated] == [job.id]
        db.commit()
        db.refresh(job)
        assert job.phase == "cancelled"


def test_reader_settings_alone_require_project_format_5(client):
    with database.SessionLocal() as db:
        book = Book(title="fixture")
        db.add(book)
        db.flush()
        db.add_all([
            BookAgentPersona(book_id=book.id, agent_role="reader", editable_persona="fixture-editor"),
            BookAgentModelBinding(book_id=book.id, agent_role="reader", thinking_enabled=True,
                                  reasoning_effort="max"),
        ])
        db.flush()
        package = export_project_package(db, book)
        with zipfile.ZipFile(io.BytesIO(package)) as z:
            assert json.loads(z.read("manifest.json"))["format_version"] == 5
        restored, warnings = import_project_package(db, package)
        assert not warnings
        db.flush()
        assert [(p.agent_role, p.editable_persona) for p in restored.agent_personas] == [("reader", "fixture-editor")]
        assert [(b.agent_role, b.thinking_enabled, b.reasoning_effort)
                for b in restored.agent_model_bindings] == [("reader", True, "max")]
