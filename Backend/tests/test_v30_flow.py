from __future__ import annotations

import json
from threading import Event

import app.db as database
from app.llm.base import LLMError
from app.llm.factory import LLMConfigurationError, get_checker_client, get_reader_client, get_writer_client
from app.main import recover_interrupted_chapters
from app.models import Chapter, JobRun
from app.services.write_jobs import write_registry


NEW_DRAFT = "窗外的风一直吹过空地。" * 420
BACKGROUND = "先前记录放在西侧的架子上。"
PASS = {"verdict": "passed", "issues": []}


class Reader:
    last_finish_reason = "stop"

    def __init__(self, *results):
        self.messages = []
        self.results = iter(results or (BACKGROUND,))

    def complete(self, *, user, **kwargs):
        self.messages.append(user)
        result = next(self.results)
        if isinstance(result, Exception):
            raise result
        return result


class Writer:
    last_finish_reason = "stop"

    def __init__(self, *results, finish_reasons=None):
        self.messages = []
        self.results = iter(results or (NEW_DRAFT,))
        self.finish_reasons = iter(finish_reasons) if finish_reasons is not None else None

    def complete_stream(self, *, user, **kwargs):
        self.messages.append(user)
        if self.finish_reasons is not None:
            self.last_finish_reason = next(self.finish_reasons)
        result = next(self.results)
        yield result() if callable(result) else result


class Checker:
    def __init__(self, *results):
        self.messages = []
        self.results = iter(results or (PASS,))

    def complete_json(self, *, user, **kwargs):
        self.messages.append(user)
        result = next(self.results)
        if isinstance(result, Exception):
            raise result
        return result() if callable(result) else result


def _block(result):
    started, release = Event(), Event()

    def run():
        started.set()
        assert release.wait(12)
        return result

    return run, started, release


def _path(chapter, suffix=""):
    return f"/api/v1/chapters/{chapter['id']}{suffix}"


def _get(client, headers, chapter, suffix=""):
    return client.get(_path(chapter, suffix), headers=headers).raise_for_status().json()


def _start_response(client, headers, chapter, suffix, payload=None):
    return client.post(
        _path(chapter, f"/v3/{suffix}"), headers={**headers, "If-Match": str(chapter["content_revision"])},
        json=payload or {},
    )


def _start(client, headers, chapter, suffix, payload=None):
    return _start_response(client, headers, chapter, suffix, payload).raise_for_status().json()


def _chapter(client, headers, *, prior_text=None):
    book = client.post("/api/v1/books", headers=headers, json={"title": "合成资料", "world_setting": "外墙向北。"}).raise_for_status().json()
    chapters_url = f"/api/v1/books/{book['id']}/chapters"
    if prior_text is not None:
        prior = client.post(chapters_url, headers=headers, json={"title": "较早定稿"}).raise_for_status().json()
        with database.SessionLocal() as db:
            row = db.get(Chapter, prior["id"])
            row.status = "finalized"
            row.draft_text = prior_text
            db.commit()
        client.post(chapters_url, headers=headers, json={"title": "中间草稿"}).raise_for_status()
    else:
        prior = None
    current = client.post(chapters_url, headers=headers, json={"title": "合成当前章", "user_prompt": "任务只到开窗。"}).raise_for_status().json()
    edited = client.patch(_path(current), headers=headers, json={"draft_text": "此前的人工正文。"}).raise_for_status().json()
    return edited, prior


def _override(client, *, reader=None, writer=None, checker=None):
    def forbidden():
        raise AssertionError("Unexpected provider invocation")

    for dependency, model in (
        (get_reader_client, reader), (get_writer_client, writer),
        (get_checker_client, checker),
    ):
        client.app.dependency_overrides[dependency] = (lambda model=model: model) if model else forbidden


