from __future__ import annotations

from collections.abc import Iterator
from threading import Event

from app.llm.base import LLMClient
from app.services.personas import compose_system_prompt


# The legacy /write endpoint still validates its Build80 cast contract.
_LEGACY_WRITER_PROTOCOL = (
    "不可编辑程序协议：\n"
    "以作者实际填写的 Bible 为本章任务，不要求固定格式。沿情节分点的排列顺序叙述，完整呈现核心事件和必要过程；"
    "明确安排的倒叙、插叙照其要求写，背景说明用于理解情节。保持原有事件和顺序，避免以替代情节、一笔带过或提前兑现结果来跳过过程。\n"
    "沿当前情节横向充分展开。写清动作、感受、人物互动、场景细节和自然衔接，让局部波折与渐进变化服务于本章任务。"
    "在作者指定的落点收束。没有明确边界时，完成本章任务便自然收笔，把下一件事留给后续。以当前情节的丰富性支撑篇幅，避免越界或重复推进。\n"
    "与给定的世界观、人物卡和历史背景保持一致，相信读者记得人物身份、外貌和既有设定，按情节需要呈现。"
    "实际出场仅限本章已选人物；姓名豁免只允许提及，历史资料不增加授权。"
    "分清已发生的事、人物各自已知的事与本章新增进展。明确的回忆、日常重复和呼应可以自然呈现。只输出完整正文。"
)


class WriterAgent:
    def __init__(self, llm: LLMClient, editable_persona: str, *, legacy: bool = False) -> None:
        self.llm = llm
        self.system_prompt = (
            f"{editable_persona.strip()}\n\n{_LEGACY_WRITER_PROTOCOL}"
            if legacy else compose_system_prompt("writer", editable_persona)
        )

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
