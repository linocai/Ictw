"""Deterministic validation of the visible draft's Checker result."""

from __future__ import annotations

from typing import Any


CHECKER_REASON_MESSAGES = {
    "invalid_protocol": "审稿返回的数据格式无效，尚未形成审稿结论",
    "invalid_top_level": "审稿缺少有效结论或问题列表",
    "invalid_issue_fields": "审稿的问题记录字段不符合协议",
    "invalid_issue_values": "审稿的问题记录缺少有效类型或理由",
    "invalid_verdict_issues": "审稿结论与所列问题自相矛盾",
    "empty_bible_cited": "本章 Bible 为空，不能据此报告遗漏或顺序问题",
    "invalid_source_catalog": "审稿参考资料异常，请重新检查",
    "invalid_response": "审稿返回的数据无法解析",
}


class CheckerValidationError(ValueError):
    def __init__(self, message: str, *, reason_code: str) -> None:
        super().__init__(message)
        self.reason_code = reason_code


def validate_visible_checker_result(raw: Any, snapshot: dict[str, Any]) -> dict[str, Any]:
    """Validate the story review before publishing a conclusion."""
    if not isinstance(raw, dict) or set(raw) != {"verdict", "issues"}:
        raise CheckerValidationError("审稿返回字段不符合协议", reason_code="invalid_top_level")
    verdict = raw["verdict"]
    issues = raw["issues"]
    if (
        not isinstance(verdict, str) or verdict not in {"passed", "suspect", "violation"}
        or not isinstance(issues, list)
    ):
        raise CheckerValidationError("审稿结论或问题列表无效", reason_code="invalid_top_level")

    checked_issues: list[dict[str, str]] = []
    bible_empty = not snapshot["bible"].strip()
    for issue in issues:
        if not isinstance(issue, dict) or set(issue) != {"kind", "reason"}:
            raise CheckerValidationError("审稿问题字段不符合协议", reason_code="invalid_issue_fields")
        if any(not isinstance(value, str) or not value.strip() for value in issue.values()):
            raise CheckerValidationError("审稿问题缺少类型或理由", reason_code="invalid_issue_values")
        kind = issue["kind"].strip()
        if bible_empty and kind in {"missing_requirement", "required_order_conflict"}:
            raise CheckerValidationError("空 Bible 不产生剧情要求", reason_code="empty_bible_cited")
        checked_issues.append({"kind": kind, "reason": issue["reason"].strip()})
    if verdict == "passed" and checked_issues:
        raise CheckerValidationError("passed 不能携带 issue", reason_code="invalid_verdict_issues")

    if verdict != "passed" and not checked_issues:
        raise CheckerValidationError("suspect 或 violation 必须携带 issue", reason_code="invalid_verdict_issues")

    return {
        "verdict": verdict,
        "issues": checked_issues,
        "input_fingerprint": snapshot["input_fingerprint"],
    }


def checker_failure_message(exc: Exception) -> str:
    """Public copy is specific but never includes private candidate evidence."""
    reason = exc.reason_code if isinstance(exc, CheckerValidationError) else "invalid_response"
    return CHECKER_REASON_MESSAGES.get(reason, CHECKER_REASON_MESSAGES["invalid_protocol"])
