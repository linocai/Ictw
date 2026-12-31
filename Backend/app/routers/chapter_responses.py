"""Chapter read models, candidate visibility and job reconciliation."""

from __future__ import annotations

import hashlib

from sqlalchemy import select
from sqlalchemy.orm import Session, object_session

from app.models import Chapter, ChapterArchiveRevision, ChapterDraftCandidate, JobRun
from app.schemas.chapter import ChapterRead, WriteJobStatus
from app.services.archive_v2 import (
    archive_validation_message,
    archive_input_fingerprint,
    archive_read_model,
)
from app.services.checker_validation import public_context_limitations
from app.services.context import draft_fingerprint
from app.services.write_jobs import VISIBLE_DRAFT_PROTOCOL, is_visible_draft_run


def _chapter_read(chapter: Chapter) -> ChapterRead:
    note = chapter.author_note
    canonical_summary = chapter.long_summary.strip()
    session = object_session(chapter)
    return ChapterRead(
        id=chapter.id,
        book_id=chapter.book_id,
        index=chapter.index,
        title=chapter.title,
        user_prompt=chapter.user_prompt,
        target_word_count=chapter.target_word_count,
        author_note=note,
        chapter_style=note,
        draft_text=chapter.draft_text,
        # summary is a deprecated response mirror for old App builds.
        summary=canonical_summary,
        headline=chapter.headline,
        long_summary=canonical_summary,
        state_changes=list(chapter.state_changes or []),
        unresolved_items=list(chapter.unresolved_items or []),
        atomic_memories=list(chapter.atomic_memories or []),
        exempted_character_names=list(chapter.exempted_character_names or []),
        status=chapter.status,
        source=chapter.source,
        created_at=chapter.created_at,
        updated_at=chapter.updated_at,
        content_revision=chapter.content_revision,
        character_links=[{"character_id": link.character_id, "chapter_note": ""} for link in chapter.character_links],
        archive=archive_read_model(session, chapter) if session is not None else None,
    )


def _redacted_checker_result(result: dict | None) -> dict | None:
    """Strip verbatim excerpts from the JobRun's Checker record before it ships.

    On rejection the visible chapter is rolled back to its baseline, so this
    record describes a candidate the author never saw. `kind` and `reason`
    explain the verdict; `draft_evidence` quotes the rejected candidate and
    `bible_evidence` quotes the Bible passage it was matched against. The full
    record stays on the server (`chapter_draft_candidates`, `job_runs`) as the
    audit trail the contract asks for. `visible_checker_result` is not routed
    through here: it is only produced when the candidate text equals the text
    currently in the editor, so its evidence is the author's own.
    """
    if not isinstance(result, dict):
        return result
    redacted = dict(result)
    issues = result.get("issues")
    if isinstance(issues, list):
        redacted["issues"] = [
            {key: issue[key] for key in ("kind", "reason") if key in issue}
            if isinstance(issue, dict)
            else issue
            for issue in issues
        ]
    # ``name_uses`` necessarily contains candidate evidence.  A rejected
    # candidate is private, so no classification row may leave the backend.
    redacted.pop("name_uses", None)
    redacted.pop("identity_issues", None)
    redacted.pop("_validation_diagnostics", None)
    if "error_context" in redacted:
        redacted["error_context"] = _public_error_context(redacted["error_context"])
    return redacted


def _public_visible_checker_result(result: dict | None) -> dict | None:
    """Keep private protocol diagnostics out of a visible-draft response."""
    if not isinstance(result, dict):
        return result
    public = dict(result)
    public.pop("_validation_diagnostics", None)
    if "error_context" in public:
        public["error_context"] = _public_error_context(public["error_context"])
    return public


