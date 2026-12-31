from __future__ import annotations

from copy import deepcopy
from datetime import UTC, datetime, timedelta

import pytest
from sqlalchemy.orm import Session

from app.agents.reader import ReaderAgent
from app.db import Base, make_engine
from app.llm.base import LLMError
from app.models import (
    AgentModelBinding,
    AgentPersona,
    Book,
    BookAgentModelBinding,
    BookAgentPersona,
    Chapter,
    ChapterCharacter,
    Character,
    JobRun,
    LLMProfile,
)
from app.services import production_context
from app.services.reader_context import (
    has_reader_history,
    make_snapshot,
    prepare_reader_input,
    reader_background,
    reader_input_key,
    writer_message,
)


@pytest.fixture()
def db():
    engine = make_engine("sqlite:///:memory:")
    Base.metadata.create_all(engine)
    try:
        with Session(engine) as session:
            yield session
    finally:
        engine.dispose()


def test_reader_sends_full_finalized_prefix_before_current_task(db):
    book = Book(title="测试卷", world_setting="  向东开窗。\n")
    other = Book(title="其他测试卷")
    db.add_all([book, other])
    db.flush()
    raw_first = " \n前章开始：" + "窗边石子。\n" * 12000 + "前章尾部。\n　"
    raw_second = "\t后章开始：" + "小路潮湿。\n" * 12000 + "后章尾部。  "
    first = Chapter(book=book, index=1, title="最早定稿", status="finalized", draft_text=raw_first)
    second = Chapter(book=book, index=3, title="后续定稿", status="finalized", draft_text=raw_second)
    unfinished = Chapter(book=book, index=2, status="draft_ready", draft_text="前序未定稿标记")
    target = Chapter(book=book, index=4, title="本章", user_prompt="  本章要关窗。\n\n", draft_text="当前正文标记")
    later = Chapter(book=book, index=6, status="finalized", draft_text="超出截止章标记")
    isolated = Chapter(book=other, index=1, status="finalized", draft_text="其他书专用标记")
    db.add_all([second, later, isolated, target, first, unfinished])
    db.flush()

    prepared = prepare_reader_input(db, target)
    user = prepared["user_message"]
    assert prepared["has_history"] is has_reader_history(db, target) is True
    assert prepared["key"] == reader_input_key(db, target)
    prefix, task = user.split("\n\n# 本章任务\n", 1)
    assert prefix.endswith(f"## 第 1 章　最早定稿\n{raw_first}\n\n## 第 3 章　后续定稿\n{raw_second}")
    assert target.user_prompt in task
    assert book.world_setting in task
    assert all(chapter.draft_text not in user for chapter in (unfinished, target, later, isolated))

    later_target = Chapter(book=book, index=7, title="另一个任务", user_prompt="捡起树叶。")
    db.add(later_target)
    db.flush()
    next_user = prepare_reader_input(db, later_target)["user_message"]
    assert next_user.startswith(prefix + "\n\n## 第 6 章")
    assert not has_reader_history(db, first)
    assert not prepare_reader_input(db, first)["has_history"]


def test_blank_finalized_input_fails_explicitly_without_dropping_chapter(db):
    book = Book(title="测试卷")
    source = Chapter(book=book, index=1, status="finalized", draft_text=" \n\t　")
    target = Chapter(book=book, index=2)
    db.add_all([source, target])
    db.flush()

    assert has_reader_history(db, target)
    assert reader_input_key(db, target)
    with pytest.raises(LLMError, match="第 1 章定稿缺少正文") as failure:
        prepare_reader_input(db, target)
    assert failure.value.code == "reader_history_incomplete"


