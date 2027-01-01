"""Chapter removal and read-only reopen compatibility on the current workflow."""

from __future__ import annotations

import app.db as database
from app.models import Chapter, JobRun


def _book_with_chapters(client, headers):
    book_id = client.post("/api/v1/books", headers=headers, json={"title": "测试"})
    book_id = book_id.raise_for_status().json()["id"]
    ids = [
        client.post(f"/api/v1/books/{book_id}/chapters", headers=headers, json={"title": f"第{index}章"})
        .raise_for_status().json()["id"]
        for index in (1, 2)
    ]
    return book_id, ids


def test_delete_rejects_earlier_chapter_without_canceling_its_job(client, auth_headers):
    _, (first, last) = _book_with_chapters(client, auth_headers)
    with database.SessionLocal() as db:
        jobs = []
        for chapter_id in (first, last):
            chapter = db.get(Chapter, chapter_id)
            chapter.status = "writing"
            run = JobRun(chapter_id=chapter_id, kind="write", phase="writing",
                         chapter_write_generation=chapter.write_generation,
                         model_binding_snapshot={"protocol_version": "production-input-v4"})
            db.add(run)
            jobs.append(run)
        db.commit()
        first_run, last_run = [job.id for job in jobs]

    first_response = client.delete(f"/api/v1/chapters/{first}", headers=auth_headers)
    assert first_response.status_code == 409
    assert first_response.json()["detail"]["code"] == "chapter_not_last"
    assert client.delete(f"/api/v1/chapters/{last}", headers=auth_headers).status_code == 204
    assert client.delete(f"/api/v1/chapters/{last}", headers=auth_headers).status_code == 204
    with database.SessionLocal() as db:
        assert db.get(JobRun, first_run).phase == "writing"
        assert db.get(Chapter, first).status == "writing"
        assert db.get(Chapter, last) is None
        assert db.get(JobRun, last_run) is None


def test_rewrite_preview_is_read_only_and_reopen_retains_visible_text(client, auth_headers):
    _, (first, last) = _book_with_chapters(client, auth_headers)
    first_url = f"/api/v1/chapters/{first}"
    last_url = f"/api/v1/chapters/{last}"
    body = "重开时完整保留的作者正文。"
    imported = client.post(f"{first_url}/import", headers=auth_headers, json={"draft_text": body}).raise_for_status().json()
    final_headers = {**auth_headers, "If-Match": str(imported["content_revision"])}
    accepted = client.post(f"{first_url}/v3/accept", headers=final_headers, json={
        "override_checker": True, "allow_short_draft": True,
    }).raise_for_status().json()["chapter"]
    before = client.get(first_url, headers=auth_headers).raise_for_status().json()
    later = client.get(last_url, headers=auth_headers).raise_for_status().json()
    preview = client.get(f"{first_url}/rewrite-preview", headers=auth_headers).raise_for_status().json()
    assert preview == {"chapter_id": first, "index": 1, "affected_chapters": []}
    assert client.get(first_url, headers=auth_headers).json() == before
    assert client.get(last_url, headers=auth_headers).json() == later
    assert client.get("/api/v1/chapters/missing/rewrite-preview", headers=auth_headers).status_code == 404
    reopened = client.post(f"{first_url}/reopen", headers={**auth_headers, "If-Match": str(accepted["content_revision"])})
    assert reopened.status_code == 200, reopened.text
    assert reopened.json()["status"] == "draft_ready"
    assert reopened.json()["draft_text"] == body
    assert client.get(last_url, headers=auth_headers).json() == later
