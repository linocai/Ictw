"""Version 3 Checker and direct-acceptance regressions using synthetic prose."""

import hashlib

import pytest
from sqlalchemy import select

import app.db as database
from app.llm.factory import get_checker_client
from app.models import Chapter, ChapterDraftCandidate, Character, JobRun
from app.models.entities import utc_now, uuid_str
from app.services.checker_v3 import check_visible
from app.services.checker_validation import CheckerValidationError
from app.services.context import draft_fingerprint
from app.services.production_context import _input_fingerprint, input_proof
from app.services.reader_context import make_snapshot, prepare_reader_input
from app.services.write_jobs import VISIBLE_DRAFT_PROTOCOL, WriteJob, write_registry


class _Checker:
    def __init__(self, response):
        self.response = response
        self.requests = []

    def complete_json(self, **kwargs):
        self.requests.append(kwargs)
        return self.response


def _make_chapter(client, headers, *, book_id=None, text="风吹过码头。", bible=""):
    if book_id is None:
        book = client.post("/api/v1/books", headers=headers, json={"title": "合成测试书", "world_setting": "测试城禁航"})
        book_id = book.raise_for_status().json()["id"]
    created = client.post(f"/api/v1/books/{book_id}/chapters", headers=headers,
                          json={"title": "回到渡口", "user_prompt": bible})
    chapter_id = created.raise_for_status().json()["id"]
    return client.patch(f"/api/v1/chapters/{chapter_id}", headers=headers,
                        json={"draft_text": text}).raise_for_status().json()


def _accept(client, headers, chapter, **body):
    return client.post(f"/api/v1/chapters/{chapter['id']}/v3/accept",
                       headers={**headers, "If-Match": str(chapter["content_revision"])}, json=body)


def _snapshot(db, chapter, background=None):
    key = prepare_reader_input(db, chapter)["key"]
    return make_snapshot(chapter, chapter.draft_text, key=key, background=background)


def _review(chapter_id, raw, *, background=None):
    with database.SessionLocal() as db:
        chapter = db.get(Chapter, chapter_id)
        snapshot = _snapshot(db, chapter, background)
        run_id = uuid_str()
        fingerprint = draft_fingerprint(chapter, chapter.draft_text)
        result = check_visible(_Checker(raw), "合成审稿人格", snapshot, chapter.draft_text)
        result.update(check_attempt_id=run_id, draft_fingerprint=fingerprint)
        candidate = ChapterDraftCandidate(
            chapter_id=chapter_id, attempt=1, is_current=True,
            draft_text=chapter.draft_text, non_whitespace_count=len(chapter.draft_text),
            checker_result=result, checker_input_snapshot=input_proof(snapshot),
            checker_input_fingerprint=snapshot["input_fingerprint"], latest_checker_attempt_id=run_id,
            draft_fingerprint=fingerprint, bible_sha256=hashlib.sha256(chapter.user_prompt.encode()).hexdigest(),
        )
        db.add(candidate)
        db.flush()
        db.add(JobRun(
            id=run_id, chapter_id=chapter_id, kind="check", phase="done", candidate_id=candidate.id,
            input_snapshot=input_proof(snapshot), input_fingerprint=snapshot["input_fingerprint"], checker_result=result,
            model_binding_snapshot={"protocol_version": VISIBLE_DRAFT_PROTOCOL},
            chapter_write_generation=chapter.write_generation, finished_at=utc_now(),
        ))
        db.commit()
        return result


def test_v3_checker_uses_reader_and_returns_natural_issues(client, auth_headers):
    chapter = _make_chapter(client, auth_headers, text="渡船启程。", bible="在准备登船时收束。")
    reason = "正文已经写到渡船启程，超出了 Bible 指定的准备登船落点。"
    checker = _Checker({"verdict": "violation", "issues": [{"kind": "ending_conflict", "reason": reason}]})
    with database.SessionLocal() as db:
        stored = db.get(Chapter, chapter["id"])
        snapshot = _snapshot(db, stored, "前章人物只走到堤岸。")
    result = check_visible(checker, "保留自定义审稿人格", snapshot, chapter["draft_text"])
    assert result == {
        "verdict": "violation", "issues": [{"kind": "ending_conflict", "reason": reason}],
        "input_fingerprint": snapshot["input_fingerprint"],
    }
    request = checker.requests[0]
    assert request["system"].startswith("保留自定义审稿人格")
    assert "测试城禁航" in request["user"]
    assert "前章人物只走到堤岸。" in request["user"]
    assert "在准备登船时收束。" in request["user"]
    assert "渡船启程。" in request["user"]
    assert "name_uses" not in request["schema"]["properties"]


