"""Public chapter-task failures retain safe request references."""

from fastapi.testclient import TestClient

from app.services.write_jobs import write_registry
from test_v30_flow import _start_response


def test_sop_http_failure_provides_real_request_id_and_conservative_state(client, auth_headers) -> None:
    book = client.post("/api/v1/books", headers=auth_headers, json={"title": "合成书"}).json()
    chapter = client.post(f"/api/v1/books/{book['id']}/chapters", headers=auth_headers, json={}).json()
    response = _start_response(client, auth_headers, chapter, "check/start")
    assert response.status_code == 409
    context = response.json()["detail"]["error_context"]
    assert context["request_id"] == response.headers["X-Request-ID"]
    assert len(context["request_id"]) == 36
    assert context["failure_stage"] == "checking"
    assert context["manuscript_state"] == "unknown"


def test_unexpected_start_failure_returns_safe_request_reference(
    client, auth_headers, monkeypatch,
) -> None:
    book = client.post("/api/v1/books", headers=auth_headers, json={"title": "合成书"}).json()
    chapter = client.post(f"/api/v1/books/{book['id']}/chapters", headers=auth_headers, json={}).json()

    def fail_launch(_job, _factory, **_kwargs):
        raise RuntimeError("TEST_SECRET_BEARER_APIKEY 原始异常")

    monkeypatch.setattr(write_registry, "launch", fail_launch)
    with TestClient(client.app, raise_server_exceptions=False) as safe_client:
        response = _start_response(safe_client, auth_headers, chapter, "write")
    assert response.status_code == 500
    detail = response.json()["detail"]
    assert detail["code"] == "request_failed"
    assert detail["error_context"]["request_id"] == response.headers["X-Request-ID"]
    assert detail["error_context"]["failure_stage"] == "preflight"
    assert detail["error_context"]["manuscript_state"] == "unknown"
    assert "TEST_SECRET_BEARER_APIKEY" not in response.text
