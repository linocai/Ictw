"""Tests for the author-data project package and export contracts."""

from __future__ import annotations

import hashlib
import io
import json
import zipfile
from types import SimpleNamespace

import pytest

import app.db as db_module
from app.models import Book, Chapter
from app.services import project_packages as packages


def _zip_entries(package: bytes) -> dict[str, bytes]:
    with zipfile.ZipFile(io.BytesIO(package)) as archive:
        return {name: archive.read(name) for name in archive.namelist()}


def _repack(entries: dict[str, bytes]) -> bytes:
    buffer = io.BytesIO()
    with zipfile.ZipFile(buffer, "w", zipfile.ZIP_DEFLATED) as archive:
        for name, value in entries.items():
            archive.writestr(name, value)
    return buffer.getvalue()


def _refresh_manifest(entries: dict[str, bytes]) -> None:
    manifest = json.loads(entries["manifest.json"])
    for name, raw in entries.items():
        if name == "manifest.json":
            continue
        manifest["entries"][name] = {"sha256": hashlib.sha256(raw).hexdigest(), "size": len(raw)}
    entries["manifest.json"] = json.dumps(
        manifest, ensure_ascii=False, sort_keys=True, separators=(",", ":")
    ).encode("utf-8")


def test_project_import_rejects_tampering_and_path_escape_without_partial_write(client, auth_headers):
    book = client.post("/api/v1/books", headers=auth_headers, json={"title": "原书"}).json()
    package = client.get(f"/api/v1/books/{book['id']}/project-export", headers=auth_headers).content
    original_count = len(client.get("/api/v1/books", headers=auth_headers).json())
    entries = _zip_entries(package)
    entries["book.json"] = json.dumps({"title": "被篡改", "world_setting": ""}).encode()
    tampered = client.post("/api/v1/books/project-import", headers=auth_headers, content=_repack(entries))
    assert tampered.status_code == 422
    assert len(client.get("/api/v1/books", headers=auth_headers).json()) == original_count

    escaped = io.BytesIO()
    with zipfile.ZipFile(escaped, "w") as archive:
        archive.writestr("../book.json", b"{}")
    escaped_response = client.post("/api/v1/books/project-import", headers=auth_headers, content=escaped.getvalue())
    assert escaped_response.status_code == 422
    assert len(client.get("/api/v1/books", headers=auth_headers).json()) == original_count


def test_project_import_skips_model_override_when_its_global_profile_is_missing(client, auth_headers):
    book = client.post("/api/v1/books", headers=auth_headers, json={"title": "模型恢复"}).json()
    package = client.get(f"/api/v1/books/{book['id']}/project-export", headers=auth_headers).content
    entries = _zip_entries(package)
    entries["model-bindings.json"] = json.dumps(
        [
            {
                "agent_role": "writer",
                "llm_profile_id": "profile-not-present-on-this-server",
                "thinking_enabled": False,
                "reasoning_effort": None,
                "temperature": 0.6,
            }
        ],
        ensure_ascii=False,
        separators=(",", ":"),
    ).encode("utf-8")
    _refresh_manifest(entries)
    response = client.post("/api/v1/books/project-import", headers=auth_headers, content=_repack(entries))
    assert response.status_code == 201, response.text
    restored = response.json()
    assert [warning["code"] for warning in restored["warnings"]] == ["model_binding_profile_missing"]
    bindings = client.get(
        f"/api/v1/books/{restored['book_id']}/agent-model-bindings", headers=auth_headers
    ).json()
    assert next(item for item in bindings if item["agent_role"] == "writer")["book_binding"] is None


def test_export_data_is_one_server_aggregate_for_client_prose_composition(client, auth_headers):
    book = client.post(
        "/api/v1/books", headers=auth_headers, json={"title": "聚合导出", "world_setting": "沿海城市"}
    ).json()
    client.post(
        f"/api/v1/books/{book['id']}/characters",
        headers=auth_headers,
        json={"name": "林昭", "role": "主角", "fixed_profile": "谨慎"},
    )
    chapter = client.post(
        f"/api/v1/books/{book['id']}/chapters", headers=auth_headers, json={"title": "开端", "user_prompt": "作者给这章的 Bible"}
    ).json()
    client.post(
        f"/api/v1/chapters/{chapter['id']}/import", headers=auth_headers, json={"draft_text": "正文"}
    )
    response = client.get(f"/api/v1/books/{book['id']}/export-data", headers=auth_headers)
    assert response.status_code == 200
    data = response.json()
    assert data["world_setting"] == "沿海城市"
    assert data["chapters"] == [{"id": chapter["id"], "index": 1, "title": "开端", "user_prompt": "作者给这章的 Bible", "draft_text": "正文", "status": "draft_ready"}]
    assert data["characters"] == [{"id": data["characters"][0]["id"], "name": "林昭", "role": "主角", "fixed_profile": "谨慎"}]
    assert client.get(f"/api/v1/books/{book['id']}/export-data").status_code == 401


