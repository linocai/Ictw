from __future__ import annotations

import json
import logging
from concurrent.futures import ThreadPoolExecutor
from threading import Barrier

import httpx
import pytest

from app import db as db_module
from app.agents.reader import READER_PROTOCOL, READER_TIMEOUT_SECONDS, ReaderAgent
from app.llm.base import LLMError
from app.llm.factory import LLMConfigurationError, get_reader_client, reader_model_identity
from app.llm.openai_compatible import OpenAICompatibleClient
from app.services.audit import record_llm_call
from app.services.personas import get_persona, seed_defaults


def profile(client, headers, model):
    response = client.post("/api/v1/llm_profiles", headers=headers, json={
        "name": model, "base_url": "https://provider.example.invalid/v1",
        "api_key": "synthetic-token", "model_name": model,
    })
    return response.raise_for_status().json()["id"]


def test_reader_binding_precedence_and_writer_preservation(client, auth_headers):
    deepseek = profile(client, auth_headers, "deepseek-v4-pro")
    glm = profile(client, auth_headers, "glm-5.2")
    gemini = profile(client, auth_headers, "gemini-3.5-flash")
    root = "/api/v1/agent-model-bindings"
    book = client.post("/api/v1/books", headers=auth_headers, json={"title": "合成小说"}).json()
    chapter = client.post(f"/api/v1/books/{book['id']}/chapters", headers=auth_headers,
                          json={"title": "合成章节"}).json()
    book_root = f"/api/v1/books/{book['id']}/agent-model-bindings"

    with db_module.SessionLocal() as db:
        with pytest.raises(LLMConfigurationError, match="llm_profile_not_configured"):
            get_reader_client(chapter["id"], db)

    writer = client.patch(f"{root}/writer", headers=auth_headers, json={
        "llm_profile_id": deepseek, "thinking_enabled": False, "temperature": 0.4,
    }).raise_for_status().json()
    writer_persona = client.patch("/api/v1/agent-personas/writer", headers=auth_headers,
                                  json={"editable_persona": "保留作者自订风格"}).raise_for_status().json()
    inherited = client.get(f"{root}/reader", headers=auth_headers).raise_for_status().json()
    assert inherited["llm_profile_id"] is None and inherited["effective_llm_profile_id"] == deepseek
    assert inherited["effective_thinking_enabled"] is True and inherited["effective_reasoning_effort"] == "max"
    assert inherited["effective_temperature"] is None and inherited["temperature_adjustable"] is False

    client.put(f"{book_root}/writer", headers=auth_headers,
               json={"llm_profile_id": glm, "thinking_enabled": True, "temperature": 0.8}).raise_for_status()
    inherited = client.get(f"{book_root}/reader", headers=auth_headers).raise_for_status().json()
    assert inherited["source"] == "default"
    assert inherited["effective_binding"]["llm_profile_id"] == glm
    assert inherited["effective_binding"]["effective_temperature"] is None

    global_reader = client.patch(f"{root}/reader", headers=auth_headers,
                                 json={"llm_profile_id": gemini}).raise_for_status().json()
    assert global_reader["effective_reasoning_effort"] == "high"
    inherited = client.get(f"{book_root}/reader", headers=auth_headers).raise_for_status().json()
    assert inherited["source"] == "global" and inherited["effective_binding"]["llm_profile_id"] == gemini

    book_reader = client.put(f"{book_root}/reader", headers=auth_headers, json={
        "llm_profile_id": deepseek, "reasoning_effort": "high",
    }).raise_for_status().json()
    assert book_reader["source"] == "book"
    assert book_reader["effective_binding"]["effective_reasoning_effort"] == "high"
    with db_module.SessionLocal() as db:
        seed_defaults(db)
        llm = get_reader_client(chapter["id"], db)
        wire = llm._payload(system="合成指令", user="合成原文", stream=False)
        assert wire["thinking"] == {"type": "enabled"}
        assert wire["reasoning_effort"] == "high" and "top_p" not in wire
        identity = reader_model_identity(db, book_id=book["id"])
        assert identity["profile_id"] == deepseek and identity["reasoning_effort"] == "high"
        assert "synthetic-token" not in repr(identity) and "provider.example.invalid" not in repr(identity)

    client.delete(f"{book_root}/reader", headers=auth_headers).raise_for_status()
    with db_module.SessionLocal() as db:
        assert get_reader_client(chapter["id"], db).model_name == "gemini-3.5-flash"
    client.patch(f"/api/v1/llm_profiles/{gemini}", headers=auth_headers,
                 json={"model_name": "synthetic-unknown"}).raise_for_status()
    unusable = client.get(f"{root}/reader", headers=auth_headers).raise_for_status().json()
    assert unusable["llm_profile_id"] == gemini and unusable["effective_llm_profile_id"] is None
    assert unusable["effective_thinking_enabled"] is None
    with db_module.SessionLocal() as db:
        with pytest.raises(LLMConfigurationError, match="reader_thinking_not_supported"):
            get_reader_client(chapter["id"], db)
    client.patch(f"{root}/reader", headers=auth_headers, json={"llm_profile_id": None}).raise_for_status()
    with db_module.SessionLocal() as db:
        assert get_reader_client(chapter["id"], db).model_name == "glm-5.2"
    assert client.get(f"{root}/writer", headers=auth_headers).json() == writer
    assert client.get("/api/v1/agent-personas/writer", headers=auth_headers).json() == writer_persona


