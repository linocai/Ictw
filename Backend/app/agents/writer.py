from __future__ import annotations

from collections.abc import Iterator
from threading import Event

from app.llm.base import LLMClient
from app.services.personas import compose_system_prompt


class WriterAgent:
    def __init__(self, llm: LLMClient, editable_persona: str) -> None:
        self.llm = llm
        self.system_prompt = compose_system_prompt("writer", editable_persona)

    def stream(self, user_message: str, cancel_event: Event | None = None) -> Iterator[str]:
        yield from self.llm.complete_stream(
            system=self.system_prompt,
            user=user_message,
            temperature=0.7,
            timeout=180,
            cancel_event=cancel_event,
        )

    @property
    def finish_reason(self) -> str | None:
        return getattr(self.llm, "last_finish_reason", None)

    @property
    def stream_completed(self) -> bool:
        return getattr(self.llm, "last_stream_completed", False) is True