def _public_error_context(value: object) -> dict:
    """Explicit wire allowlist; stored diagnostics and unknown upstream keys stay private."""
    from app.services.checker_validation import CHECKER_REASON_MESSAGES

    if not isinstance(value, dict):
        return {}
    public: dict = {}
    simple = {"agent_role", "model_name", "upstream_reason", "finish_reason", "block_reason", "completion_warning"}
    for key in simple:
        item = value.get(key)
        if isinstance(item, str) and 0 < len(item) <= 200 and all(char.isprintable() for char in item):
            public[key] = item
    for key in ("http_status", "dropped_state_components"):
        item = value.get(key)
        if type(item) is int and 0 <= item <= 10_000:
            public[key] = item
    stage = value.get("failure_stage")
    if isinstance(stage, str) and stage in {"preflight", "selecting_memory", "writing", "validating", "checking", "accepting", "extracting", "persisting", "unknown"}:
        public["failure_stage"] = stage
    interrupted = value.get("interrupted_phase")
    if isinstance(interrupted, str) and interrupted in {"pending", "selecting_memory", "writing", "validating", "checking", "extracting"}:
        public["interrupted_phase"] = interrupted
    state = value.get("manuscript_state")
    if isinstance(state, str) and state in {"unchanged", "generated_candidate_retained", "visible_draft_retained", "accepted", "unknown"}:
        public["manuscript_state"] = state
    reason = value.get("reason_code")
    if isinstance(reason, str) and reason in CHECKER_REASON_MESSAGES:
        public["reason_code"] = reason
    request_id = value.get("request_id")
    if isinstance(request_id, str) and len(request_id) == 36 and all(c in "0123456789abcdefABCDEF-" for c in request_id):
        public["request_id"] = request_id
    return public


_CHECKER_RETRYABLE_CODES = frozenset({
    "checker_invalid_response", "llm_timeout", "llm_transport", "llm_rate_limited",
    "llm_upstream_unavailable", "llm_upstream_rejected", "llm_upstream_error",
    "llm_content_blocked", "llm_output_truncated", "llm_empty_candidate", "llm_invalid_response",
    "checker_retry_start_failed", "checker_retry_failed",
})


def _is_retryable_checker_attempt(run: JobRun) -> bool:
    """Whether this *latest* Checker attempt may be retried on its candidate.

    A retained Writer candidate may have several Checker attempts.  The old
    Writer fault is only historical after a later check concludes.  Startup
    recovery deliberately leaves an interrupted checking attempt retryable so
    that it does not strand a private candidate after process restart.
    """
    if run.phase != "failed":
        return False
    if run.error_code == "interrupted":
        context = run.error_context if isinstance(run.error_context, dict) else {}
        return run.kind == "check" or context.get("interrupted_phase") == "checking"
    result = run.checker_result if isinstance(run.checker_result, dict) else {}
    return run.error_code in _CHECKER_RETRYABLE_CODES and result.get("status") == "unavailable"


def _retry_source_and_latest_attempt(
    db: Session, run: JobRun,
) -> tuple[JobRun | None, ChapterDraftCandidate | None, JobRun | None]:
    """Resolve an immutable Writer source and its candidate's latest attempt."""
    source = run
    if run.kind == "check" and run.parent_job_id:
        source = db.get(JobRun, run.parent_job_id)
    if source is None or source.kind != "write" or not source.candidate_id:
        return None, None, None
    candidate = db.get(ChapterDraftCandidate, source.candidate_id)
    if candidate is None or candidate.job_id != source.id or not candidate.latest_checker_attempt_id:
        return source, candidate, None
    latest = db.get(JobRun, candidate.latest_checker_attempt_id)
    if (
        latest is None
        or latest.chapter_id != source.chapter_id
        or latest.candidate_id != candidate.id
        or (latest.id != source.id and latest.parent_job_id != source.id)
    ):
        return source, candidate, None
    return source, candidate, latest


