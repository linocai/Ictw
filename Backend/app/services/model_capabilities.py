from __future__ import annotations

from dataclasses import asdict, dataclass

from app.models import AgentModelBinding, BookAgentModelBinding, LLMProfile


@dataclass(frozen=True)
class ModelCapabilities:
    family: str
    thinking_toggle_supported: bool
    thinking_can_disable: bool
    thinking_required: bool
    reasoning_effort_levels: tuple[str, ...]
    temperature_effective_when_thinking: bool

    def as_dict(self) -> dict[str, object]:
        result = asdict(self)
        result["reasoning_effort_levels"] = list(self.reasoning_effort_levels)
        return result


UNKNOWN_CAPABILITIES = ModelCapabilities(
    family="unknown",
    thinking_toggle_supported=False,
    thinking_can_disable=False,
    thinking_required=False,
    reasoning_effort_levels=(),
    temperature_effective_when_thinking=True,
)

DEEPSEEK_V4_CAPABILITIES = ModelCapabilities(
    family="deepseek_v4",
    thinking_toggle_supported=True,
    thinking_can_disable=True,
    thinking_required=False,
    reasoning_effort_levels=("high", "max"),
    temperature_effective_when_thinking=False,
)

GLM_5_CAPABILITIES = ModelCapabilities(
    family="glm_5",
    thinking_toggle_supported=True,
    thinking_can_disable=True,
    thinking_required=False,
    reasoning_effort_levels=("high", "max"),
    temperature_effective_when_thinking=True,
)

GEMINI_3_5_FLASH_CAPABILITIES = ModelCapabilities(
    family="gemini_3_5_flash",
    thinking_toggle_supported=False,
    thinking_can_disable=False,
    thinking_required=True,
    reasoning_effort_levels=("minimal", "low", "medium", "high"),
    temperature_effective_when_thinking=False,
)

BOUNDED_NON_THINKING_AGENT_ROLES = frozenset({"extractor", "inspiration_creator"})


def requires_bounded_non_thinking(agent_role: str) -> bool:
    return agent_role in BOUNDED_NON_THINKING_AGENT_ROLES


def supports_reader_thinking(capabilities: ModelCapabilities) -> bool:
    return capabilities.thinking_toggle_supported or capabilities.thinking_required


def reader_binding_preferences(
    thinking: bool | None,
    effort: str | None,
    temperature: float | None,
    capabilities: ModelCapabilities,
    *,
    selecting_profile: bool,
) -> tuple[str | None, float | None]:
    if thinking is False:
        raise ValueError("Reader 固定启用深度思考")
    if (selecting_profile or effort is not None or temperature is not None) and not supports_reader_thinking(capabilities):
        raise ValueError("Reader 需要绑定支持深度思考的模型")
    if effort is not None and effort not in capabilities.reasoning_effort_levels:
        raise ValueError("该思考强度不受当前模型支持")
    if temperature is not None and not 0.0 <= temperature <= 2.0:
        raise ValueError("temperature 需在 0.0～2.0 之间")
    if temperature is not None and not temperature_sendable(True, capabilities):
        raise ValueError("此模型在思考模式下不支持调整 temperature")
    return effort, temperature


def _normalized_model_name(model_name: str | None) -> str:
    return (model_name or "").strip().lower().replace("_", "-").replace(" ", "-")


def resolve_capabilities(model_name: str | None, base_url: str | None = None) -> ModelCapabilities:
    """Return only explicitly registered capabilities; unknown models stay inert."""
    model = _normalized_model_name(model_name)
    host_hint = (base_url or "").lower()
    # DeepSeek V4.1 Flash uses this unversioned official ID (2026-09-10).
    # Its thinking toggle uses the existing V4 wire protocol; retain the
    # caller's model ID instead of rewriting it to a legacy alias.
    if model == "deepseek-flash":
        return DEEPSEEK_V4_CAPABILITIES
    if "deepseek" in model and "v4" in model and ("pro" in model or "flash" in model):
        return DEEPSEEK_V4_CAPABILITIES
    if model in {"glm-5", "glm-5.0", "glm-5.1", "glm-5.2"}:
        return GLM_5_CAPABILITIES
    if "gemini" in model and ("3.5" in model or "3-5" in model) and "flash" in model:
        return GEMINI_3_5_FLASH_CAPABILITIES

    # Some compatible gateways expose a short model alias. A provider host hint is
    # accepted only when the version and variant remain explicit in the model name.
    if "deepseek" in host_hint and "v4" in model and ("pro" in model or "flash" in model):
        return DEEPSEEK_V4_CAPABILITIES
    if "google" in host_hint and ("3.5" in model or "3-5" in model) and "flash" in model:
        return GEMINI_3_5_FLASH_CAPABILITIES
    return UNKNOWN_CAPABILITIES


def sanitized_settings(
    thinking_enabled: bool | None,
    reasoning_effort: str | None,
    capabilities: ModelCapabilities,
) -> tuple[bool | None, str | None]:
    """Remove stale values after a profile/model change without inventing defaults."""
    if capabilities.family == "unknown":
        return None, None
    if capabilities.thinking_required:
        thinking_enabled = None
    elif not capabilities.thinking_toggle_supported:
        thinking_enabled = None
    if reasoning_effort not in capabilities.reasoning_effort_levels:
        reasoning_effort = None
    if capabilities.thinking_toggle_supported and thinking_enabled is not True:
        reasoning_effort = None
    return thinking_enabled, reasoning_effort


def effective_binding_settings(
    binding: AgentModelBinding | BookAgentModelBinding,
    profile: LLMProfile | None,
) -> tuple[bool | None, str | None]:
    if profile is None:
        return None, None
    capabilities = resolve_capabilities(profile.model_name, profile.base_url)
    if binding.agent_role == "reader":
        if not supports_reader_thinking(capabilities):
            return None, None
        levels = capabilities.reasoning_effort_levels
        effort = binding.reasoning_effort
        if effort not in levels:
            effort = levels[-1] if levels else None
        return True, effort
    thinking, effort = sanitized_settings(binding.thinking_enabled, binding.reasoning_effort, capabilities)
    if capabilities.thinking_required:
        thinking = True
    elif capabilities.thinking_toggle_supported and thinking is None:
        # DeepSeek V4 and GLM 5.x both default to thinking enabled upstream.
        # Treat an unset legacy binding as effectively enabled so the UI never
        # displays a false "off" state while the request silently inherits the
        # provider default. The effective value is also sent explicitly.
        thinking = True
    return thinking, effort


def temperature_sendable(thinking_enabled: bool | None, capabilities: ModelCapabilities) -> bool:
    """Whether a request in this state would actually carry a temperature value.

    Mirrors OpenAICompatibleClient._payload: gemini always drops temperature,
    deepseek drops it only while thinking is explicitly enabled, and every other
    family (including unknown) passes it through.
    """
    if capabilities.family == "gemini_3_5_flash":
        return False
    if capabilities.family == "deepseek_v4" and thinking_enabled is True:
        return False
    return True


def sanitized_temperature(
    temperature: float | None,
    thinking_enabled: bool | None,
    capabilities: ModelCapabilities,
) -> float | None:
    if temperature is None:
        return None
    return temperature if temperature_sendable(thinking_enabled, capabilities) else None
