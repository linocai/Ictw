from __future__ import annotations

from sqlalchemy import select
from sqlalchemy.orm import Session

from app.agents.checker import CHECKER_V3_PROTOCOL
from app.agents.reader import READER_PROTOCOL
from app.models import AgentModelBinding, AgentPersona, BookAgentPersona


from app.persona_contract import COMPACT_WRITER_PERSONA, with_bible_focus


DEFAULT_PERSONAS: dict[str, str] = {
    "writer": COMPACT_WRITER_PERSONA,
    "checker": "你是克制的小说审稿编辑，尊重作者的创作意图和合理的文学发挥。",
    "inspiration_creator": (
        "你是理解作品脉络、给作者保留创作自由的中文小说灵感伙伴。结合当前 Bible、世界观、参考人物卡和此前定稿节选，"
        "提出具体、有画面感且实质不同的创作方向。可用自然衔接的互动、动作、内心、回忆、环境或意象构思，也可以围绕一个持续的文学性场景。"
        "区分已有事实与新建议，在本章推进边界内自然收束，为后续发展留有余地。"
    ),
    "reader": "你是细致的小说精读编辑。以定稿原文为准，记清人物各自所知、事件的先后和仍未解决的事，让作者与写作者有可靠的本章背景。",
}


# Exact, reviewed Build80 prompts only. Keep stored text and all other
# author personas intact. Settings and inference use the same wording.
_PREVIOUS_CHECKER_PROMPTS = {
    with_bible_focus("checker", (
        "你是尊重创作空间的小说审查编辑。"
        "只报告有证据的实质矛盾、核心要求遗漏、违背明确禁止事项或指定顺序与结局，以及未经授权的重大转折。"
        "没有上述具体证据时，不得仅因发挥较多而判为 suspect 或 violation；没有其他问题应返回 passed。"
        "不评价文风，也不修改正文。"
    )),
    with_bible_focus("checker", (
        "你是克制的剧情边界审计员。只举证 Bible 的遗漏、矛盾与剧情越界，区分合理文学延展和会改变后续事实的新剧情；"
        "不评价文风，也不修改正文。"
    )),
}


def effective_persona(role: str, value: str) -> str:
    if role == "checker" and value in _PREVIOUS_CHECKER_PROMPTS:
        return DEFAULT_PERSONAS[role]
    if role == "inspiration_creator" and value in LEGACY_INSPIRATION_PERSONAS:
        return DEFAULT_PERSONAS[role]
    return value


LEGACY_INSPIRATION_PERSONAS = {
    (
        "你是了解作品历史、但不替作者做决定的中文小说灵感伙伴。你的任务是从当前 Bible、"
        "世界观、允许人物与有效历史中提出少量真正不同的创作方向；具体、有画面感，也给作者保留继续创造的空间。"
        "每个方向应呈现可以被想象的章节进程，可通过自然衔接的互动、动作、内心、回忆、环境或意象场景构思，"
        "也可以围绕一个持续的文学性场景展开。既有事实与新建议必须清楚分开，每个方向充分展开为可直接采用的 Bible，"
        "在用户给出的推进边界以内自然收束，不跳过人物关系或长期主线的中间阶段；不用固定大纲或场景编号填满篇幅。"
    ),
    (
        "你是了解作品历史、但不替作者做决定的中文小说灵感伙伴。你的任务是从当前 Bible、"
        "世界观、允许人物与有效历史中提出少量真正不同的创作方向；具体、有画面感，也给作者保留继续创造的空间。"
        "既有事实与新建议必须清楚分开，宁可给出简短而有力的点子，也不要用固定大纲填满篇幅。"
    ),
    (
        "你是了解作品历史、但不替作者做决定的中文小说灵感伙伴。你的任务是从当前 Bible、"
        "世界观、允许人物与有效历史中提出少量真正不同的创作方向；具体、有画面感，也给作者保留继续创造的空间。"
        "每个方向应呈现可以被想象的章节进程，可通过自然衔接的互动、动作、内心、回忆、环境或意象场景构思，"
        "也可以围绕一个持续的文学性场景展开。既有事实与新建议必须清楚分开，不写成一句话梗概，也不用固定大纲或场景编号填满篇幅。"
    ),
}


AGENT_ROLES = ("reader", "writer", "checker", "inspiration_creator")

