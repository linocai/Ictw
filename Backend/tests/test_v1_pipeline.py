from __future__ import annotations

import asyncio
import json

import httpx
import pytest

from app.llm.base import LLMError
from app.llm.openai_compatible import OpenAICompatibleClient, _extract_content, _http_error


def test_truncated_json_preserves_finish_reason_and_retry_classification(monkeypatch):
    client = OpenAICompatibleClient(
        base_url="https://example.invalid/v1", api_key="secret", model_name="model"
    )
    monkeypatch.setattr(
        client,
        "_post",
        lambda *_args, **_kwargs: {
            "choices": [{"finish_reason": "length", "message": {"content": '{"headline":"截断'}}],
            "usage": {"prompt_tokens": 10, "completion_tokens": 4096, "total_tokens": 4106},
        },
    )
    with pytest.raises(LLMError) as caught:
        client.complete_json(system="s", user="u", schema={"type": "object"})
    assert caught.value.code == "llm_output_truncated"
    assert caught.value.retryable is True
    assert caught.value.finish_reason == "length"
    assert client.last_finish_reason == "length"
    assert client.last_usage == {
        "prompt_tokens": 10,
        "completion_tokens": 4096,
        "total_tokens": 4106,
    }


def test_hard_request_timeout_has_truthful_error_code(monkeypatch):
    async def slow_post(self, *args, **kwargs):
        await asyncio.sleep(0.2)
        return httpx.Response(200, json={})

    monkeypatch.setattr(httpx.AsyncClient, "post", slow_post)
    client = OpenAICompatibleClient(
        base_url="https://example.invalid", api_key="test", model_name="model"
    )
    with pytest.raises(LLMError) as caught:
        client._post({}, timeout=0.01, hard_timeout=True)
    assert caught.value.code == "llm_timeout"


def test_thinking_request_snapshots_and_unknown_sends_nothing():
    deepseek = OpenAICompatibleClient(
        base_url="https://example.invalid/v1",
        api_key="secret",
        model_name="deepseek-v4-pro",
        thinking_enabled=True,
        reasoning_effort="high",
        capability_family="deepseek_v4",
    )
    payload = deepseek._payload(system="s", user="u", stream=False, temperature=0.7)
    assert payload["thinking"] == {"type": "enabled"}
    assert payload["reasoning_effort"] == "high"
    assert "temperature" not in payload
    assert "top_p" not in payload

    gemini = OpenAICompatibleClient(
        base_url="https://example.invalid/v1",
        api_key="secret",
        model_name="gemini-3.5-flash",
        thinking_enabled=True,
        reasoning_effort="minimal",
        capability_family="gemini_3_5_flash",
    )
    gemini_payload = gemini._payload(system="s", user="u", stream=False, temperature=0.7)
    assert gemini_payload["reasoning_effort"] == "minimal"
    assert "temperature" not in gemini_payload
    assert "top_p" not in gemini_payload

    unknown = OpenAICompatibleClient(
        base_url="https://example.invalid/v1",
        api_key="secret",
        model_name="custom",
        thinking_enabled=True,
        reasoning_effort="high",
        capability_family="unknown",
    )
    unknown_payload = unknown._payload(system="s", user="u", stream=False)
    assert "thinking" not in unknown_payload and "reasoning_effort" not in unknown_payload
    assert unknown_payload["top_p"] == 0.95


def test_gemini_200_block_and_empty_candidate_are_classified():
    with pytest.raises(LLMError) as blocked:
        _extract_content({"promptFeedback": {"blockReason": "PROHIBITED_CONTENT"}, "choices": []})
    assert blocked.value.code == "llm_content_blocked"
    assert blocked.value.block_reason == "PROHIBITED_CONTENT"

    with pytest.raises(LLMError) as empty:
        _extract_content({"choices": [], "candidates": []})
    assert empty.value.code == "llm_empty_candidate"

    with pytest.raises(LLMError) as truncated_empty:
        _extract_content({"choices": [{"finish_reason": "length", "message": {"content": ""}}]})
    assert truncated_empty.value.code == "llm_output_truncated"
    assert truncated_empty.value.retryable is True
    assert truncated_empty.value.finish_reason == "length"


