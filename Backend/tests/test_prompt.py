from __future__ import annotations

from app.models import Book, Chapter, ChapterCharacter, Character, CharacterEvent
from app.services.context import (
    MEMORY_BUDGET_CHARS,
    PREVIOUS_ENDING_MAX_CHARS,
    MemoryBlock,
    memory_budget,
    memory_candidates,
    memory_selector_user_message,
    pack_selected_memories,
    pack_writer_context,
    writer_user_message,
)
from app.services.personas import DEFAULT_PERSONAS, compose_system_prompt


def test_default_memory_selector_persona_requires_sourced_facts_without_inference():
    prompt = DEFAULT_PERSONAS["memory_selector"]
    assert "明确来源" in prompt
    assert "绝不推断" in prompt


def test_writer_prompt_order_and_character_card_excludes_storyline(client, auth_headers):
    from app.db import SessionLocal

    db = SessionLocal()
    try:
        book = Book(title="书", world_setting="世界观")
        db.add(book)
        db.flush()
        character = Character(
            book_id=book.id,
            name="林夕",
            role="主角",
            fixed_profile="固定",
            dynamic_fields={"状态": "清醒"},
        )
        db.add(character)
        db.flush()
        previous = Chapter(
            book_id=book.id,
            index=1,
            title="前章",
            long_summary="上一章摘要",
            headline="上一章大事",
            status="finalized", legacy_archive_eligible=True,
        )
        chapter = Chapter(
            book_id=book.id,
            index=2,
            title="本章",
            user_prompt="本章剧情",
            target_word_count=3000,
            author_note="冷静",
        )
        db.add_all([previous, chapter])
        db.flush()
        chapter.character_links.append(ChapterCharacter(character_id=character.id))
        db.add(
            CharacterEvent(
                book_id=book.id,
                chapter_id=previous.id,
                character_id=character.id,
                event_text="旧故事线",
            )
        )
        db.commit()
        db.refresh(chapter)
        text = writer_user_message(db.get(Book, book.id), chapter, [MemoryBlock("x", "只读记忆", 1)])
    finally:
        db.close()

    headers = [
        "# 世界观",
        "# 本章人物授权",
        "# 人物卡",
        "# 历史参考资料",
        "# 本章剧情 Bible",
        "# 输出要求",
    ]
    positions = [text.index(header) for header in headers]
    assert positions == sorted(positions)
    assert "固定" in text and "清醒" in text
    assert "旧故事线" not in text
    assert text.count("# 世界观") == 1
    system = compose_system_prompt("writer", DEFAULT_PERSONAS["writer"])
    assert "以作者实际填写的 Bible 为本章任务" in system
    assert "沿当前情节横向充分展开" in system
    assert "让局部波折与渐进变化服务于本章任务" in system
    assert "# 最终执行契约" not in text
    assert "至少 4000 个去空白字符" in text
    assert "冷静" not in text


def test_memory_candidates_scope_and_budget_packing(client, auth_headers):
    from app.db import SessionLocal

    db = SessionLocal()
    try:
        first_book = Book(title="甲")
        second_book = Book(title="乙")
        db.add_all([first_book, second_book])
        db.flush()
        finalized = Chapter(
            book_id=first_book.id,
            index=1,
            headline="可用大事",
            long_summary="可用摘要",
            status="finalized", legacy_archive_eligible=True,
        )
        unfinished = Chapter(book_id=first_book.id, index=2, headline="未完成", status="draft")
        current = Chapter(book_id=first_book.id, index=3, user_prompt="行动")
        foreign = Chapter(book_id=second_book.id, index=1, headline="跨书", status="finalized", legacy_archive_eligible=True)
        db.add_all([finalized, unfinished, current, foreign])
        db.commit()
        db.refresh(current)
        candidates = memory_candidates(db, current)
    finally:
        db.close()
    assert len(candidates) == 1
    assert candidates[0].memory_type == "summary"
    assert all("可用" in block.text for block in candidates)
    assert memory_budget("短") == MEMORY_BUDGET_CHARS
    blocks = [MemoryBlock("too-big", "甲" * 700, 1), MemoryBlock("fits", "乙" * 500, 1)]
    packed = pack_selected_memories(blocks, ["too-big", "fits"], 600)
    assert [item.id for item in packed] == ["fits"]