def test_reader_writer_and_advisory_check_publish_one_current_draft(client, auth_headers, wait_for_terminal):
    chapter, _ = _chapter(client, auth_headers, prior_text="定稿原文从这个位置起。这里是原文尚未归档的结尾。")
    advisory = {"verdict": "violation", "issues": [{"kind": "boundary", "reason": "末段越过作者要求的开窗位置。"}]}
    blocked, started, release = _block(advisory)
    reader, writer, checker = Reader(), Writer("过短的第一次。", NEW_DRAFT), Checker(blocked)
    _override(client, reader=reader, writer=writer, checker=checker)

    assert _get(client, auth_headers, chapter, "/v3/background") == {"text": None, "stale": False}
    assert reader.messages == []
    absent = _start_response(client, auth_headers, chapter, "check/start")
    assert absent.status_code == 409 and absent.json()["detail"]["code"] == "reader_background_required"

    job = _start(client, auth_headers, chapter, "write")
    try:
        assert started.wait(10)
        checking = _get(client, auth_headers, chapter, "/job")
        assert checking["job_id"] == job["job_id"]
        assert checking["phase"] == "checking" and checking["checker_target"] == "visible_draft"
        assert checking["chapter"]["draft_text"] == NEW_DRAFT
        assert checking["chapter"]["content_revision"] > chapter["content_revision"]
        assert _get(client, auth_headers, chapter)["draft_text"] == NEW_DRAFT
        assert "memory_context" not in checking and checking["checker_result"] is None
        assert _get(client, auth_headers, chapter, "/v3/background") == {"text": BACKGROUND, "stale": False}
        assert len(reader.messages) == 1 and writer.messages[0] == writer.messages[1]
        message = reader.messages[0]
        assert message.index("定稿原文从这个位置起。这里是原文尚未归档的结尾。") < message.index("任务只到开窗。")
        assert "中间草稿" not in message
        assert BACKGROUND in writer.messages[0] and BACKGROUND in checker.messages[0]
        assert "过短的第一次" not in json.dumps(checking, ensure_ascii=False)
    finally:
        release.set()

    done = wait_for_terminal(client, chapter["id"], auth_headers)
    assert done["phase"] == "done" and done["outcome_current"] is True
    assert done["chapter"]["content_revision"] == checking["chapter"]["content_revision"]
    assert done["visible_checker_result"]["issues"] == advisory["issues"]
    assert done["visible_checker_result"]["verdict"] == "violation"
    rejected = _start_response(client, auth_headers, done["chapter"], "accept")
    assert rejected.status_code == 409
    accepted = _start(client, auth_headers, done["chapter"], "accept", {"override_checker": True})
    assert accepted["kind"] == "accept" and accepted["chapter"]["status"] == "finalized"
    assert accepted["chapter"]["draft_text"] == NEW_DRAFT


def test_writer_retries_truncated_or_unterminated_output_only_once(client, auth_headers, wait_for_terminal):
    chapter, _ = _chapter(client, auth_headers)
    writer = Writer(NEW_DRAFT, NEW_DRAFT, finish_reasons=["length", None])
    checker = Checker()
    _override(client, writer=writer, checker=checker)
    _start(client, auth_headers, chapter, "write")
    failed = wait_for_terminal(client, chapter["id"], auth_headers)
    assert failed["error_code"] == "writer_minimum_failed" and failed["attempt"] == 2
    assert failed["chapter"]["draft_text"] == chapter["draft_text"]
    assert failed["checker_result"] is None and failed["visible_checker_result"] is None
    assert failed["violations"][0]["code"] == "length_truncated"
    assert len(writer.messages) == 2 and writer.messages[0] == writer.messages[1]
    assert checker.messages == []


def test_v3_requires_revision_and_reports_reader_configuration_at_admission(client, auth_headers):
    chapter, _ = _chapter(client, auth_headers, prior_text="前文中有一条记录。")
    _override(client)

    def incompatible_reader():
        raise LLMConfigurationError("reader_thinking_not_supported", "reader")

    client.app.dependency_overrides[get_reader_client] = incompatible_reader
    missing = client.post(_path(chapter, "/v3/write"), headers=auth_headers, json={})
    assert missing.status_code == 428 and missing.json()["detail"]["code"] == "write_precondition_required"
    stale = client.post(_path(chapter, "/v3/write"), headers={**auth_headers, "If-Match": "0"}, json={})
    assert stale.status_code == 409 and stale.json()["detail"]["code"] == "write_conflict"
    for suffix in ("write", "background/refresh"):
        invalid = _start_response(client, auth_headers, chapter, suffix)
        assert invalid.status_code == 409 and invalid.json()["detail"]["code"] == "reader_thinking_not_supported"
    assert _get(client, auth_headers, chapter, "/job")["phase"] == "idle"


def test_checker_failure_keeps_promoted_draft_and_recheck_never_writes(client, auth_headers, wait_for_terminal):
    chapter, _ = _chapter(client, auth_headers)
    writer = Writer()
    checker = Checker(LLMError("private upstream material", code="llm_timeout", upstream_reason="SECRET_VALUE"), PASS)
    _override(client, writer=writer, checker=checker)
    _start(client, auth_headers, chapter, "write")
    failed = wait_for_terminal(client, chapter["id"], auth_headers)
    assert failed["phase"] == "failed" and failed["error_code"] == "llm_timeout"
    assert failed["chapter"]["draft_text"] == NEW_DRAFT and failed["checker_target"] == "visible_draft"
    assert failed["error_context"]["manuscript_state"] == "visible_draft_retained"
    assert failed["visible_checker_result"]["status"] == "unavailable"
    assert "private upstream material" not in str(failed) and "SECRET_VALUE" not in str(failed)

    check = _start(client, auth_headers, failed["chapter"], "check/start")
    assert check["kind"] == "check" and check["chapter"]["draft_text"] == NEW_DRAFT
    done = wait_for_terminal(client, chapter["id"], auth_headers)
    assert done["phase"] == "done" and done["visible_checker_result"]["verdict"] == "passed"
    assert len(writer.messages) == 1 and checker.messages[0] == checker.messages[1]


