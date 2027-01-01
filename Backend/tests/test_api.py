import pytest

from app.llm.factory import get_writer_client
from app.services.write_jobs import write_registry
from test_v30_flow import _start_response


def test_bearer_token_required(client):
    assert client.get("/api/v1/health").status_code == 401


def test_every_route_requires_the_bearer_token(client):
    # A new router mounted without `dependencies=deps` would otherwise ship
    # unauthenticated; this walks the real route table instead of a fixed list.
    from fastapi.routing import APIRoute

    unprotected = []
    for route in client.app.routes:
        if not isinstance(route, APIRoute):
            continue
        method = "GET" if "GET" in route.methods else sorted(route.methods)[0]
        path = route.path
        for name in route.param_convertors:
            path = path.replace("{" + name + "}", "probe")
        response = client.request(method, path)
        if response.status_code != 401:
            unprotected.append((method, route.path, response.status_code))
    assert unprotected == []


def test_non_ascii_authorization_header_is_rejected_not_crashed(client):
    # Starlette decodes headers as latin-1 and hmac.compare_digest raises
    # TypeError on non-ASCII str, which used to escape as an unauthenticated
    # 500 that anyone could trigger from the public entrypoint.
    # Sent as raw bytes: an httpx str header would be rejected client-side,
    # while curl puts these bytes on the wire without complaint.
    response = client.get(
        "/api/v1/health", headers=[(b"authorization", b"Bearer \xc3\xa9")]
    )
    assert response.status_code == 401


def test_schema_and_interactive_docs_are_not_exposed(client):
    for path in ("/openapi.json", "/docs", "/redoc"):
        assert client.get(path).status_code == 404, path


def test_health_requires_the_schema_to_match_the_shipped_head(client, auth_headers):
    import app.db as db_module
    from app.main import APP_VERSION
    from sqlalchemy import text

    healthy = client.get("/api/v1/health", headers=auth_headers)
    assert healthy.status_code == 200
    assert healthy.json() == {"status": "ok", "version": APP_VERSION}
    with db_module.engine.begin() as connection:
        connection.execute(text("UPDATE alembic_version SET version_num = 'not-the-head'"))
    stale = client.get("/api/v1/health", headers=auth_headers)
    assert stale.status_code == 503
    assert stale.json()["detail"]["code"] == "schema_out_of_date"


def test_books_characters_chapters_flow_and_legacy_author_note(client, auth_headers):
    book = client.post(
        "/api/v1/books", headers=auth_headers, json={"title": "云上书", "world_setting": "天穹有两个月亮。"}
    ).json()
    character = client.post(
        f"/api/v1/books/{book['id']}/characters",
        headers=auth_headers,
        json={"name": "林夕", "role": "主角", "fixed_profile": "谨慎。"},
    ).json()
    chapter = client.post(
        f"/api/v1/books/{book['id']}/chapters",
        headers=auth_headers,
        json={
            "title": "第一章",
            "user_prompt": "林夕进入废城。",
            "chapter_style": "短句为主，冷静克制。",
            "character_links": [{"character_id": character["id"], "chapter_note": "旧客户端字段"}],
        },
    ).json()
    assert chapter["author_note"] == "短句为主，冷静克制。"
    assert chapter["chapter_style"] == chapter["author_note"]
    assert chapter["summary"] == ""
    assert "exempted_character_names" not in chapter
    assert chapter["character_links"] == [{"character_id": character["id"], "chapter_note": ""}]


def test_patch_chapter_can_add_and_resend_character_links(client, auth_headers):
    book = client.post("/api/v1/books", headers=auth_headers, json={"title": "书"}).json()
    character = client.post(
        f"/api/v1/books/{book['id']}/characters",
        headers=auth_headers,
        json={"name": "林夕"},
    ).json()
    chapter = client.post(
        f"/api/v1/books/{book['id']}/chapters",
        headers=auth_headers,
        json={"title": "第一章"},
    ).json()
    links = [{"character_id": character["id"]}]

    added = client.patch(
        f"/api/v1/chapters/{chapter['id']}",
        headers=auth_headers,
        json={"character_links": links},
    )
    assert added.status_code == 200
    assert added.json()["character_links"] == [{"character_id": character["id"], "chapter_note": ""}]

    resent = client.patch(
        f"/api/v1/chapters/{chapter['id']}",
        headers=auth_headers,
        json={"character_links": links},
    )
    assert resent.status_code == 200
    assert resent.json()["character_links"] == added.json()["character_links"]


def test_delete_only_removes_the_last_chapter_and_stays_idempotent(client, auth_headers):
    book = client.post("/api/v1/books", headers=auth_headers, json={"title": "书"}).json()
    chapters = [
        client.post(f"/api/v1/books/{book['id']}/chapters", headers=auth_headers, json={"title": str(i)}).json()
        for i in range(3)
    ]
    rejected = client.delete(f"/api/v1/chapters/{chapters[1]['id']}", headers=auth_headers)
    assert rejected.status_code == 409
    assert rejected.json()["detail"]["code"] == "chapter_not_last"
    assert rejected.json()["detail"]["details"] == {"index": 2, "last_index": 3}
    # A refused delete leaves the book exactly as it was, chapter and all.
    listed = client.get(f"/api/v1/books/{book['id']}/chapters", headers=auth_headers).json()
    assert [item["index"] for item in listed] == [1, 2, 3]
    assert client.get(f"/api/v1/chapters/{chapters[1]['id']}", headers=auth_headers).status_code == 200

    assert client.delete(f"/api/v1/chapters/{chapters[2]['id']}", headers=auth_headers).status_code == 204
    listed = client.get(f"/api/v1/books/{book['id']}/chapters", headers=auth_headers).json()
    assert [item["index"] for item in listed] == [1, 2]
    # Idempotence outranks the gate: a retried delete of an id that is already
    # gone must not come back as "not the last chapter".
    assert client.delete(f"/api/v1/chapters/{chapters[2]['id']}", headers=auth_headers).status_code == 204