def _candidate_checker_input_current(
    db: Session, chapter: Chapter, candidate: ChapterDraftCandidate, latest: JobRun,
) -> bool:
    """One eligibility proof for both the retry button and the retry endpoint."""
    from app.services.production_context import is_frozen_input_current
    snapshot = latest.input_snapshot
    if (chapter.status == "finalized"
            or candidate.chapter_id != chapter.id or latest.chapter_id != chapter.id
            or latest.chapter_write_generation != chapter.write_generation
            or candidate.deterministic_violations or not isinstance(snapshot, dict)
            or snapshot.get("protocol_version") == VISIBLE_DRAFT_PROTOCOL):
        return False
    visible = _current_candidate(db, chapter)
    if visible is not None and visible.checker_input_snapshot.get("protocol_version") == VISIBLE_DRAFT_PROTOCOL:
        return False
    draft = snapshot.get("draft")
    return bool(
        isinstance(draft, dict)
        and draft.get("source") == "candidate"
        and candidate.checker_input_snapshot == snapshot
        and candidate.checker_input_fingerprint == snapshot.get("input_fingerprint")
        and hashlib.sha256(candidate.draft_text.encode()).hexdigest() == draft.get("sha256")
        and is_frozen_input_current(db, chapter, snapshot)
    )


def _check_outcome_is_current(db: Session, chapter: Chapter, run: JobRun) -> bool:
    """Prove a terminal manual/retry Checker result still belongs to this draft."""
    if run.phase == "cancelled" or run.error_code == "checker_input_changed" or not run.candidate_id:
        return False
    candidate = db.get(ChapterDraftCandidate, run.candidate_id)
    snapshot = run.input_snapshot
    if (
        candidate is None
        or not isinstance(snapshot, dict)
        or candidate.latest_checker_attempt_id != run.id
        or candidate.checker_input_snapshot != snapshot
        or candidate.checker_input_fingerprint != snapshot.get("input_fingerprint")
        or run.input_fingerprint != snapshot.get("input_fingerprint")
        or hashlib.sha256(candidate.draft_text.encode()).hexdigest() != snapshot.get("draft", {}).get("sha256")
    ):
        return False
    if run.chapter_write_generation is not None and run.chapter_write_generation != chapter.write_generation:
        return False
    from app.services.production_context import is_frozen_input_current

    return is_frozen_input_current(db, chapter, snapshot)


def _write_outcome_is_current(db: Session, chapter: Chapter, run: JobRun) -> bool:
    """Use the frozen Writer/Checker proof when a terminal run has one."""
    if run.error_code in {"chapter_changed", "checker_input_changed"}:
        return False
    if run.chapter_write_generation != chapter.write_generation:
        return False
    snapshot = run.input_snapshot
    if not isinstance(snapshot, dict) or snapshot.get("draft", {}).get("source") != "candidate" or not run.candidate_id:
        # Early Writer failures have no bound candidate snapshot. Generation
        # remains their only authoritative currentness proof.
        return True
    candidate = db.get(ChapterDraftCandidate, run.candidate_id)
    if (
        candidate is None
        or candidate.checker_input_snapshot != snapshot
        or candidate.checker_input_fingerprint != snapshot.get("input_fingerprint")
        or hashlib.sha256(candidate.draft_text.encode()).hexdigest() != snapshot.get("draft", {}).get("sha256")
    ):
        return False
    from app.services.production_context import is_frozen_input_current

    return is_frozen_input_current(db, chapter, snapshot)


def _extract_outcome_is_current(db: Session, chapter: Chapter, run: JobRun) -> bool:
    """Prove an archive outcome belongs to the still-accepted chapter input.

    A terminal Extractor run and its chapter update flush in the same commit,
    but SQLAlchemy's ``onupdate`` timestamp can be a few microseconds later
    than the explicit ``finished_at`` assignment.  Timestamp ordering thus
    incorrectly hid a current failed archive (and the retained Checker pass)
    immediately after acceptance.  The immutable revision input fingerprint
    is the actual proof used by archive retry and is not susceptible to that
    flush ordering.
    """
    if not run.archive_revision_id or chapter.status != "finalized":
        return False
    revision = db.get(ChapterArchiveRevision, run.archive_revision_id)
    return bool(
        revision is not None
        and revision.chapter_id == chapter.id
        and revision.input_fingerprint
        == archive_input_fingerprint(chapter, contract_version=revision.contract_version)
    )