@pytest.mark.parametrize(("response", "code"), [
    ({"verdict": "passed"}, "invalid_top_level"),
    ({"verdict": "violation", "issues": []}, "invalid_verdict_issues"),
    ({"verdict": "passed", "issues": [{"kind": "plot", "reason": "出现矛盾。"}]}, "invalid_verdict_issues"),
    ({"verdict": "suspect", "issues": [{"kind": "plot", "reason": "  "}]}, "invalid_issue_values"),
    ({"verdict": "violation", "issues": [{"kind": "missing_requirement", "reason": "遗漏一个要求。"}]}, "empty_bible_cited"),
    ({"verdict": "passed", "issues": [], "name_uses": [{"group_id": "g1", "classification": "ordinary_word", "reason": "普通词。"}]}, "invalid_top_level"),
])
def test_v3_checker_rejects_invalid_results(client, auth_headers, response, code):
    chapter = _make_chapter(client, auth_headers)
    with database.SessionLocal() as db:
        snapshot = _snapshot(db, db.get(Chapter, chapter["id"]))
    with pytest.raises(CheckerValidationError) as failure:
        check_visible(_Checker(response), "", snapshot, chapter["draft_text"])
    assert failure.value.reason_code == code


def test_v3_checker_only_needs_exact_visible_text_even_with_card_name(client, auth_headers):
    chapter = _make_chapter(client, auth_headers, text="夏天渐渐过去。")
    with database.SessionLocal() as db:
        db.add(Character(book_id=chapter["book_id"], name="夏天"))
        db.commit()
        snapshot = _snapshot(db, db.get(Chapter, chapter["id"]))
    checker = _Checker({"verdict": "passed", "issues": []})
    with pytest.raises(CheckerValidationError) as failure:
        check_visible(checker, "", snapshot, "另一份稿件。")
    assert failure.value.reason_code == "invalid_source_catalog"
    assert checker.requests == []
    assert check_visible(checker, "", snapshot, chapter["draft_text"])["verdict"] == "passed"
    assert set(checker.requests[0]["schema"]["properties"]) == {"verdict", "issues"}
    assert "待辨姓名" not in checker.requests[0]["user"]


@pytest.mark.parametrize("reviewed", [False, True])
@pytest.mark.parametrize("duplicate", [False, True])
def test_v3_unselected_and_duplicate_names_never_block_prose(client, auth_headers, reviewed, duplicate):
    chapter = _make_chapter(client, auth_headers, text="夜宵摊的老板娘给夏天添了水。", bible="夏天去吃夜宵。")
    with database.SessionLocal() as db:
        db.add(Character(book_id=chapter["book_id"], name="夏天"))
        if duplicate:
            db.add(Character(book_id=chapter["book_id"], name="夏天"))
        db.commit()

    if reviewed:
        _review(chapter["id"], {"verdict": "passed", "issues": []})
    accepted = _accept(client, auth_headers, chapter, override_checker=not reviewed, allow_short_draft=True)
    assert accepted.raise_for_status().json()["chapter"]["status"] == "finalized"


def test_v3_acceptance_is_conditional_and_rejects_empty_and_unconfirmed_short_drafts(client, auth_headers):
    empty = _make_chapter(client, auth_headers, text="  \n")
    url = f"/api/v1/chapters/{empty['id']}/v3/accept"
    missing = client.post(url, headers=auth_headers)
    assert missing.status_code == 428
    invalid = _accept(client, auth_headers, empty, override_checker=True, allow_short_draft=True)
    assert invalid.json()["detail"]["violations"][0]["code"] == "empty_body"
    edited = client.patch(f"/api/v1/chapters/{empty['id']}", headers=auth_headers,
                          json={"draft_text": "刚保存的短稿。"}).raise_for_status().json()
    stale = _accept(client, auth_headers, empty, override_checker=True, allow_short_draft=True)
    assert stale.json()["detail"]["code"] == "write_conflict"
    short = _accept(client, auth_headers, edited, override_checker=True)
    assert short.json()["detail"]["code"] == "short_draft_confirmation_required"
    unchecked = _accept(client, auth_headers, edited, allow_short_draft=True)
    assert unchecked.json()["detail"]["code"] == "checker_override_required"