def test_reader_key_covers_raw_chapter_task_card_and_effective_model(db):
    book = Book(title="测试卷", world_setting="屋内有灯。")
    source = Chapter(book=book, index=1, status="finalized", draft_text="关着门。")
    target = Chapter(book=book, index=2, user_prompt="观察门环。")
    character = Character(book=book, name="林舟", role="访客", fixed_profile="带布袋。")
    profile = LLMProfile(base_url="https://reader.invalid/v1", model_name="deepseek-v4-pro",
                         name="测试 Reader", api_key_encrypted="unused-test-placeholder")
    db.add_all([source, target, character, profile])
    db.flush()
    binding = AgentModelBinding(agent_role="reader", llm_profile_id=profile.id)
    persona = AgentPersona(agent_role="reader", system_prompt="整理相关背景。")
    db.add_all([binding, persona, ChapterCharacter(chapter=target, character=character)])
    db.flush()

    def key():
        return reader_input_key(db, target)

    def changes(item, attribute, value):
        previous = getattr(item, attribute)
        baseline = key()
        setattr(item, attribute, value)
        db.flush()
        assert key() != baseline
        setattr(item, attribute, previous)
        db.flush()
        assert key() == baseline

    baseline = key()
    target.draft_text = "改了未定稿。"
    source.long_summary = "旧归档摘要。"
    source.archive_status = "failed"
    character.dynamic_fields["旧状态"] = "旧归档状态。"
    db.flush()
    assert key() == baseline

    changes(source, "draft_text", "   关着门。")
    changes(source, "title", "前章标题")
    changes(source, "status", "draft_ready")
    changes(target, "title", "新标题")
    changes(target, "user_prompt", "观察窗框。")
    target.exempted_character_names = ["柳舟"]
    db.flush()
    assert key() == baseline
    changes(book, "world_setting", "灯在门外。")
    changes(character, "fixed_profile", "戴布帽。")
    changes(persona, "system_prompt", "核对后整理。")
    changes(binding, "reasoning_effort", "high")
    changes(profile, "model_name", "deepseek-v4-flash")
    changes(profile, "content_revision", profile.content_revision + 1)

    local = BookAgentPersona(book=book, agent_role="reader", editable_persona="单书整理风格。")
    db.add(local)
    db.flush()
    local_persona_key = key()
    assert local_persona_key != baseline
    persona.system_prompt = "只改变全局设置。"
    db.flush()
    assert key() == local_persona_key

    local_binding = BookAgentModelBinding(book=book, agent_role="reader", llm_profile_id=profile.id,
                                         reasoning_effort="high")
    db.add(local_binding)
    db.flush()
    local_model_key = key()
    assert local_model_key != local_persona_key
    binding.reasoning_effort = "high"
    db.flush()
    assert key() == local_model_key


def test_verified_background_can_be_read_and_reused_without_model(db):
    book = Book(title="测试卷")
    source = Chapter(book=book, index=1, status="finalized", draft_text="窗边原文。")
    target = Chapter(book=book, index=2, user_prompt="第一种任务。")
    db.add_all([source, target])
    db.flush()
    assert reader_background(db, target) == {"text": None, "stale": False}

    key = reader_input_key(db, target)
    old_time = datetime.now(UTC) - timedelta(seconds=10)
    db.add(JobRun(chapter_id=target.id, kind="write", phase="failed", created_at=old_time,
                  memory_context={"reader_key": key, "reader_background": "第一次整理。"}))
    db.flush()
    assert reader_background(db, target, key=key) == {"text": "第一次整理。", "stale": False}

    target.user_prompt = "第二种任务。"
    assert reader_background(db, target) == {"text": "第一次整理。", "stale": True}
    db.add(JobRun(chapter_id=target.id, kind="reader", phase="done", memory_context={
        "reader_key": reader_input_key(db, target), "reader_background": "第二次整理。",
    }))
    db.flush()
    assert reader_background(db, target) == {"text": "第二次整理。", "stale": False}

    target.user_prompt = "第一种任务。"
    assert reader_background(db, target) == {"text": "第一次整理。", "stale": False}
    source.draft_text = "校订后的前文。"
    db.flush()
    assert reader_background(db, target) == {"text": "第二次整理。", "stale": True}