def test_write_commit_failure_releases_its_reserved_owner(client, auth_headers, monkeypatch):
    from sqlalchemy.orm import Session

    book = client.post("/api/v1/books", headers=auth_headers, json={"title": "书"}).json()
    chapter = client.post(
        f"/api/v1/books/{book['id']}/chapters", headers=auth_headers, json={"user_prompt": "本章意图"}
    ).json()
    original_reserve = write_registry.reserve
    original_commit = Session.commit
    reserved = False
    failed_once = False

    def observe_reserve(job, **kwargs):
        nonlocal reserved
        original_reserve(job, **kwargs)
        if job.chapter_id == chapter["id"] and job.kind == "write":
            reserved = True

    def fail_first_commit(session):
        nonlocal failed_once
        if reserved and not failed_once:
            failed_once = True
            raise RuntimeError("synthetic write registration failure")
        return original_commit(session)

    monkeypatch.setattr(write_registry, "reserve", observe_reserve)
    monkeypatch.setattr(Session, "commit", fail_first_commit)
    with pytest.raises(RuntimeError, match="synthetic write registration failure"):
        _start_response(client, auth_headers, chapter, "write")

    assert write_registry.get_live(chapter["id"]) is None
    assert client.get(f"/api/v1/chapters/{chapter['id']}", headers=auth_headers).json()["status"] == "draft"


def test_write_launch_failure_restores_baseline_and_releases_owner(
    client, auth_headers, wait_for_terminal, monkeypatch
):
    book = client.post("/api/v1/books", headers=auth_headers, json={"title": "书"}).json()
    chapter = client.post(
        f"/api/v1/books/{book['id']}/chapters", headers=auth_headers, json={"user_prompt": "本章意图"}
    ).json()
    original_launch = write_registry.launch

    def fail_write_launch(job, _session_factory, **kwargs):
        if job.kind == "write":
            raise RuntimeError("synthetic write launch failure")
        return original_launch(job, _session_factory, **kwargs)

    monkeypatch.setattr(write_registry, "launch", fail_write_launch)
    with pytest.raises(RuntimeError, match="synthetic write launch failure"):
        _start_response(client, auth_headers, chapter, "write")

    assert write_registry.get_live(chapter["id"]) is None
    failed = client.get(f"/api/v1/chapters/{chapter['id']}/job", headers=auth_headers).json()
    assert failed["phase"] == "failed"
    assert failed["error_code"] == "writing_start_failed"
    assert client.get(f"/api/v1/chapters/{chapter['id']}", headers=auth_headers).json()["status"] == "draft"

    monkeypatch.setattr(write_registry, "launch", original_launch)
    chapter = failed["chapter"]
    _start_response(client, auth_headers, chapter, "write").raise_for_status()
    assert wait_for_terminal(client, chapter["id"], auth_headers)["phase"] == "done"


def test_write_start_cleanup_failure_still_releases_exact_owner(client, auth_headers, monkeypatch):
    import app.routers.writing_v3 as chapters_router

    book = client.post("/api/v1/books", headers=auth_headers, json={"title": "书"}).json()
    chapter = client.post(
        f"/api/v1/books/{book['id']}/chapters", headers=auth_headers, json={"user_prompt": "本章意图"}
    ).json()

    def fail_launch(_job, _session_factory, **_kwargs):
        raise RuntimeError("synthetic launch failure")

    def fail_recovery(*_args, **_kwargs):
        raise RuntimeError("synthetic recovery failure")

    monkeypatch.setattr(write_registry, "launch", fail_launch)
    monkeypatch.setattr(chapters_router, "fail_unlaunched_job", fail_recovery)
    with pytest.raises(RuntimeError, match="synthetic recovery failure"):
        _start_response(client, auth_headers, chapter, "write")

    assert write_registry.get_live(chapter["id"]) is None


def test_unconfigured_writer_surfaces_safe_task_failure(client, auth_headers, wait_for_terminal):
    book = client.post("/api/v1/books", headers=auth_headers, json={"title": "书"}).raise_for_status().json()
    chapter = client.post(f"/api/v1/books/{book['id']}/chapters", headers=auth_headers,
                          json={"user_prompt": "行动"}).raise_for_status().json()
    client.app.dependency_overrides.pop(get_writer_client)
    _start_response(client, auth_headers, chapter, "write").raise_for_status()
    failed = wait_for_terminal(client, chapter["id"], auth_headers)
    assert failed["error_code"] == "llm_profile_not_configured"
    assert failed["error_context"]["agent_role"] == "writer"
    assert failed["chapter"]["status"] == "draft"


def test_concurrent_chapter_creation_never_leaks_integrity_error(client, auth_headers):
    from concurrent.futures import ThreadPoolExecutor

    book = client.post("/api/v1/books", headers=auth_headers, json={"title": "书"}).json()

    def create(index: int):
        return client.post(
            f"/api/v1/books/{book['id']}/chapters",
            headers=auth_headers,
            json={"title": f"章节 {index}", "user_prompt": "行动"},
        )

    with ThreadPoolExecutor(max_workers=2) as executor:
        responses = list(executor.map(create, range(2)))
    assert all(response.status_code in {201, 409} for response in responses)
    for response in responses:
        if response.status_code == 409:
            assert response.json()["detail"]["code"] == "chapter_index_busy"
    chapters = client.get(f"/api/v1/books/{book['id']}/chapters", headers=auth_headers).json()
    indexes = [chapter["index"] for chapter in chapters]
    assert indexes == sorted(set(indexes))