def test_reader_configuration_refuses_unknown_models_and_thinking_off(client, auth_headers):
    custom = profile(client, auth_headers, "synthetic-unknown")
    glm = profile(client, auth_headers, "glm-5")
    root = "/api/v1/agent-model-bindings"
    book = client.post("/api/v1/books", headers=auth_headers, json={"title": "合成小说"}).json()
    chapter = client.post(f"/api/v1/books/{book['id']}/chapters", headers=auth_headers,
                          json={"title": "合成章节"}).json()
    book_reader = f"/api/v1/books/{book['id']}/agent-model-bindings/reader"
    client.patch(f"{root}/writer", headers=auth_headers, json={"llm_profile_id": custom}).raise_for_status()

    assert client.patch(f"{root}/reader", headers=auth_headers, json={"llm_profile_id": custom}).status_code == 422
    assert client.put(book_reader, headers=auth_headers, json={"llm_profile_id": custom}).status_code == 422
    assert client.patch(f"{root}/reader", headers=auth_headers, json={"thinking_enabled": False}).status_code == 422
    assert client.put(book_reader, headers=auth_headers, json={
        "llm_profile_id": glm, "thinking_enabled": False,
    }).status_code == 422
    assert client.get(book_reader, headers=auth_headers).json()["effective_binding"]["llm_profile_id"] is None
    with db_module.SessionLocal() as db:
        with pytest.raises(LLMConfigurationError, match="reader_thinking_not_supported"):
            get_reader_client(chapter["id"], db)

    global_path = "/api/v1/agent-personas/reader"
    book_path = f"/api/v1/books/{book['id']}/agent-personas/reader"
    client.patch(global_path, headers=auth_headers, json={"editable_persona": "全局合成 Reader"}).raise_for_status()
    client.put(book_path, headers=auth_headers, json={"editable_persona": "单书合成 Reader"}).raise_for_status()
    assert client.get(book_path, headers=auth_headers).json()["program_protocol"] == READER_PROTOCOL
    with db_module.SessionLocal() as db:
        assert get_persona(db, "reader", book_id=book["id"]) == "单书合成 Reader"
    client.delete(book_path, headers=auth_headers).raise_for_status()
    assert client.get(book_path, headers=auth_headers).json()["effective_persona"] == "全局合成 Reader"


@pytest.mark.parametrize("status, provider_code", [
    (413, None), (400, "context_length_exceeded"), (400, "prompt_too_long"), (200, "input_too_long"),
])
def test_reader_capacity_failure_is_safe_and_not_retryable(monkeypatch, status, provider_code):
    async def post(self, *args, **kwargs):
        return httpx.Response(status, json={
            "error": (
                {"code": "invalid_request_error", "type": provider_code, "message": "合成上游秘文"}
                if status == 200 else {"code": provider_code, "message": "合成上游秘文"}
            ),
            "choices": [{"finishReason": "MAX_TOKENS"}],
            "promptFeedback": {"blockReason": "SAFETY"},
        })

    monkeypatch.setattr(httpx.AsyncClient, "post", post)
    llm = OpenAICompatibleClient(base_url="https://example.invalid", api_key="fake", model_name="fake")
    with pytest.raises(LLMError) as raised:
        ReaderAgent(llm, "合成人格").read("合成前文")
    error = raised.value
    assert error.code == "llm_context_length_exceeded" and error.retryable is False
    assert error.finish_reason == "length" and error.block_reason == "SAFETY"
    assert "秘文" not in str(error) + json.dumps(error.safe_details(), ensure_ascii=False)