def _http_book_chapter(client, headers, draft_text="合成正文。"):
    book = client.post("/api/v1/books", headers=headers, json={"title": "测试备份"}).raise_for_status().json()
    chapter = client.post(f"/api/v1/books/{book['id']}/chapters", headers=headers, json={"title": "测试章节"}).raise_for_status().json()
    client.patch(f"/api/v1/chapters/{chapter['id']}", headers=headers, json={"draft_text": draft_text}).raise_for_status()
    return book["id"], book, chapter["id"]


def test_200001_character_manuscript_round_trips_through_real_http(client, auth_headers):
    text = "文" * 200_000 + "终"
    book_id, _, _ = _http_book_chapter(client, auth_headers, text)
    count = len(client.get("/api/v1/books", headers=auth_headers).json())
    exported = client.get(f"/api/v1/books/{book_id}/project-export", headers=auth_headers)
    assert exported.status_code == 200, exported.text
    assert len(client.get("/api/v1/books", headers=auth_headers).json()) == count
    serialized = json.loads(_zip_entries(exported.content)["chapters.json"])[0]["draft_text"]
    assert serialized.encode() == text.encode()
    restored = client.post("/api/v1/books/project-import", headers=auth_headers, content=exported.content)
    assert restored.status_code == 201, restored.text
    chapters = client.get(f"/api/v1/books/{restored.json()['book_id']}/chapters", headers=auth_headers).json()
    detail = client.get(f"/api/v1/chapters/{chapters[0]['id']}", headers=auth_headers).json()
    assert detail["draft_text"].encode() == text.encode()


@pytest.mark.parametrize("field", ["world_setting", "user_prompt", "author_note"])
def test_export_rejects_data_that_the_restore_contract_cannot_accept(client, auth_headers, field):
    book_id, _, chapter_id = _http_book_chapter(client, auth_headers)
    with db_module.SessionLocal() as db:
        row = db.get(Book, book_id) if field == "world_setting" else db.get(Chapter, chapter_id)
        setattr(row, field, "文" * 200_001)
        db.commit()
    count = len(client.get("/api/v1/books", headers=auth_headers).json())
    exported = client.get(f"/api/v1/books/{book_id}/project-export", headers=auth_headers)
    assert exported.status_code == 422
    assert exported.json()["detail"]["code"] == "project_export_invalid"
    assert len(client.get("/api/v1/books", headers=auth_headers).json()) == count


def test_exact_entry_byte_limit_is_shared_by_export_and_import(client, auth_headers):
    book_id, _, chapter_id = _http_book_chapter(client, auth_headers, "")
    with db_module.SessionLocal() as db:
        book, chapter = db.get(Book, book_id), db.get(Chapter, chapter_id)
        overhead = len(packages._package_entries(db, book)["chapters.json"])
        chapter.draft_text = "x" * (packages._MAX_ENTRY_BYTES - overhead)
        db.commit()
    exported = client.get(f"/api/v1/books/{book_id}/project-export", headers=auth_headers)
    assert exported.status_code == 200, exported.text
    entries = _zip_entries(exported.content)
    assert len(entries["chapters.json"]) == 20 * 1024 * 1024
    restored = client.post("/api/v1/books/project-import", headers=auth_headers, content=exported.content)
    assert restored.status_code == 201, restored.text
    count = len(client.get("/api/v1/books", headers=auth_headers).json())
    chapter_records = json.loads(entries["chapters.json"])
    chapter_records[0]["draft_text"] += "x"
    entries["chapters.json"] = packages._json_bytes(chapter_records)
    _refresh_manifest(entries)
    rejected = client.post("/api/v1/books/project-import", headers=auth_headers, content=_repack(entries))
    assert rejected.status_code == 422
    with db_module.SessionLocal() as db:
        db.get(Chapter, chapter_id).draft_text += "x"
        db.commit()
    rejected = client.get(f"/api/v1/books/{book_id}/project-export", headers=auth_headers)
    assert rejected.status_code == 422
    assert len(client.get("/api/v1/books", headers=auth_headers).json()) == count


@pytest.mark.parametrize("limit", ["_MAX_TOTAL_UNCOMPRESSED_BYTES", "_MAX_PACKAGE_BYTES"])
def test_package_capacity_limits_reject_both_directions(client, auth_headers, monkeypatch, limit):
    monkeypatch.setattr(packages, "datetime", SimpleNamespace(
        now=lambda _tz: SimpleNamespace(isoformat=lambda: "2026-09-29T00:00:00+00:00"),
    ))
    book_id, _, _ = _http_book_chapter(client, auth_headers)
    exported = client.get(f"/api/v1/books/{book_id}/project-export", headers=auth_headers)
    exported.raise_for_status()
    size = len(exported.content) if limit == "_MAX_PACKAGE_BYTES" else sum(map(len, _zip_entries(exported.content).values()))
    monkeypatch.setattr(packages, limit, size)
    client.get(f"/api/v1/books/{book_id}/project-export", headers=auth_headers).raise_for_status()
    client.post("/api/v1/books/project-import", headers=auth_headers, content=exported.content).raise_for_status()
    monkeypatch.setattr(packages, limit, size - 1)
    count = len(client.get("/api/v1/books", headers=auth_headers).json())
    rejected_export = client.get(f"/api/v1/books/{book_id}/project-export", headers=auth_headers)
    assert rejected_export.status_code == 422
    rejected_import = client.post("/api/v1/books/project-import", headers=auth_headers, content=exported.content)
    assert rejected_import.status_code == 422
    assert len(client.get("/api/v1/books", headers=auth_headers).json()) == count