def test_reader_cache_refresh_staleness_and_private_capacity_error(client, auth_headers, wait_for_terminal):
    chapter, prior = _chapter(client, auth_headers, prior_text="第一版前文。")
    reader = Reader(BACKGROUND, LLMError("external secret body", code="llm_context_length_exceeded", status_code=413), "第二份背景。")
    _override(client, reader=reader, writer=Writer(), checker=Checker())
    revision = chapter["content_revision"]

    _start(client, auth_headers, chapter, "background/refresh")
    ready = wait_for_terminal(client, chapter["id"], auth_headers)
    assert ready["kind"] == "reader" and ready["phase"] == "done"
    assert ready["chapter"]["content_revision"] == revision
    assert "memory_context" not in ready
    assert _get(client, auth_headers, chapter, "/v3/background")["text"] == BACKGROUND

    # Advance the source manuscript through normal routes, then accept the new original.
    prior = _get(client, auth_headers, prior)
    changed = client.patch(_path(prior), headers=auth_headers, json={"draft_text": "第二版前文。"}).raise_for_status().json()
    _start(client, auth_headers, changed, "accept", {"override_checker": True, "allow_short_draft": True})
    assert _get(client, auth_headers, chapter, "/v3/background") == {"text": BACKGROUND, "stale": True}
    assert len(reader.messages) == 1

    _start(client, auth_headers, chapter, "background/refresh")
    failed = wait_for_terminal(client, chapter["id"], auth_headers)
    assert failed["error_code"] == "llm_context_length_exceeded" and "external secret body" not in str(failed)
    assert failed["chapter"]["content_revision"] == revision and len(reader.messages) == 2
    _start(client, auth_headers, chapter, "background/refresh")
    refreshed = wait_for_terminal(client, chapter["id"], auth_headers)
    assert refreshed["phase"] == "done" and refreshed["chapter"]["content_revision"] == revision
    assert _get(client, auth_headers, chapter, "/v3/background") == {"text": "第二份背景。", "stale": False}

    _start(client, auth_headers, chapter, "write")
    assert wait_for_terminal(client, chapter["id"], auth_headers)["phase"] == "done"
    assert len(reader.messages) == 3


def test_cancelled_checker_preserves_draft_and_late_cancel_leaves_new_owner(client, auth_headers, wait_for_terminal):
    chapter, _ = _chapter(client, auth_headers)
    first, first_started, first_release = _block(PASS)
    second, second_started, second_release = _block(PASS)
    _override(client, writer=Writer(), checker=Checker(first, second))
    job = _start(client, auth_headers, chapter, "write")
    first_thread = write_registry.get(chapter["id"]).thread
    try:
        assert first_started.wait(10)
        cancelled = client.post(_path(chapter, "/write/cancel"), headers=auth_headers, json={"job_id": job["job_id"]}).raise_for_status().json()
        assert cancelled["draft_text"] == NEW_DRAFT
        status = _get(client, auth_headers, chapter, "/job")
        assert status["phase"] == "cancelled" and status["checker_target"] == "visible_draft"
        assert status["chapter"]["content_revision"] == cancelled["content_revision"]
        check = _start(client, auth_headers, cancelled, "check/start")
        assert second_started.wait(10)
        client.post(_path(chapter, "/write/cancel"), headers=auth_headers, json={"job_id": job["job_id"]}).raise_for_status()
        live = _get(client, auth_headers, chapter, "/job")
        assert live["phase"] == "checking" and live["job_id"] == check["job_id"]
    finally:
        first_release.set()
        second_release.set()
        first_thread.join(timeout=10)
    assert wait_for_terminal(client, chapter["id"], auth_headers)["visible_checker_result"]["verdict"] == "passed"


