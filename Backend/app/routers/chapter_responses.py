"""Chapter read models, visible draft checks and job reconciliation."""

from __future__ import annotations

from sqlalchemy import select
from sqlalchemy.orm import Session

from app.models import Chapter, ChapterDraftCandidate, JobRun
from app.schemas.chapter import ChapterRead, WriteJobStatus
from app.services.checker_validation import CHECKER_REASON_MESSAGES
from app.services.production_context import _sha256, is_frozen_input_current
from app.services.write_jobs import TERMINAL_PHASES


def _chapter_read(chapter: Chapter) -> ChapterRead:
    return ChapterRead(
        id=chapter.id,
        book_id=chapter.book_id,
        index=chapter.index,
        title=chapter.title,
        user_prompt=chapter.user_prompt,
        target_word_count=chapter.target_word_count,
        author_note=chapter.author_note,
        chapter_style=chapter.author_note,
        draft_text=chapter.draft_text,
        status=chapter.status,
        source=chapter.source,
        created_at=chapter.created_at,
        updated_at=chapter.updated_at,
        content_revision=chapter.content_revision,
        character_links=[{"character_id": link.character_id} for link in chapter.character_links],
    )


def _public_error_context(value: object) -> dict:
    """Publish only recognized diagnostics from the current operation."""
    if not isinstance(value, dict):
        return {}
    public: dict = {}
    for key in ("agent_role", "model_name", "upstream_reason", "finish_reason", "block_reason"):
        item = value.get(key)
        if isinstance(item, str) and 0 < len(item) <= 200 and all(char.isprintable() for char in item):
            public[key] = item
    status = value.get("http_status")
    if type(status) is int and 100 <= status <= 599:
        public["http_status"] = status
    for key in ("failure_stage", "interrupted_phase"):
        stage = value.get(key)
        if isinstance(stage, str) and stage in {
            "preflight", "pending", "selecting_memory", "reading", "writing", "validating", "checking",
            "persisting", "unknown",
        }:
            public[key] = stage
    state = value.get("manuscript_state")
    if isinstance(state, str) and state in {"unchanged", "visible_draft_retained", "accepted", "unknown"}:
        public["manuscript_state"] = state
    reason = value.get("reason_code")
    if isinstance(reason, str) and reason in CHECKER_REASON_MESSAGES:
        public["reason_code"] = reason
    return public


def _job_status_from_run(chapter: Chapter, run: JobRun, checker_result: dict | None) -> WriteJobStatus:
    terminal = run.phase in TERMINAL_PHASES
    snapshot = run.input_snapshot if isinstance(run.input_snapshot, dict) else {}
    draft = snapshot.get("draft")
    visible = isinstance(draft, dict) and draft.get("source") == "chapter"
    current = run.chapter_write_generation == chapter.write_generation
    if visible:
        current = current and draft.get("sha256") == _sha256(chapter.draft_text)
    violations = [
        {key: item[key] for key in ("code", "message", "current_chars") if key in item}
        for item in run.violations or []
        if isinstance(item, dict) and item.get("code") in {"empty_body", "minimum_length", "length_truncated"}
    ]
    return WriteJobStatus(
        chapter_id=chapter.id, job_id=run.id, kind=run.kind, phase=run.phase, attempt=run.attempt,
        outcome_current=current if terminal or visible else None,
        chapter=_chapter_read(chapter) if terminal or visible else None,
        error_code=run.error_code, error_message=run.error_message, error_context=_public_error_context(run.error_context),
        violations=violations or None,
        visible_checker_result=checker_result if current or run.kind == "reader" else None,
        checker_target="visible_draft" if visible else None,
    )


def _current_candidate(db: Session, chapter: Chapter) -> ChapterDraftCandidate | None:
    return db.scalars(
        select(ChapterDraftCandidate)
        .where(ChapterDraftCandidate.chapter_id == chapter.id, ChapterDraftCandidate.is_current.is_(True))
        .order_by(ChapterDraftCandidate.created_at.desc(), ChapterDraftCandidate.id.desc())
    ).first()


def _visible_checker_result(db: Session, chapter: Chapter) -> dict | None:
    candidate = _current_candidate(db, chapter)
    if candidate is None or candidate.draft_text != chapter.draft_text:
        return None
    result = candidate.checker_result
    snapshot = candidate.checker_input_snapshot
    if not isinstance(result, dict) or not isinstance(snapshot, dict):
        return None
    fingerprint = snapshot.get("input_fingerprint")
    if (
        not fingerprint or candidate.bible_sha256 != _sha256(chapter.user_prompt)
        or not candidate.draft_fingerprint or result.get("draft_fingerprint") != candidate.draft_fingerprint
        or candidate.checker_input_fingerprint != fingerprint or result.get("input_fingerprint") != fingerprint
        or not candidate.latest_checker_attempt_id or result.get("check_attempt_id") != candidate.latest_checker_attempt_id
        or not is_frozen_input_current(db, chapter, snapshot)
    ):
        return None
    issues = result.get("issues")
    verdict = result.get("verdict")
    unavailable = result.get("status") == "unavailable"
    if not isinstance(issues, list):
        return None
    if unavailable:
        if issues:
            return None
    elif verdict not in ("passed", "suspect", "violation") or bool(issues) != (verdict != "passed"):
        return None
    if any(
        not isinstance(issue, dict)
        or not all(isinstance(issue.get(key), str) and issue[key].strip() for key in ("kind", "reason"))
        for issue in issues
    ):
        return None

    public = {
        "input_fingerprint": fingerprint,
        "draft_fingerprint": candidate.draft_fingerprint,
        "check_attempt_id": candidate.latest_checker_attempt_id,
        "issues": [{"kind": issue["kind"], "reason": issue["reason"]} for issue in issues],
    }
    if unavailable:
        public["status"] = "unavailable"
        public["error_context"] = _public_error_context(result.get("error_context"))
    else:
        public["verdict"] = verdict
    return public