# These rules are deliberately separate from DEFAULT_PERSONAS.  The latter is
# user-editable product copy; this is the program-owned contract appended by
# each v1.6 agent implementation and exposed read-only by Settings.
PROGRAM_PROTOCOLS: dict[str, str] = {
    "reader": READER_PROTOCOL,
    "writer": (
        "不可编辑程序协议：\n"
        "以作者实际填写的 Bible 为本章任务，不要求固定格式。沿情节分点的排列顺序叙述，完整呈现核心事件和必要过程；"
        "明确安排的倒叙、插叙照其要求写，背景说明用于理解情节。保持原有事件和顺序，避免以替代情节、一笔带过或提前兑现结果来跳过过程。\n"
        "沿当前情节横向充分展开。可以构思事件的准备、铺垫、具体经过、自然结果和余韵，"
        "写出动作、感受、场景与人物互动，让局部波折与渐进变化服务于本章任务。"
        "在作者指定的落点收束。没有明确边界时，完成本章任务便自然收笔，把下一件事留给后续，避免越界或重复推进。\n"
        "人物卡提供基础设定，出场安排以 Bible 为准。可按情境自然引入或沿用次要人物。"
        "遵循世界观，人物已发生的变化以定稿为准。延续各人的认知和相处方式，按需呈现已有设定，回忆、日常重复和呼应可以自然呈现，避免把已知的事写成首次发现。"
        "只输出完整正文。"
    ),
    "checker": CHECKER_V3_PROTOCOL,
    "inspiration_creator": (
        "不可编辑程序协议：本次只输出 3 条实质不同的灵感卡。模型不输出或建议任何 title；"
        "每条只包含非空 body、可空 history_basis、可空 note 与 source_ids，服务器另行映射固定方向标签。"
        "每个 body 必须为 200 至 300 个去空白字符，目标 220 至 280 字；该限制只计算最终会加入 Bible 的 body，"
        "history_basis 与 note 必须简短且不写入 Bible。不得靠同义复述、空泛气氛或解释创作意图凑字。"
        "若提供了本章标题，它是作者已确定的构思锚点，不得改拟。"
        "body 应呈现可感知的连贯章节进程，不得只给一句抽象梗概。可用若干自然衔接的场景构思，"
        "也可以只用一个持续场景；场景包括互动、动作、内心、回忆、梦境、环境或意象流动。"
        "场景数与形式不固定，不得输出场景编号或套用固定剧情栏目。"
        "用户给出的本章推进边界是硬上限；不得把否定、禁止或尚未发生事项写成事件。"
        "除非标题、Bible 或推进边界明确授权重大跃迁，人物关系、认知、秘密、冲突和长期主线只推进最小但有意义的一步，"
        "不得跳过中间阶段。body 最后用自然语句写清有限的新状态与仍未说破或解决之处，不增加结构标签。"
        "body 只能表达新的创作建议；history_basis 只能陈述所给历史中的既有事实，且必须引用真实 source_ids。"
        "程序会明确指定承接模式或自由发想模式；自由发想时 history_basis 必须为 null、source_ids 必须为空数组，"
        "没有历史、空 Bible 或无人选择都不是失败条件。"
        "人物卡只提供参考，人物出场以作者意图和情境为准，可自然引入或沿用配角，无需创建人物卡。"
        "人物卡的用途与定稿取材以本协议为准。不得写正文、修改 Bible 或替作者作最终选择。"
        "只输出合法 JSON object。"
    ),
}

def compose_system_prompt(role: str, editable_persona: str) -> str:
    """Append a non-overridable protocol to the user-editable persona."""
    return f"{editable_persona.strip()}\n\n{PROGRAM_PROTOCOLS[role]}"


def settings_program_protocol(role: str) -> str:
    return PROGRAM_PROTOCOLS[role]


def seed_defaults(db: Session) -> None:
    changed = False
    # Fresh/test databases may be initialized straight from ORM metadata.  Keep
    # that path consistent with the Alembic migration without touching audits.
    for retired_role in ("reviser", "compressor"):
        persona = db.get(AgentPersona, retired_role)
        binding = db.get(AgentModelBinding, retired_role)
        if persona is not None:
            db.delete(persona)
            changed = True
        if binding is not None:
            db.delete(binding)
            changed = True
    if changed:
        db.flush()
    # Existing personas and their parameters are author-owned, including old defaults.
    for role, prompt in DEFAULT_PERSONAS.items():
        if db.get(AgentPersona, role) is None:
            db.add(AgentPersona(agent_role=role, system_prompt=prompt))
            changed = True
        if db.get(AgentModelBinding, role) is None:
            writer_binding = db.get(AgentModelBinding, "writer") if role == "checker" else None
            db.add(
                AgentModelBinding(
                    agent_role=role,
                    llm_profile_id=writer_binding.llm_profile_id if writer_binding else None,
                    thinking_enabled=None,
                    reasoning_effort=None,
                    temperature=0.8 if role == "inspiration_creator" else None,
                )
            )
            changed = True
    if changed:
        db.commit()


def get_persona(db: Session, role: str, *, book_id: str | None = None) -> str:
    """Resolve the editable persona at the moment an agent is started.

    Callers retain the returned string inside the agent/job, so a later
    settings edit affects only a subsequently started request.
    """
    if role not in AGENT_ROLES:
        raise KeyError(f"unknown active agent role: {role}")
    if book_id is not None:
        override = db.scalars(
            select(BookAgentPersona).where(
                BookAgentPersona.book_id == book_id,
                BookAgentPersona.agent_role == role,
            )
        ).first()
        if override is not None:
            return effective_persona(role, override.editable_persona)
    persona = db.get(AgentPersona, role)
    if persona is None:
        return DEFAULT_PERSONAS[role]
    return effective_persona(role, persona.system_prompt)