@pytest.mark.parametrize("usage", [
    {"usage": {"prompt_tokens": 200, "prompt_cache_hit_tokens": 170, "prompt_cache_miss_tokens": 30}},
    {"usage": {"prompt_tokens": 200, "prompt_tokens_details": {"cached_tokens": 170}}},
    {"usageMetadata": {"promptTokenCount": 200, "cachedContentTokenCount": 170}},
])
def test_reader_long_request_and_count_only_cache_audit(client, monkeypatch, caplog, usage):
    calls = []
    llm = OpenAICompatibleClient(base_url="https://example.invalid", api_key="synthetic-token", model_name="fake")

    def post(payload, **kwargs):
        calls.append(kwargs)
        return {"choices": [{"finish_reason": "stop", "message": {"content": "合成资料"}}], **usage}

    monkeypatch.setattr(llm, "_post", post)
    assert ReaderAgent(llm, "合成人格").read("合成原文") == "合成资料"
    assert calls == [{"timeout": READER_TIMEOUT_SECONDS, "hard_timeout": True}]
    assert llm.last_usage["cache_read_tokens"] == 170 and llm.last_usage["cache_miss_tokens"] == 30
    # In-process Alembic upgrades run fileConfig, disabling existing app loggers.
    # Production Uvicorn starts separately. Restore this logger just for this test.
    cache_logger = logging.getLogger("uvicorn.error.ictw.llm_cache")
    monkeypatch.setattr(cache_logger, "disabled", False)
    with caplog.at_level(logging.INFO, logger=cache_logger.name):
        record_llm_call(db_module.SessionLocal, agent_role="reader", client=llm, duration_ms=1)
    assert "role=reader prompt_tokens=200 cache_read_tokens=170 cache_miss_tokens=30" in caplog.text
    assert all(value not in caplog.text for value in ("合成原文", "合成人格", "合成资料", "synthetic-token"))


def test_checker_stock_persona_and_author_overrides(client, auth_headers):
    from app.agents.checker import CHECKER_V3_PROTOCOL
    from app.services.personas import DEFAULT_PERSONAS, _PREVIOUS_CHECKER_PROMPTS
    from app.models import AgentPersona

    book = client.post("/api/v1/books", headers=auth_headers, json={"title": "合成小说"}).json()
    path = "/api/v1/agent-personas/checker"
    override = f"/api/v1/books/{book['id']}/agent-personas/checker"
    old = sorted(_PREVIOUS_CHECKER_PROMPTS)[0]
    new = DEFAULT_PERSONAS["checker"]
    with db_module.SessionLocal() as db:
        seed_defaults(db)
        db.get(AgentPersona, "checker").system_prompt = old
        db.commit()
    global_info = client.get(path, headers=auth_headers).raise_for_status().json()
    assert global_info["editable_persona"] == new
    assert global_info["program_protocol"] == CHECKER_V3_PROTOCOL
    custom = old + "请保留作者备注。"
    info = client.put(override, headers=auth_headers, json={"editable_persona": custom}).raise_for_status().json()
    assert info["global_persona"] == new
    assert info["effective_persona"] == info["book_persona"] == custom
    with db_module.SessionLocal() as db:
        assert db.get(AgentPersona, "checker").system_prompt == old
        assert get_persona(db, "checker") == new
        assert get_persona(db, "checker", book_id=book["id"]) == custom