@pytest.mark.parametrize("legacy_version", [1, 2, 3, 4, 5])
def test_old_package_keeps_only_author_data_and_supported_settings(client, auth_headers, legacy_version):
    book_id, _, chapter_id = _http_book_chapter(client, auth_headers, "合成的已定稿正文。")
    card = client.post(f"/api/v1/books/{book_id}/characters", headers=auth_headers, json={
        "name": "合成人物", "role": "读者", "fixed_profile": "守塔",
    }).raise_for_status().json()
    patched = client.patch(f"/api/v1/chapters/{chapter_id}", headers=auth_headers, json={
        "title": "合成章名", "user_prompt": "合成 Bible", "chapter_style": "作者原备注",
        "character_links": [{"character_id": card["id"]}],
    }).raise_for_status().json()
    final_headers = {**auth_headers, "If-Match": str(patched["content_revision"])}
    client.post(f"/api/v1/chapters/{chapter_id}/v3/accept", headers=final_headers, json={
        "override_checker": True, "allow_short_draft": True,
    }).raise_for_status()
    package = client.get(f"/api/v1/books/{book_id}/project-export", headers=auth_headers).raise_for_status().content
    entries = _zip_entries(package)
    assert "archives.json" not in entries
    manifest = json.loads(entries["manifest.json"])
    assert manifest["format_version"] == 6
    manifest["format_version"] = legacy_version
    entries["manifest.json"] = packages._json_bytes(manifest)
    chapters = json.loads(entries["chapters.json"])
    chapters[0].update({
        "headline": "LEGACY_SECRET_001", "long_summary": "LEGACY_SECRET_002",
        "state_changes": [{"text": "LEGACY_SECRET_003"}], "unresolved_items": [], "atomic_memories": [],
        "exempted_character_names": ["LEGACY_SECRET_004"],
    })
    if legacy_version >= 3:
        chapters[0]["legacy_memory"] = {"events": [{"event_text": "LEGACY_SECRET_005"}], "states": []}
    if legacy_version >= 5:
        chapters[0]["direct"] = False
    entries["chapters.json"] = packages._json_bytes(chapters)
    entries["archives.json"] = packages._json_bytes([{"summary": "LEGACY_SECRET_006"}])
    entries["personas.json"] = packages._json_bytes([
        {"agent_role": "extractor", "editable_persona": "LEGACY_SECRET_007"},
        {"agent_role": "memory_selector", "editable_persona": "LEGACY_SECRET_008"},
        {"agent_role": "writer", "editable_persona": "保持作者原有节奏。"},
    ])
    entries["model-bindings.json"] = packages._json_bytes([
        {"agent_role": role, "llm_profile_id": None, "thinking_enabled": None,
         "reasoning_effort": None, "temperature": None}
        for role in ("extractor", "memory_selector", "reader")
    ])
    _refresh_manifest(entries)
    restored = client.post("/api/v1/books/project-import", headers=auth_headers, content=_repack(entries))
    assert restored.status_code == 201, restored.text
    restored_id = restored.json()["book_id"]
    assert restored_id != book_id
    chapter_list = client.get(f"/api/v1/books/{restored_id}/chapters", headers=auth_headers).json()
    restored_chapter_id = chapter_list[0]["id"]
    assert restored_chapter_id != chapter_id
    chapter = client.get(f"/api/v1/chapters/{restored_chapter_id}", headers=auth_headers).json()
    assert chapter["status"] == "finalized"
    assert chapter["draft_text"] == "合成的已定稿正文。"
    assert chapter["summary"] == ""
    assert chapter["author_note"] == chapter["chapter_style"] == "作者原备注"
    assert chapter["user_prompt"] == "合成 Bible"
    restored_cards = client.get(f"/api/v1/books/{restored_id}/characters", headers=auth_headers).json()
    assert restored_cards[0]["fixed_profile"] == "守塔"
    assert restored_cards[0]["id"] != card["id"]
    assert chapter["character_links"][0]["character_id"] == restored_cards[0]["id"]
    assert client.get(f"/api/v1/chapters/{restored_chapter_id}/rewrite-preview", headers=auth_headers).json()["affected_chapters"] == []
    reexport = client.get(f"/api/v1/books/{restored_id}/project-export", headers=auth_headers).raise_for_status()
    reexported = _zip_entries(reexport.content)
    assert "archives.json" not in reexported
    assert all(b"LEGACY_SECRET_" not in contents for contents in reexported.values())
    assert json.loads(reexported["personas.json"]) == [{"agent_role": "writer", "editable_persona": "保持作者原有节奏。"}]
    assert json.loads(reexported["model-bindings.json"]) == []
    assert client.get("/api/v1/search", headers=auth_headers, params={"q": "LEGACY_SECRET"}).json()["items"] == []