def test_memory_candidates_emit_one_canonical_summary_per_chapter(client, auth_headers):
    from app.db import SessionLocal

    db = SessionLocal()
    try:
        book = Book(title="书")
        db.add(book)
        db.flush()
        prior = Chapter(
            book_id=book.id,
            index=1,
            headline="旧版大事记",
            long_summary="新版摘要",
            status="finalized", legacy_archive_eligible=True,
        )
        current = Chapter(book_id=book.id, index=2, user_prompt="继续")
        db.add_all([prior, current])
        db.commit()
        db.refresh(current)
        prior_id = prior.id
        candidates = memory_candidates(db, current)
    finally:
        db.close()

    summaries = [block for block in candidates if block.memory_type == "summary"]
    assert len(summaries) == 1
    assert not [block for block in candidates if block.memory_type == "headline"]
    assert summaries[0].id == f"chapter:{prior_id}:summary"
    assert summaries[0].text == "第 1 章摘要：新版摘要"


def test_memory_candidates_use_headline_only_when_canonical_summary_is_empty(client, auth_headers):
    from app.db import SessionLocal

    db = SessionLocal()
    try:
        book = Book(title="书")
        db.add(book)
        db.flush()
        prior = Chapter(book_id=book.id, index=1, headline="兼容大事记", status="finalized", legacy_archive_eligible=True)
        current = Chapter(book_id=book.id, index=2, user_prompt="继续")
        db.add_all([prior, current])
        db.commit()
        db.refresh(current)
        candidates = memory_candidates(db, current)
    finally:
        db.close()

    assert [(block.memory_type, block.text) for block in candidates] == [("headline", "第 1 章大事记：兼容大事记")]


def test_previous_ending_uses_only_adjacent_finalized_chapter_and_preserves_source(client, auth_headers):
    from app.db import SessionLocal

    db = SessionLocal()
    try:
        book = Book(title="书")
        db.add(book)
        db.flush()
        old = Chapter(book_id=book.id, index=1, status="finalized", legacy_archive_eligible=True, draft_text="更早章节结尾")
        adjacent = Chapter(
            book_id=book.id,
            index=2,
            status="finalized", legacy_archive_eligible=True,
            draft_text="第一段原文\n第二段原文\n最后一段原文",
        )
        current = Chapter(book_id=book.id, index=3, user_prompt="承接开场")
        db.add_all([old, adjacent, current])
        db.commit()
        db.refresh(current)
        blocks = memory_candidates(db, current)
        selector_prompt = memory_selector_user_message(current, blocks, MEMORY_BUDGET_CHARS)
    finally:
        db.close()

    ending = [block for block in blocks if block.memory_type == "previous_ending"]
    assert [block.text for block in ending] == ["第一段原文", "第二段原文", "最后一段原文"]
    assert all(str(adjacent.id) in block.id for block in ending)
    assert all("更早章节结尾" not in block.text for block in ending)

    packed = pack_writer_context(blocks, [], ending[1].id, MEMORY_BUDGET_CHARS)
    assert packed.previous_ending == "第二段原文\n\n最后一段原文"
    assert "previous_ending_start_id" in selector_prompt
    assert "满足开场衔接所需的最短片段起点" in selector_prompt
    assert "[E1]\n第一段原文" in selector_prompt


def test_previous_ending_is_capped_and_invalid_start_falls_back_deterministically(client, auth_headers):
    from app.db import SessionLocal

    db = SessionLocal()
    try:
        book = Book(title="书")
        db.add(book)
        db.flush()
        previous = Chapter(
            book_id=book.id,
            index=1,
            status="finalized", legacy_archive_eligible=True,
            draft_text="甲" * 500 + "\n" + "乙" * 500,
        )
        current = Chapter(book_id=book.id, index=2, user_prompt="继续")
        db.add_all([previous, current])
        db.commit()
        db.refresh(current)
        blocks = memory_candidates(db, current)
    finally:
        db.close()

    ending = [block for block in blocks if block.memory_type == "previous_ending"]
    assert sum(len(block.text) for block in ending) == PREVIOUS_ENDING_MAX_CHARS
    assert ending[0].text == "甲" * 200
    assert ending[1].text == "乙" * 500
    fallback = pack_writer_context(blocks, [], "invented-id", MEMORY_BUDGET_CHARS)
    assert fallback.previous_ending == "甲" * 200 + "\n\n" + "乙" * 500


def test_previous_ending_and_memories_share_single_budget():
    blocks = [
        MemoryBlock("previous_ending:x:p1", "甲" * 700, 1, memory_type="previous_ending"),
        MemoryBlock("fits", "乙" * 1100, 1),
        MemoryBlock("over", "丙", 1),
    ]
    packed = pack_writer_context(blocks, ["fits", "over"], None, MEMORY_BUDGET_CHARS)
    assert len(packed.previous_ending) == 700
    assert [block.id for block in packed.memories] == ["fits", "over"]