def _visible_draft_job_status(chapter: Chapter, run: JobRun, checker_result: dict | None) -> WriteJobStatus:
    terminal = run.phase in {"done", "failed", "cancelled"}
    snapshot = run.input_snapshot if isinstance(run.input_snapshot, dict) else {}
    draft = snapshot.get("draft") or {}
    target = "visible_draft" if draft.get("source") == "chapter" else None
    current = run.chapter_write_generation == chapter.write_generation
    if target:
        current = current and draft.get("sha256") == hashlib.sha256(chapter.draft_text.encode()).hexdigest()
    violations = [
        {key: item[key] for key in ("code", "message", "current_chars") if key in item}
        for item in run.violations or []
        if isinstance(item, dict) and item.get("code") in {"empty_body", "minimum_length", "length_truncated"}
    ]
    return WriteJobStatus(
        chapter_id=chapter.id, job_id=run.id, kind=run.kind, phase=run.phase, attempt=run.attempt,
        outcome_current=current if terminal or target else None,
        chapter=_chapter_read(chapter) if terminal or target else None,
        error_code=run.error_code, error_message=run.error_message, error_context=_public_error_context(run.error_context),
        violations=violations or None,
        visible_checker_result=checker_result if current or run.kind == "reader" else None,
        checker_target=target,
    )


def _job_status_from_run(
    chapter: Chapter,
    run: JobRun,
    visible_checker_result: dict | None = None,
    db: Session | None = None,
) -> WriteJobStatus:
    if is_visible_draft_run(run):
        return _visible_draft_job_status(chapter, run, visible_checker_result)
    outcome_current = None
    if run.phase in {"done", "failed", "cancelled"}:
        if run.kind == "write" and run.chapter_write_generation is not None:
            outcome_current = _write_outcome_is_current(db, chapter, run) if db is not None else False
        elif run.kind == "check":
            outcome_current = _check_outcome_is_current(db, chapter, run) if db is not None else False
        elif run.kind == "extract" and db is not None:
            outcome_current = _extract_outcome_is_current(db, chapter, run)
        else:
            outcome_current = run.finished_at is not None and run.finished_at >= chapter.updated_at
    status_out = WriteJobStatus(
        chapter_id=chapter.id,
        job_id=run.id,
        outcome_current=outcome_current,
        kind=run.kind,
        phase=run.phase,
        attempt=run.attempt,
        error_code=run.error_code,
        error_message=archive_validation_message(run.error_message) if run.error_code == "archive_validation_failed" else run.error_message,
        error_context=_public_error_context(run.error_context),
        violations=run.violations,
        memory_context=run.memory_context,
        checker_result=_redacted_checker_result(run.checker_result),
        visible_checker_result=visible_checker_result,
        checker_target=_checker_target(run),
    )
    if isinstance(status_out.checker_result, dict):
        checker = dict(status_out.checker_result)
        checker["context_limitations"] = public_context_limitations(run.context_limitations)
        status_out.checker_result = checker
    if isinstance(status_out.memory_context, dict):
        memory_context = dict(status_out.memory_context)
        if "context_limitations" in memory_context:
            memory_context["context_limitations"] = public_context_limitations(memory_context["context_limitations"])
        status_out.memory_context = memory_context
    if db is not None:
        source, candidate, latest = _retry_source_and_latest_attempt(db, run)
        status_out.can_retry_checker = bool(
            source is not None
            and candidate is not None
            and not candidate.deterministic_violations
            and latest is not None
            and _is_retryable_checker_attempt(latest)
            and _candidate_checker_input_current(db, chapter, candidate, latest)
        )
        status_out.checker_source_job_id = source.id if source is not None and status_out.can_retry_checker else None
    if run.phase == "done":
        status_out.chapter = _chapter_read(chapter)
        status_out.updated_character_ids = run.updated_character_ids
        status_out.added_event_ids = run.added_event_ids
    return status_out