def test_global_combined_settings_checks_both_revisions_before_updating(client, auth_headers):
    root = "/api/v1"
    persona_path = f"{root}/agent-personas/writer"
    binding_path = f"{root}/agent-model-bindings/writer"
    settings_path = f"{root}/agent-settings/writer"
    model_id = profile(client, auth_headers, "glm-5.2")
    persona = client.get(persona_path, headers=auth_headers).raise_for_status().json()
    binding = client.get(binding_path, headers=auth_headers).raise_for_status().json()
    updates = {
        "persona_revision": persona["content_revision"],
        "binding_revision": binding["content_revision"],
        "editable_persona": "新作者人格",
        "binding": {"llm_profile_id": model_id, "thinking_enabled": True, "reasoning_effort": "max"},
    }

    invalid = client.put(settings_path, headers=auth_headers, json={
        **updates, "binding": {**updates["binding"], "reasoning_effort": "low"},
    })
    assert invalid.status_code == 422
    assert client.get(persona_path, headers=auth_headers).json() == persona
    assert client.get(binding_path, headers=auth_headers).json() == binding

    legacy_edit = client.patch(binding_path, headers=auth_headers, json={
        "llm_profile_id": model_id, "thinking_enabled": False,
    }).raise_for_status().json()
    mismatch = client.put(settings_path, headers=auth_headers, json=updates)
    assert mismatch.status_code == 409
    assert mismatch.json()["detail"]["details"]["resource_type"] == "agent_model_binding"
    assert client.get(persona_path, headers=auth_headers).json() == persona
    assert client.get(binding_path, headers=auth_headers).json() == legacy_edit

    saved = client.put(settings_path, headers=auth_headers, json={
        **updates, "binding_revision": legacy_edit["content_revision"],
    }).raise_for_status().json()
    assert saved["persona"] == client.get(persona_path, headers=auth_headers).json()
    assert saved["binding"] == client.get(binding_path, headers=auth_headers).json()
    assert saved["persona"]["editable_persona"] == updates["editable_persona"]
    assert saved["binding"]["effective_reasoning_effort"] == "max"
    assert client.put(settings_path, headers=auth_headers, json={
        **updates, "binding_revision": saved["binding"]["content_revision"],
        "binding": {"llm_profile_id": None},
    }).status_code == 409
    assert client.get(binding_path, headers=auth_headers).json() == saved["binding"]

    for omitted in updates:
        assert client.put(settings_path, headers=auth_headers, json={
            key: value for key, value in updates.items() if key != omitted
        }).status_code == 422


def test_book_combined_settings_preserves_independent_inheritance_and_tombstones(client, auth_headers):
    root = "/api/v1"
    book = client.post(f"{root}/books", headers=auth_headers, json={"title": "合成书"}).raise_for_status().json()
    book_root = f"{root}/books/{book['id']}"
    settings_path = f"{book_root}/agent-settings/writer"
    persona_path = f"{book_root}/agent-personas/writer"
    binding_path = f"{book_root}/agent-model-bindings/writer"
    model_id = profile(client, auth_headers, "glm-5")
    initial = {
        "persona_revision": 0, "binding_revision": 0, "editable_persona": "单书合成人格", "binding": None,
    }
    assert client.get(persona_path, headers=auth_headers).json()["content_revision"] is None
    assert client.get(binding_path, headers=auth_headers).json()["content_revision"] is None

    persona_only = client.put(settings_path, headers=auth_headers, json=initial).raise_for_status().json()
    assert persona_only["persona"]["source"] == "book"
    assert persona_only["binding"]["book_binding"] is None
    assert persona_only["binding"]["content_revision"] == 0
    first_revision = persona_only["persona"]["content_revision"]

    binding_only = client.put(settings_path, headers=auth_headers, json={
        **initial, "persona_revision": first_revision, "editable_persona": None,
        "binding": {"llm_profile_id": model_id, "thinking_enabled": False},
    }).raise_for_status().json()
    inherited_revision = binding_only["persona"]["content_revision"]
    binding_revision = binding_only["binding"]["content_revision"]
    assert inherited_revision > first_revision
    assert binding_only["persona"]["source"] == "global"
    assert binding_only["binding"]["source"] == "book"

    invalid = client.put(settings_path, headers=auth_headers, json={
        **initial, "persona_revision": inherited_revision, "binding_revision": binding_revision,
        "binding": {"llm_profile_id": None},
    })
    assert invalid.status_code == 422
    assert client.get(persona_path, headers=auth_headers).json() == binding_only["persona"]
    assert client.get(binding_path, headers=auth_headers).json() == binding_only["binding"]
    for stale_revision in (0, first_revision):
        conflict = client.put(settings_path, headers=auth_headers, json={
            **initial, "persona_revision": stale_revision, "binding_revision": binding_revision,
        })
        assert conflict.status_code == 409
        assert client.get(binding_path, headers=auth_headers).json() == binding_only["binding"]

    client.delete(binding_path, headers=auth_headers).raise_for_status()
    deleted_binding_revision = client.get(binding_path, headers=auth_headers).json()["content_revision"]
    assert deleted_binding_revision > binding_revision
    both_inherited = client.put(settings_path, headers=auth_headers, json={
        **initial, "persona_revision": inherited_revision,
        "binding_revision": deleted_binding_revision, "editable_persona": None,
    }).raise_for_status().json()
    assert both_inherited["persona"]["book_persona"] is None
    assert both_inherited["binding"]["book_binding"] is None


