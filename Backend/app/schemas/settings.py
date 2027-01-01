from __future__ import annotations

from datetime import datetime
from typing import Literal
from urllib.parse import urlparse

from pydantic import BaseModel, ConfigDict, Field, computed_field, field_validator, model_validator

from app.schemas.common import ORMModel
from app.persona_contract import EDITABLE_PERSONA_MAX_LENGTH


class AgentPersonaRead(ORMModel):
    agent_role: str
    # system_prompt remains for pre-v1.6 clients.  It is the same editable
    # text as editable_persona, never the program-owned protocol.
    system_prompt: str
    editable_persona: str
    default_persona: str
    program_protocol: str
    updated_at: datetime | None
    content_revision: int = 1


class AgentPersonaPatch(BaseModel):
    model_config = ConfigDict(extra="forbid")

    editable_persona: str | None = Field(default=None, max_length=EDITABLE_PERSONA_MAX_LENGTH)
    # Compatibility input for older clients.  It changes only editable text.
    system_prompt: str | None = Field(default=None, max_length=EDITABLE_PERSONA_MAX_LENGTH)

    @model_validator(mode="after")
    def exactly_one_editable_value(self) -> "AgentPersonaPatch":
        supplied = [value for value in (self.editable_persona, self.system_prompt) if value is not None]
        if len(supplied) != 1:
            raise ValueError("provide exactly one editable persona value")
        if not self.value.strip():
            raise ValueError("editable persona must not be blank")
        return self

    @property
    def value(self) -> str:
        return self.editable_persona if self.editable_persona is not None else self.system_prompt or ""


class BookAgentPersonaPut(BaseModel):
    """A complete book-local replacement, with the old input alias retained."""

    model_config = ConfigDict(extra="forbid")

    editable_persona: str | None = Field(default=None, max_length=EDITABLE_PERSONA_MAX_LENGTH)
    system_prompt: str | None = Field(default=None, max_length=EDITABLE_PERSONA_MAX_LENGTH)

    @model_validator(mode="after")
    def exactly_one_editable_value(self) -> "BookAgentPersonaPut":
        supplied = [value for value in (self.editable_persona, self.system_prompt) if value is not None]
        if len(supplied) != 1:
            raise ValueError("provide exactly one editable persona value")
        if not self.value.strip():
            raise ValueError("editable persona must not be blank")
        return self

    @property
    def value(self) -> str:
        return self.editable_persona if self.editable_persona is not None else self.system_prompt or ""


class BookAgentPersonaRead(BaseModel):
    agent_role: str
    # "book" means this book owns an override. "global" and "default"
    # distinguish a saved global value from the built-in fallback.
    source: Literal["book", "global", "default"]
    book_persona: str | None
    global_persona: str
    default_persona: str
    effective_persona: str
    program_protocol: str
    updated_at: datetime | None
    content_revision: int | None = None


def validate_base_url(value: str) -> str:
    """Accept only an http(s) endpoint with a host.

    The stored API key is sent to whatever this points at, so a value that is
    empty, uses another scheme, or has no host must never reach the client.
    """
    candidate = value.strip()
    if not candidate:
        raise ValueError("base_url must not be empty")
    parsed = urlparse(candidate)
    if parsed.scheme not in {"http", "https"}:
        raise ValueError("base_url must use http or https")
    if not parsed.hostname:
        raise ValueError("base_url must include a host")
    return candidate


class LLMProfileCreate(BaseModel):
    name: str = Field(min_length=1, max_length=200)
    provider: str = "openai-compatible"
    base_url: str = Field(min_length=1, max_length=2000)
    api_key: str = Field(min_length=1, max_length=4000)
    model_name: str = Field(min_length=1, max_length=200)

    _check_base_url = field_validator("base_url")(validate_base_url)