def test_v3_current_review_expires_on_prior_raw_text_change(client, auth_headers):
    prior = _make_chapter(client, auth_headers)
    _accept(client, auth_headers, prior, override_checker=True, allow_short_draft=True).raise_for_status()
    current = _make_chapter(client, auth_headers, book_id=prior["book_id"])
    _review(current["id"], {"verdict": "passed", "issues": []}, background="前章写到码头。")
    with database.SessionLocal() as db:
        db.get(Chapter, prior["id"]).draft_text = "另一份前文定稿。"
        db.commit()
    reply = _accept(client, auth_headers, current, allow_short_draft=True)
    assert reply.json()["detail"]["code"] == "checker_override_required"


def test_v3_can_recheck_current_prose_after_an_invalid_review(client, auth_headers, wait_for_terminal):
    chapter = _make_chapter(client, auth_headers)
    chapter_id = chapter["id"]
    route = f"/api/v1/chapters/{chapter_id}/v3/check/start"
    headers = {**auth_headers, "If-Match": str(chapter["content_revision"])}
    invalid = _Checker({"verdict": "passed"})
    client.app.dependency_overrides[get_checker_client] = lambda: invalid
    client.post(route, headers=headers).raise_for_status()
    failed = wait_for_terminal(client, chapter_id, auth_headers)
    assert (failed["phase"], failed["checker_target"], failed["error_code"]) == (
        "failed", "visible_draft", "checker_invalid_response",
    )
    assert failed["chapter"]["draft_text"] == chapter["draft_text"]
    denied = _accept(client, auth_headers, chapter, allow_short_draft=True)
    assert denied.json()["detail"]["code"] == "checker_override_required"

    valid = _Checker({"verdict": "passed", "issues": []})
    client.app.dependency_overrides[get_checker_client] = lambda: valid
    client.post(route, headers=headers).raise_for_status()
    done = wait_for_terminal(client, chapter_id, auth_headers)
    assert done["phase"] == "done" and done["visible_checker_result"]["verdict"] == "passed"
    finalized = _accept(client, auth_headers, chapter, allow_short_draft=True).raise_for_status().json()
    assert finalized["chapter"]["status"] == "finalized"
    assert len(invalid.requests) == len(valid.requests) == 1


def test_v3_accepts_current_advised_draft_without_a_model_call(client, auth_headers):
    chapter = _make_chapter(client, auth_headers)
    _review(chapter["id"], {"verdict": "suspect", "issues": [{"kind": "plot", "reason": "本章疑似提前离港。"}]})

    def forbidden_model():
        pytest.fail("Direct acceptance must not call a model")

    client.app.dependency_overrides[get_checker_client] = forbidden_model
    denied = _accept(client, auth_headers, chapter, allow_short_draft=True)
    assert denied.json()["detail"]["code"] == "checker_override_required"
    result = _accept(client, auth_headers, chapter, override_checker=True,
                     allow_short_draft=True).raise_for_status().json()
    assert (result["phase"], result["kind"], result["chapter"]["status"]) == ("done", "accept", "finalized")
    assert "archive" not in result["chapter"]
    assert result["chapter"]["draft_text"] == chapter["draft_text"]
    job = client.get(f"/api/v1/chapters/{chapter['id']}/job", headers=auth_headers).raise_for_status().json()
    assert (job["job_id"], job["phase"], job["outcome_current"]) == (result["job_id"], "done", True)
    with database.SessionLocal() as db:
        row = db.get(Chapter, chapter["id"])
        assert row.status == "finalized"
        assert db.scalars(select(JobRun.kind).where(JobRun.chapter_id == row.id).order_by(JobRun.created_at)).all() == ["check", "accept"]


def test_v3_live_job_keeps_acceptance_from_racing(client, auth_headers):
    chapter = _make_chapter(client, auth_headers)
    job = WriteJob(chapter_id=chapter["id"], job_id=uuid_str(), kind="check")
    write_registry.reserve(job)
    try:
        rejected = _accept(client, auth_headers, chapter, override_checker=True, allow_short_draft=True)
    finally:
        job.mark_terminal("cancelled")
    assert rejected.json()["detail"]["code"] == "write_running"
    _accept(client, auth_headers, chapter, override_checker=True, allow_short_draft=True).raise_for_status()