def test_simultaneous_book_combined_creates_commit_only_the_winning_pair(client, auth_headers):
    root = "/api/v1"
    book = client.post(f"{root}/books", headers=auth_headers, json={"title": "合成书"}).raise_for_status().json()
    book_path = f"{root}/books/{book['id']}"
    first_model = profile(client, auth_headers, "glm-5")
    second_model = profile(client, auth_headers, "glm-5.2")
    submitted = {"合成人格甲": first_model, "合成人格乙": second_model}
    start = Barrier(2)

    def submit(persona, model_id):
        start.wait(timeout=5)
        return client.put(f"{book_path}/agent-settings/writer", headers=auth_headers, json={
            "persona_revision": 0, "binding_revision": 0, "editable_persona": persona,
            "binding": {"llm_profile_id": model_id},
        })

    with ThreadPoolExecutor(max_workers=2) as pool:
        futures = [pool.submit(submit, persona, model_id) for persona, model_id in submitted.items()]
        assert sorted(future.result(timeout=10).status_code for future in futures) == [200, 409]
    persona = client.get(f"{book_path}/agent-personas/writer", headers=auth_headers).raise_for_status().json()
    binding = client.get(f"{book_path}/agent-model-bindings/writer", headers=auth_headers).raise_for_status().json()
    assert binding["book_binding"]["llm_profile_id"] == submitted[persona["book_persona"]]


def test_book_reader_can_follow_effective_writer_independently_of_global_reader(client, auth_headers):
    root = "/api/v1"
    book = client.post(f"{root}/books", headers=auth_headers, json={"title": "合成小说"}).raise_for_status().json()
    book_root = f"{root}/books/{book['id']}"
    chapter = client.post(f"{book_root}/chapters", headers=auth_headers, json={"title": "合成章节"}).raise_for_status().json()
    path = f"{book_root}/agent-settings/reader"
    selection = {
        "persona_revision": 0, "binding_revision": 0, "editable_persona": None,
        "binding": {"llm_profile_id": None, "thinking_enabled": True},
    }
    follow = client.put(path, headers=auth_headers, json=selection).raise_for_status().json()
    assert follow["binding"]["source"] == "book"
    assert follow["binding"]["book_binding"]["llm_profile_id"] is None
    assert follow["binding"]["effective_binding"]["llm_profile_id"] is None

    global_id = profile(client, auth_headers, "gemini-3.5-flash")
    writer_id = profile(client, auth_headers, "glm-5.2")
    client.patch(f"{root}/agent-model-bindings/reader", headers=auth_headers, json={
        "llm_profile_id": global_id,
    }).raise_for_status()
    client.put(f"{book_root}/agent-model-bindings/writer", headers=auth_headers, json={
        "llm_profile_id": writer_id, "thinking_enabled": False,
    }).raise_for_status()
    explicit_follow = client.get(f"{book_root}/agent-model-bindings/reader", headers=auth_headers).raise_for_status().json()
    assert explicit_follow["source"] == "book"
    assert explicit_follow["effective_binding"]["llm_profile_id"] == writer_id
    assert explicit_follow["effective_binding"]["effective_thinking_enabled"] is True
    assert explicit_follow["effective_binding"]["effective_reasoning_effort"] == "max"

    with db_module.SessionLocal() as db:
        assert get_reader_client(chapter["id"], db).model_name == "glm-5.2"
    inherited = client.put(path, headers=auth_headers, json={
        **selection, "binding_revision": explicit_follow["content_revision"], "binding": None,
    }).raise_for_status().json()
    assert inherited["binding"]["source"] == "global"
    assert inherited["binding"]["effective_binding"]["llm_profile_id"] == global_id

    explicit_profile = client.put(path, headers=auth_headers, json={
        **selection, "binding_revision": inherited["binding"]["content_revision"],
        "binding": {"llm_profile_id": writer_id},
    }).raise_for_status().json()
    client.delete(f"{root}/llm_profiles/{writer_id}", headers=auth_headers).raise_for_status()
    after_delete = client.get(f"{book_root}/agent-model-bindings/reader", headers=auth_headers).raise_for_status().json()
    assert after_delete["source"] == "global"
    assert after_delete["book_binding"] is None
    assert after_delete["content_revision"] > explicit_profile["binding"]["content_revision"]
    assert after_delete["effective_binding"]["llm_profile_id"] == global_id