class LLMProfilePatch(BaseModel):
    name: str | None = Field(default=None, min_length=1, max_length=200)
    provider: str | None = Field(default=None, min_length=1, max_length=100)
    base_url: str | None = Field(default=None, min_length=1, max_length=2000)
    api_key: str | None = Field(default=None, min_length=1, max_length=4000)
    model_name: str | None = Field(default=None, min_length=1, max_length=200)

    @field_validator("base_url")
    @classmethod
    def _check_base_url(cls, value: str | None) -> str | None:
        return None if value is None else validate_base_url(value)


class LLMProfileRead(ORMModel):
    id: str
    name: str
    provider: str
    base_url: str
    model_name: str
    created_at: datetime
    updated_at: datetime
    content_revision: int = 1

    @computed_field
    @property
    def capabilities(self) -> "ModelCapabilitiesRead":
        # Expose capabilities before binding, using the same runtime authority.
        from app.services.model_capabilities import resolve_capabilities
        return ModelCapabilitiesRead(**resolve_capabilities(self.model_name, self.base_url).as_dict())


class AgentModelBindingRead(ORMModel):
    agent_role: str
    llm_profile_id: str | None
    effective_llm_profile_id: str | None = None
    thinking_enabled: bool | None
    reasoning_effort: str | None
    temperature: float | None
    effective_thinking_enabled: bool | None
    effective_reasoning_effort: str | None
    effective_temperature: float | None
    temperature_adjustable: bool
    capabilities: "ModelCapabilitiesRead"
    updated_at: datetime
    content_revision: int = 1


class AgentModelBindingPatch(BaseModel):
    llm_profile_id: str | None = None
    thinking_enabled: bool | None = None
    reasoning_effort: str | None = None
    temperature: float | None = None


class BookAgentModelBindingPut(BaseModel):
    """A complete binding override. Omitting a field would be ambiguous."""

    llm_profile_id: str
    thinking_enabled: bool | None = None
    reasoning_effort: str | None = None
    temperature: float | None = None


class AgentModelBindingValueRead(BaseModel):
    llm_profile_id: str | None
    thinking_enabled: bool | None
    reasoning_effort: str | None
    temperature: float | None
    effective_thinking_enabled: bool | None
    effective_reasoning_effort: str | None
    effective_temperature: float | None
    content_revision: int | None = None


class BookAgentModelBindingRead(BaseModel):
    agent_role: str
    source: Literal["book", "global", "default"]
    book_binding: AgentModelBindingValueRead | None
    global_binding: AgentModelBindingValueRead
    effective_binding: AgentModelBindingValueRead
    capabilities: "ModelCapabilitiesRead"
    content_revision: int | None = None


class ModelCapabilitiesRead(BaseModel):
    family: str
    thinking_toggle_supported: bool
    thinking_can_disable: bool
    thinking_required: bool
    reasoning_effort_levels: list[str]
    temperature_effective_when_thinking: bool


class AgentSettingsBindingPut(BaseModel):
    model_config = ConfigDict(extra="forbid")

    llm_profile_id: str | None
    thinking_enabled: bool | None = None
    reasoning_effort: str | None = None
    temperature: float | None = None


class BookAgentSettingsPut(BaseModel):
    model_config = ConfigDict(extra="forbid")

    persona_revision: int = Field(ge=0, strict=True)
    binding_revision: int = Field(ge=0, strict=True)
    editable_persona: str | None = Field(max_length=EDITABLE_PERSONA_MAX_LENGTH)
    binding: AgentSettingsBindingPut | None

    @field_validator("editable_persona")
    @classmethod
    def validate_nonblank_persona(cls, value: str | None) -> str | None:
        if value is not None and not value.strip():
            raise ValueError("editable persona must not be blank")
        return value


class AgentSettingsPut(BookAgentSettingsPut):
    editable_persona: str = Field(max_length=EDITABLE_PERSONA_MAX_LENGTH)
    binding: AgentSettingsBindingPut


class AgentSettingsRead(BaseModel):
    persona: AgentPersonaRead
    binding: AgentModelBindingRead


class BookAgentSettingsRead(BaseModel):
    persona: BookAgentPersonaRead
    binding: BookAgentModelBindingRead
