from __future__ import annotations

import json
import logging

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