def test_only_four_roles_are_available_in_combined_and_compatible_settings(client, auth_headers):
    active = {"reader", "writer", "checker", "inspiration_creator"}
    for resource in ("agent-personas", "agent-model-bindings"):
        payload = client.get(f"/api/v1/{resource}", headers=auth_headers).raise_for_status().json()
        assert {row["agent_role"] for row in payload} == active
    for role in ("extractor", "memory_selector"):
        assert client.put(f"/api/v1/agent-settings/{role}", headers=auth_headers, json={
            "persona_revision": 0, "binding_revision": 0,
            "editable_persona": "合成人格", "binding": {"llm_profile_id": None},
        }).status_code == 404


def _build81_book_override_headers(headers, revision):
    # Build81 sends zero only when its decoded contentRevision is nil.
    if revision is None or revision > 0:
        return {**headers, "If-Match": f'"{revision or 0}"'}
    return headers


@pytest.fixture(params=[("agent-personas", "writer"), ("agent-model-bindings", "checker")])
def book_override(client, auth_headers, request):
    resource, role = request.param
    book = client.post("/api/v1/books", headers=auth_headers, json={"title": "合成作品"}).raise_for_status().json()
    collection = f"/api/v1/books/{book['id']}/{resource}"
    if resource == "agent-personas":
        first, second = ({"editable_persona": text} for text in ("甲的人格", "乙的人格"))
    else:
        first, second = (
            {"llm_profile_id": profile(client, auth_headers, name), "thinking_enabled": False}
            for name in ("glm-5", "glm-5.2")
        )

    def read_from_list():
        rows = client.get(collection, headers=auth_headers).raise_for_status().json()
        return next(row for row in rows if row["agent_role"] == role)

    return f"{collection}/{role}", read_from_list, first, second


def test_build81_book_override_concurrent_first_create_conflicts(client, auth_headers, book_override):
    path, read_from_list, first, second = book_override
    first_baseline = read_from_list()
    second_baseline = client.get(path, headers=auth_headers).raise_for_status().json()
    first_headers = _build81_book_override_headers(auth_headers, first_baseline["content_revision"])
    second_headers = _build81_book_override_headers(auth_headers, second_baseline["content_revision"])
    winner = client.put(path, headers=first_headers, json=first).raise_for_status().json()
    stale = client.put(path, headers=second_headers, json=second)
    assert stale.status_code == 409
    assert stale.json()["detail"]["details"]["submitted_revision"] == 0
    assert first_baseline["content_revision"] is None
    assert second_baseline["content_revision"] is None
    assert read_from_list() == winner


def test_build81_book_override_recreates_at_exact_deleted_revision(client, auth_headers, book_override):
    path, read_from_list, first, second = book_override
    create_headers = _build81_book_override_headers(auth_headers, None)
    initial = client.put(path, headers=create_headers, json=first).raise_for_status().json()
    initial_revision = initial["content_revision"]
    initial_headers = _build81_book_override_headers(auth_headers, initial_revision)
    assert client.delete(path, headers=initial_headers).status_code == 204
    deleted = read_from_list()
    deleted_revision = deleted["content_revision"]
    assert deleted == client.get(path, headers=auth_headers).raise_for_status().json()
    assert deleted_revision > initial_revision

    for stale_headers in (create_headers, initial_headers):
        stale = client.put(path, headers=stale_headers, json=first)
        assert stale.status_code == 409
        assert stale.json()["detail"]["details"]["current_revision"] == deleted_revision
        assert read_from_list() == deleted

    latest_headers = _build81_book_override_headers(auth_headers, deleted_revision)
    restored = client.put(path, headers=latest_headers, json=second).raise_for_status().json()
    assert restored["content_revision"] > deleted_revision
    assert client.put(path, headers=latest_headers, json=first).status_code == 409
    assert read_from_list() == restored