def test_v4_references_selected_cards_without_name_scans_or_archives(db, monkeypatch):
    def avoid_archive(*args, **kwargs):
        pytest.fail("v4 consulted the archived state")

    monkeypatch.setattr(production_context, "_projection_before", avoid_archive)
    monkeypatch.setattr(production_context, "production_readiness", avoid_archive)
    monkeypatch.setattr(production_context, "_history_blocks", avoid_archive)

    book = Book(title="测试卷", world_setting=" \n所有房间都朝东。 ")
    source = Chapter(book=book, index=1, status="finalized", draft_text="前章仅 Reader 可见原文。")
    target = Chapter(book=book, index=2, title="风向", user_prompt=" \n周青关窗。  ",
                     draft_text="周青关窗。孙琴在门口出现。曾柳说话。张昭坐下。",
                     exempted_character_names=["曾柳"])
    selected = Character(book=book, name="周青", role="访客", fixed_profile=" \n携带一块蓝布。 ")
    unselected = Character(book=book, name="孙琴", fixed_profile="未选卡片原文。")
    db.add_all([source, target, selected, unselected] + [
        Character(book=book, name=name) for name in ("曾柳", "张昭", "张昭")
    ])
    db.flush()
    db.add(ChapterCharacter(chapter=target, character=selected))
    db.flush()

    background = "有人在上一章关过窗。"
    snapshot = make_snapshot(db, target, target.draft_text, key=reader_input_key(db, target), background=background)
    message = writer_message(snapshot)
    assert snapshot["protocol_version"] == "production-input-v4"
    assert snapshot["reference_context"] in message
    assert all(value in message for value in (book.world_setting, target.user_prompt, selected.fixed_profile, background))
    assert all(value not in message for value in (source.draft_text, target.draft_text, selected.id, unselected.fixed_profile))
    assert not {"known_characters", "name_hits", "name_groups", "name_candidate_groups", "normalized_exemptions"} & snapshot.keys()
    assert message.endswith(target.user_prompt)
    from app.agents.writer import WriterAgent

    system = WriterAgent(None, "合成人格").system_prompt
    assert "出场安排以 Bible 为准" in system
    assert "姓名豁免" not in system
    assert "人物授权" not in message and "豁免" not in message
    assert message.index("不少于4000字") < message.index(target.user_prompt)
    assert "去空白字符" not in message
    unselected.name = "无关更名"
    db.flush()
    assert production_context.is_frozen_input_current(db, target, snapshot)
    catalog = {entry["id"]: entry["text"] for entry in snapshot["source_catalog"]}
    assert catalog["reader_background"] == background
    assert catalog["bible"] == target.user_prompt
    assert production_context.is_frozen_input_current(db, target, snapshot)

    db.add(JobRun(chapter_id=target.id, kind="reader", phase="done", memory_context={
        "reader_key": snapshot["reader_key"], "reader_background": "同一份原文重新整理。",
    }))
    db.flush()
    assert reader_background(db, target) == {"text": "同一份原文重新整理。", "stale": False}
    assert production_context.is_frozen_input_current(db, target, snapshot)

    tampered = deepcopy(snapshot)
    tampered["source_catalog"][-1]["text"] = "替换的背景。"
    assert not production_context.is_frozen_input_current(db, target, tampered)

    target.draft_text += "作者写了新一句。"
    assert not production_context.is_frozen_input_current(db, target, snapshot)
    target.draft_text = catalog["draft"]
    source.draft_text += "定稿也修订了。"
    db.flush()
    assert not production_context.is_frozen_input_current(db, target, snapshot)


@pytest.mark.parametrize("finish, text, code", [
    ("length", "没有完成的背景。", "llm_output_truncated"),
    ("safety", "安全过滤。", "llm_content_blocked"),
    ("tool_calls", "工具调用。", "llm_invalid_finish"),
    (None, "没有正常终态。", "llm_invalid_finish"),
    ("stop", " \n", "llm_empty_candidate"),
    ("stop", "  合成背景。\n", None),
])
def test_reader_rejects_bad_output_without_a_second_request(finish, text, code):
    class FakeReader:
        last_finish_reason = finish

        def __init__(self):
            self.calls = []

        def complete(self, **kwargs):
            self.calls.append(kwargs)
            return text

    client = FakeReader()
    agent = ReaderAgent(client, "整理人。")
    user_message = "用合成资料测试。"
    if code:
        with pytest.raises(LLMError) as failure:
            agent.read(user_message)
        assert failure.value.code == code
    else:
        assert agent.read(user_message) == "合成背景。"
    (call,) = client.calls
    assert call["user"] == user_message
    assert call["hard_timeout"] is True
    assert call["timeout"] > 0
    assert "max_tokens" not in call
    assert "上一章的实际落点与本章有关时才提供" in call["system"]
    assert "切换人物线时保留仍影响本章的事实" in call["system"]


@pytest.mark.parametrize("code", ["llm_timeout", "llm_context_length_exceeded"])
def test_reader_propagates_timeout_and_context_rejection_without_retry(code):
    error = LLMError("上游明确拒绝请求", code=code)

    class FailingReader:
        calls = 0

        def complete(self, **kwargs):
            self.calls += 1
            raise error

    client = FailingReader()
    with pytest.raises(LLMError) as failure:
        ReaderAgent(client, "整理人。").read("合成前文原样输入。")
    assert failure.value is error
    assert client.calls == 1