def _checker_target(run: JobRun) -> str | None:
    if run.kind != "check":
        return None
    snapshot = run.input_snapshot if isinstance(run.input_snapshot, dict) else {}
    draft = snapshot.get("draft") if isinstance(snapshot.get("draft"), dict) else {}
    if draft.get("source") == "chapter":
        return "visible_draft"
    if draft.get("source") == "candidate":
        return "generated_candidate"
    return None


def _checker_reason_from_run(run: JobRun | None) -> str | None:
    """Read only a stable reason from the latest failed attempt, never prose."""
    if run is None or run.phase != "failed":
        return None
    context = run.error_context if isinstance(run.error_context, dict) else {}
    reason = context.get("reason_code")
    if not isinstance(reason, str):
        checker = run.checker_result if isinstance(run.checker_result, dict) else {}
        diagnostics = checker.get("_validation_diagnostics")
        reason = diagnostics.get("reason_code") if isinstance(diagnostics, dict) else None
    from app.services.checker_validation import CHECKER_REASON_MESSAGES
    if isinstance(reason, str) and reason in CHECKER_REASON_MESSAGES:
        return reason
    return "invalid_protocol" if run.error_code == "checker_invalid_response" else None


def _visible_checker_retry_reason(
    db: Session, chapter: Chapter, candidate: ChapterDraftCandidate | None, snapshot: dict,
) -> str | None:
    if candidate is None or not _candidate_matches_visible_draft(chapter, candidate, chapter.draft_text):
        return None
    latest = db.get(JobRun, candidate.latest_checker_attempt_id) if candidate.latest_checker_attempt_id else None
    if (
        latest is None or latest.kind != "check" or latest.chapter_id != chapter.id
        or latest.candidate_id != candidate.id or latest.parent_job_id is not None
        or latest.input_snapshot != snapshot
        or latest.input_fingerprint != snapshot.get("input_fingerprint")
    ):
        return None
    return _checker_reason_from_run(latest)


def _candidate_fingerprint(chapter: Chapter, candidate: ChapterDraftCandidate) -> str:
    return draft_fingerprint(chapter, candidate.draft_text)


def _candidate_matches_visible_draft(
    chapter: Chapter,
    candidate: ChapterDraftCandidate | None,
    draft_text: str,
) -> bool:
    """Whether this holder still represents the exact visible-check input."""
    return bool(
        candidate is not None
        and candidate.draft_text == draft_text
        and candidate.bible_sha256 == hashlib.sha256(chapter.user_prompt.encode()).hexdigest()
        and candidate.draft_fingerprint == draft_fingerprint(chapter, draft_text)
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
    result = candidate.checker_result or {}
    snapshot = candidate.checker_input_snapshot
    if not isinstance(snapshot, dict):
        return None
    # v4 uses original history and fixed cards. A legacy archive's dynamic
    # field projection can change without changing this review's input.
    v3 = snapshot.get("protocol_version") == VISIBLE_DRAFT_PROTOCOL
    fingerprint = candidate.draft_fingerprint if v3 else _candidate_fingerprint(chapter, candidate)
    if (
        not fingerprint or candidate.bible_sha256 != hashlib.sha256(chapter.user_prompt.encode()).hexdigest()
        or candidate.draft_fingerprint != fingerprint
        or result.get("draft_fingerprint") != fingerprint
        or candidate.checker_input_fingerprint != snapshot.get("input_fingerprint")
        or result.get("input_fingerprint") != snapshot.get("input_fingerprint")
        or result.get("check_attempt_id") != candidate.latest_checker_attempt_id
        or hashlib.sha256(candidate.draft_text.encode()).hexdigest() != snapshot.get("draft", {}).get("sha256")
    ):
        return None
    from app.services.production_context import is_frozen_input_current

    if not is_frozen_input_current(db, chapter, snapshot):
        return None
    return _public_visible_checker_result(result)