def test_author_edit_wins_during_writer_without_waiting_for_model(client, auth_headers, wait_for_terminal):
    chapter, _ = _chapter(client, auth_headers)
    blocked, started, release = _block(NEW_DRAFT)
    checker = Checker()
    _override(client, writer=Writer(blocked), checker=checker)
    job = _start(client, auth_headers, chapter, "write")
    thread = write_registry.get(chapter["id"]).thread
    try:
        assert started.wait(10)
        current = _get(client, auth_headers, chapter)
        client.patch(
            _path(chapter), headers={**auth_headers, "If-Match": str(current["content_revision"])},
            json={"draft_text": "作者刚保存的正文。"},
        ).raise_for_status()
        assert thread.is_alive()
    finally:
        release.set()
        thread.join(timeout=10)
    status = wait_for_terminal(client, chapter["id"], auth_headers)
    assert status["job_id"] == job["job_id"] and status["phase"] == "cancelled"
    assert status["outcome_current"] is False and checker.messages == []
    assert _get(client, auth_headers, chapter)["draft_text"] == "作者刚保存的正文。"


def test_interrupted_checker_recovery_never_restores_old_prose(client, auth_headers, wait_for_terminal):
    chapter, _ = _chapter(client, auth_headers)
    blocked, started, release = _block(PASS)
    _override(client, writer=Writer(), checker=Checker(blocked))
    job = _start(client, auth_headers, chapter, "write")
    thread = write_registry.get(chapter["id"]).thread
    try:
        assert started.wait(10)
        with database.SessionLocal() as db:
            recover_interrupted_chapters(db)
        status = wait_for_terminal(client, chapter["id"], auth_headers)
        assert status["phase"] == "failed" and status["error_code"] == "interrupted"
        assert status["checker_target"] == "visible_draft" and status["chapter"]["draft_text"] == NEW_DRAFT
    finally:
        release.set()
        thread.join(timeout=10)
    with database.SessionLocal() as db:
        assert db.get(JobRun, job["job_id"]).error_code == "interrupted"


def test_duplicate_start_and_late_cancel_cannot_take_the_replacement(client, auth_headers, wait_for_terminal):
    chapter, _ = _chapter(client, auth_headers)
    old_text, entered, release = _block("先前模型的正文。" * 800)
    new_text, new_entered, new_release = _block(NEW_DRAFT)
    writer = Writer(old_text, new_text)
    checker = Checker()
    _override(client, writer=writer, checker=checker)
    first = _start(client, auth_headers, chapter, "write")
    old_job = write_registry.get(chapter["id"])
    try:
        assert entered.wait(10)
        latest = _get(client, auth_headers, chapter)
        duplicate = _start_response(client, auth_headers, latest, "write")
        assert duplicate.status_code == 409
        assert duplicate.json()["detail"]["code"] == "write_running"
        assert _get(client, auth_headers, chapter, "/job")["job_id"] == first["job_id"]

        replacement = _start(client, auth_headers, latest, "write", {"replace_draft": True})
        assert new_entered.wait(10)
        stale_cancel = client.post(_path(chapter, "/write/cancel"), headers=auth_headers, json={"job_id": first["job_id"]})
        assert stale_cancel.raise_for_status().json()["draft_text"] == chapter["draft_text"]
        assert _get(client, auth_headers, chapter, "/job")["job_id"] == replacement["job_id"]
        assert not write_registry.get(chapter["id"]).cancel_event.is_set()
        release.set()
        old_job.thread.join(10)
        assert not old_job.thread.is_alive()
        new_release.set()
        done = wait_for_terminal(client, chapter["id"], auth_headers)
        assert done["phase"] == "done" and done["job_id"] == replacement["job_id"]
        assert done["chapter"]["draft_text"] == NEW_DRAFT
        assert len(checker.messages) == 1
    finally:
        release.set()
        new_release.set()


def test_prior_reopen_during_writer_prevents_late_promotion(client, auth_headers, wait_for_terminal):
    chapter, prior = _chapter(client, auth_headers, prior_text="这是此前唯一的定稿。")
    output, entered, release = _block(NEW_DRAFT)
    reader, writer, checker = Reader(), Writer(output), Checker()
    _override(client, reader=reader, writer=writer, checker=checker)
    _start(client, auth_headers, chapter, "write")
    try:
        assert entered.wait(10)
        current_prior = _get(client, auth_headers, prior)
        newer = client.post(
            _path(prior, "/reopen"),
            headers={**auth_headers, "If-Match": str(current_prior["content_revision"])},
        ).raise_for_status().json()
        assert newer["status"] == "draft_ready" and newer["draft_text"] == current_prior["draft_text"]
    finally:
        release.set()
    failed = wait_for_terminal(client, chapter["id"], auth_headers)
    assert failed["phase"] == "failed" and failed["error_code"] == "production_input_changed"
    assert failed["chapter"]["draft_text"] == chapter["draft_text"]
    assert not checker.messages
