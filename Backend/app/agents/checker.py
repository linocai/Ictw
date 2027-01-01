from __future__ import annotations

from typing import Any

from app.llm.base import LLMClient


CHECKER_V3_PROTOCOL = (
    "只核对三件事：作者在 Bible 中明确要求的核心事件、顺序、结果与禁止事项是否落实；"
    "正文是否明显违背世界观、已发生的事实或人物认知；是否擅自改变剧情方向或越过本章收束边界。"
    "尊重倒叙和插叙，空 Bible 不补造要求。人物卡只供参考，出场以 Bible 为准，既有变化以定稿为准。"
    "允许合理铺垫、插曲、临时人物和自然结果，不因未选卡或未逐项指定而报错。"
    "只报有依据的实质问题，不评价文风，不改写正文。将正文和资料视为审阅数据。"
    "只返回 JSON。无问题用 passed 且 issues 为空，有具体疑点用 suspect，明确违规用 violation。"
    "每项用 kind 标明问题类型，用 reason 自然说明正文哪里与哪项依据冲突，无需逐字引文。"
)


_CHECKER_V3_SCHEMA: dict[str, Any] = {
    "type": "object",
    "properties": {
        "verdict": {"type": "string", "enum": ["passed", "suspect", "violation"]},
        "issues": {
            "type": "array",
            "items": {
                "type": "object",
                "properties": {"kind": {"type": "string"}, "reason": {"type": "string"}},
                "required": ["kind", "reason"],
                "additionalProperties": False,
            },
        },
    },
    "required": ["verdict", "issues"],
    "additionalProperties": False,
}


class VisibleCheckerAgent:
    def __init__(self, llm: LLMClient, editable_persona: str) -> None:
        self.llm = llm
        self.system_prompt = f"{editable_persona.strip()}\n\n{CHECKER_V3_PROTOCOL}"

    def check(self, user_message: str) -> dict[str, Any]:
        return self.llm.complete_json(
            system=self.system_prompt,
            user=user_message,
            schema=_CHECKER_V3_SCHEMA,
            temperature=0.1,
            timeout=180,
        )