def test_rate_limit_preserves_retry_after():
    error = _http_error(429, {"Retry-After": "17"})
    assert error.code == "llm_rate_limited"
    assert error.retryable is True
    assert error.status_code == 429
    assert error.retry_after == "17"


def test_provider_reason_classifications_are_normalized_without_exposing_body():
    error = _http_error(
        503,
        {},
        b'{"promptFeedback":{"blockReason":"PROHIBITED_CONTENT"},'
        b'"candidates":[{"finishReason":"SAFETY"}]}',
    )
    assert error.finish_reason == "safety"
    assert error.block_reason == "PROHIBITED_CONTENT"
    assert "PROHIBITED_CONTENT" not in str(error)


def test_upstream_reason_maps_machine_code_and_drops_echoes_and_message():
    body = json.dumps(
        {
            "error": {
                "message": "上游拒绝了请求：内容不符合规范",
                "code": "invalid_request_error",
                "type": "invalid_request_error_type",
                # Neither of these whitelist-adjacent keys may leak through.
                "metadata": {"prompt": "PROMPT_ECHO_MARKER 完整提示词回显内容"},
                "param": "temperature",
            },
            # A top-level echo of the request, as some providers return on 4xx.
            "messages": [{"role": "user", "content": "MESSAGES_ECHO_MARKER 完整用户消息回显内容"}],
        }
    ).encode("utf-8")
    error = _http_error(400, {}, body)
    assert error.code == "llm_upstream_rejected"
    assert error.upstream_reason is not None
    assert error.upstream_reason == "invalid_request"
    assert "上游拒绝了请求：内容不符合规范" not in error.upstream_reason
    assert "PROMPT_ECHO_MARKER" not in error.upstream_reason
    assert "MESSAGES_ECHO_MARKER" not in error.upstream_reason
    # "temperature" only appears as the whitelist-excluded `param` value here, so its
    # absence proves `param` itself was never read.
    assert "temperature" not in error.upstream_reason


def test_upstream_reason_rejects_unmapped_numeric_and_boolean_codes():
    integer_error = _http_error(
        400,
        {},
        json.dumps({"error": {"message": "rejected", "code": 40017, "secret": "DO_NOT_LEAK"}}).encode(),
    )
    assert integer_error.upstream_reason is None

    float_error = _http_error(400, {}, json.dumps({"error": {"code": 40017.5}}).encode())
    assert float_error.upstream_reason is None

    boolean_error = _http_error(400, {}, json.dumps({"error": {"code": True}}).encode())
    assert boolean_error.upstream_reason is None


def test_profile_test_connection_carries_upstream_reason(monkeypatch):
    class _FakeResponse:
        status_code = 401
        headers: dict[str, str] = {}
        content = json.dumps({"error": {"message": "Invalid API key", "type": "authentication_error"}}).encode("utf-8")

    monkeypatch.setattr("app.llm.openai_compatible.httpx.get", lambda *args, **kwargs: _FakeResponse())
    client = OpenAICompatibleClient(base_url="https://example.invalid/v1", api_key="k", model_name="m")
    with pytest.raises(LLMError) as exc_info:
        client.test_connection()
    error = exc_info.value
    assert str(error) == "LLM profile test failed: 401"
    assert error.upstream_reason is not None
    assert error.upstream_reason == "authentication"


def test_upstream_reason_never_keeps_provider_message_length():
    body = json.dumps(
        {
            "error": {
                "message": "上游拒绝：" + "字" * 250,
                "code": "invalid_request_error",
                "type": "invalid_request_error_type",
            }
        }
    ).encode("utf-8")
    error = _http_error(400, {}, body)
    assert error.upstream_reason is not None
    assert error.upstream_reason == "invalid_request"


def test_upstream_reason_absent_when_error_missing_or_not_object():
    assert _http_error(400, {}, json.dumps({}).encode("utf-8")).upstream_reason is None
    assert _http_error(400, {}, json.dumps({"error": "plain string"}).encode("utf-8")).upstream_reason is None
    assert _http_error(400, {}, None).upstream_reason is None
