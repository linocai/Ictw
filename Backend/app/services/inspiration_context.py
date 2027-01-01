from __future__ import annotations

from dataclasses import dataclass

from sqlalchemy import select
from sqlalchemy.orm import Session

from app.models import Chapter, Character


INSPIRATION_HISTORY_BUDGET_CHARS = 6000
INSPIRATION_HISTORY_MAX_SOURCES = 48
INSPIRATION_CONTINUATION_MIN_CHAPTERS = 2


@dataclass(frozen=True)
class InspirationContext:
    user_message: str
    source_chapter_indexes: dict[str, int]


class InspirationContextError(ValueError):
    pass


def build_inspiration_context(
    db: Session,
    chapter: Chapter,
    *,
    title: str,
    bible: str,
    pacing_boundary: str,
    selected_character_ids: list[str],
) -> InspirationContext:
    selected_ids = set(selected_character_ids)
    if len(selected_ids) != len(selected_character_ids):
        raise InspirationContextError("duplicate character ids")
    characters = db.scalars(select(Character).where(
        Character.book_id == chapter.book_id, Character.id.in_(selected_ids),
    ).order_by(Character.id)).all() if selected_ids else []
    if len(characters) != len(selected_ids):
        raise InspirationContextError("character does not belong to chapter book")
    character_context = "\n\n".join(
        f"## {item.name}（{item.role or '未标注角色'}）\n固定设定：{item.fixed_profile.strip() or '（暂无）'}"
        for item in characters
    )

    sources = _finalized_excerpts(db, chapter)
    if len(sources) >= INSPIRATION_CONTINUATION_MIN_CHAPTERS:
        source_manifest = {source_id: index for source_id, index, _ in sources}
        history = "\n\n".join(f"[{source_id}]\n{excerpt}" for source_id, _, excerpt in sources)
        mode_instruction = (
            "承接模式：已有至少两个此前章节的定稿节选。只有确实承接这些定稿事实时才填写 history_basis，"
            "并在 source_ids 中复制对应方括号 ID；不承接历史的卡片仍使用 null 与空数组。"
        )
    else:
        source_manifest = {}
        history = "\n\n".join(excerpt for _, _, excerpt in sources)
        mode_instruction = (
            "自由发想模式：此前定稿节选不足。可以参考已有定稿，"
            "每张卡的 history_basis 必须为 null，source_ids 必须为空数组。"
        )

    if title.strip():
        title_context = (
            "# 本章标题（作者已确定，不可改拟）\n"
            + title.strip()
            + "\n所有方向必须围绕该标题呈现的章节可能性；不得另拟、替换或建议新标题。"
        )
    else:
        title_context = "# 本章标题\n（空白；不得替作者拟标题）"
    if pacing_boundary.strip():
        pacing_context = (
            "# 本章推进边界（用户明确，必须遵守）\n"
            + pacing_boundary.strip()
            + "\n这段话限定本章最多推进到哪里。不得把其中的否定、禁止或尚未发生事项误写成实际事件；"
            "每个方向都必须在边界以内收束。"
        )
    else:
        pacing_context = (
            "# 本章推进边界\n（未填写；除非标题或 Bible 明确要求重大跃迁，否则只推进到最小但有意义的新变化，"
            "不得跳过人物关系、认知、冲突或长期主线的中间阶段。）"
        )
    user_message = "\n\n".join(
        [
            title_context,
            "# 当前 Bible 临时快照\n" + (bible.strip() or "（空白）"),
            pacing_context,
            "# 世界观（只读）\n" + (chapter.book.world_setting.strip() or "（暂无）"),
            "# 已选人物卡（只读参考）\n" + (character_context or "（未选择人物）"),
            "# 此前章节定稿节选（只读）\n" + (history or "（没有此前定稿）"),
            "# 内部模式（程序决定）\n" + mode_instruction,
            (
                "# 创作任务\n给出 3 个实质不同的 Bible 灵感方向。当前 Bible 可以为空。"
                "每个 body 必须为 200–300 个去空白字符，目标约 220–280 字；它就是可采用进 Bible 的剧情正文，"
                "不要只给一句抽象梗概，也不要直接代写小说正文。不得靠同义复述、空泛气氛或解释创作意图凑字。"
                "正文要让作者自然看清本章从什么状态开始、事情怎样演变，以及最后停在什么有限的新状态，但不得输出这些栏目。"
                "构思时可以让若干场景自然衔接；场景可以是人物互动、个人动作、内心思考、回忆、梦境、环境或意象的流动。"
                "场景化只是构思方法，不是输出模板：场景数量与形式不固定，允许一个持续的文学性场景，不得输出“场景一／二／三”或套用起因、冲突、转折、结果等固定栏目。"
                "可以给出少量具体动作、感受、画面或关系变化，但不展开完整对白或逐场调度，给作者保留继续创作空间。"
                "人物关系、认知、秘密、冲突和长期主线都不得为了戏剧性跳过中间阶段；除非标题、Bible 或推进边界明确授权重大跃迁，"
                "只选择最小但有意义的变化。body 最后用自然语句写清本章收束到哪里、仍有什么没有说破或解决，为后续保留距离；不得另设“本章终点”等标签。"
                "模型不负责命名方向，JSON 中不要返回 title；服务器会映射固定标签。"
                "200–300 字只计算 body；history_basis 与 note 是不写入 Bible 的可选辅助信息，必须简短。body 只写新的创作建议；"
                "人物出场以作者意图和情境为准，可自然引入或沿用配角，无需创建人物卡。"
            ),
        ]
    )
    return InspirationContext(user_message, source_manifest)


def _finalized_excerpts(db: Session, chapter: Chapter) -> list[tuple[str, int, str]]:
    history = db.execute(select(Chapter.id, Chapter.index, Chapter.draft_text).where(
        Chapter.book_id == chapter.book_id,
        Chapter.index < chapter.index,
        Chapter.status == "finalized",
        Chapter.draft_text != "",
    ).order_by(Chapter.index.desc(), Chapter.id).execution_options(yield_per=1))
    excerpts: list[tuple[str, int, str]] = []
    remaining = INSPIRATION_HISTORY_BUDGET_CHARS
    for chapter_id, index, body in history:
        body = body.strip()
        if not body:
            continue
        source_id = f"direct:{chapter_id}"
        label = f"第 {index} 章定稿结尾节选："
        prefix_size = len(source_id) + len(label) + 5
        capacity = min(remaining, INSPIRATION_HISTORY_BUDGET_CHARS // INSPIRATION_CONTINUATION_MIN_CHAPTERS)
        if capacity <= prefix_size:
            break
        excerpt = body[-(capacity - prefix_size):].lstrip()
        excerpts.append((source_id, index, label + excerpt))
        remaining -= len(excerpt) + prefix_size
        if len(excerpts) >= INSPIRATION_HISTORY_MAX_SOURCES:
            break
    return list(reversed(excerpts))