def test_legacy_hidden_candidate_cannot_replace_current_v3_draft(client, auth_headers):
    chapter = _make_chapter(client, auth_headers)
    chapter_id = chapter["id"]
    _review(chapter_id, {"verdict": "passed", "issues": []})
    private_text = "合成旧候选正文。" * 700
    with database.SessionLocal() as db:
        row = db.get(Chapter, chapter_id)
        snapshot = {
            "protocol_version": "production-input-v3",
            "draft": {"source": "candidate"},
            "input_fingerprint": "synthetic-legacy-fingerprint",
        }
        source = JobRun(
            chapter_id=chapter_id, kind="write", phase="failed", error_code="checker_invalid_response",
            checker_result={"status": "unavailable"}, input_snapshot=snapshot,
            input_fingerprint=snapshot["input_fingerprint"], chapter_write_generation=row.write_generation,
        )
        db.add(source)
        db.flush()
        candidate = ChapterDraftCandidate(
            chapter_id=chapter_id, job_id=source.id, attempt=2, draft_text=private_text,
            non_whitespace_count=len(private_text), is_current=False,
            checker_input_snapshot=snapshot, checker_input_fingerprint=snapshot["input_fingerprint"],
            latest_checker_attempt_id=source.id, draft_fingerprint=draft_fingerprint(row, private_text),
        )
        db.add(candidate)
        db.flush()
        source.candidate_id = candidate.id
        source_id = source.id
        db.commit()
    rejected = client.post(f"/api/v1/chapters/{chapter_id}/checker/retry", headers=auth_headers,
                           json={"source_job_id": source_id})
    assert rejected.status_code == 404
    assert private_text not in rejected.text
    current = client.get(f"/api/v1/chapters/{chapter_id}", headers=auth_headers).raise_for_status().json()
    assert current["draft_text"] == chapter["draft_text"]

@pytest.mark.parametrize(("method", "suffix"), [
    ("GET", "production-readiness"), ("POST", "write"), ("POST", "check"),
    ("POST", "check/start"), ("POST", "checker/retry"), ("POST", "accept"),
    ("POST", "archive/retry"),
])
def test_retired_chapter_operations_are_unavailable(client, auth_headers, method, suffix):
    chapter = _make_chapter(client, auth_headers)
    reply = client.request(method, f"/api/v1/chapters/{chapter['id']}/{suffix}", headers=auth_headers)
    assert reply.status_code == 404


def test_build81_frozen_review_can_still_be_used_after_upgrade(client, auth_headers):
    chapter = _make_chapter(client, auth_headers, bible="停在渡口。")
    result = _review(chapter["id"], {"verdict": "passed", "issues": []})
    with database.SessionLocal() as db:
        row = db.get(Chapter, chapter["id"])
        candidate = db.scalars(select(ChapterDraftCandidate)).one()
        run = db.get(JobRun, result["check_attempt_id"])
        snapshot = {
            "protocol_version": VISIBLE_DRAFT_PROTOCOL,
            "chapter": {"id": row.id, "index": row.index, "title": row.title},
            "draft": {"sha256": hashlib.sha256(row.draft_text.encode()).hexdigest(), "source": "chapter"},
            "bible": row.user_prompt,
            "world": row.book.world_setting,
            "selected_characters": [],
            "reference_context": "Build81 合成上下文",
            "reader_key": prepare_reader_input(db, row)["key"],
            "reader_background": "",
            "source_catalog": [],
        }
        fingerprint = snapshot["input_fingerprint"] = _input_fingerprint(snapshot)
        checker_result = {**result, "input_fingerprint": fingerprint}
        candidate.checker_input_snapshot = run.input_snapshot = snapshot
        candidate.checker_input_fingerprint = run.input_fingerprint = fingerprint
        candidate.checker_result = run.checker_result = checker_result
        db.commit()
    visible = client.get(f"/api/v1/chapters/{chapter['id']}/job", headers=auth_headers).raise_for_status().json()
    assert visible["visible_checker_result"]["verdict"] == "passed"
    assert _accept(client, auth_headers, chapter, allow_short_draft=True).raise_for_status().json()["chapter"]["status"] == "finalized"
