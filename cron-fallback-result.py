#!/usr/bin/env python3
"""Classify a Sofra sweep response without logging its body."""

import json
import sys


MAIL_COUNTS = {
    "trial-warnings": ("considered", "founderNotices", "payerWarnings"),
    "go-live": ("considered", "announced"),
}
MAIL_FAILURES = {
    "trial-warnings": ("error", "sendFailed", "noFounderInbox", "noRecipient"),
    "go-live": ("sendFailed", "noRecipient"),
}
BACKUP_REFUSALS = {
    "registryUnavailable": "registry-unavailable",
    "noFounderInbox": "founder-inbox-missing",
    "sendFailed": "alert-send-failed",
}
BACKUP_MAIL_DECISIONS = ("new", "changed", "reminder", "recovered")


def is_count(value):
    return type(value) is int and value >= 0


def has_counts(result, keys):
    return isinstance(result, dict) and all(is_count(result.get(key)) for key in keys)


def classify_backup(result):
    if not has_counts(result, ("concerns", "quietBoxes", "watched")):
        return "invalid-response"
    if result.get("level") not in ("unknown", "none", "warn", "critical"):
        return "invalid-response"
    if "skipped" in result:
        reason = result["skipped"]
        if not isinstance(reason, str):
            return "invalid-response"
        return BACKUP_REFUSALS.get(reason, "alert-suppressed")
    emailed = result.get("emailed")
    decision = result.get("decision")
    if decision in ("healthy", "unchanged") and emailed is False:
        return "completed"
    if decision in BACKUP_MAIL_DECISIONS:
        return "completed" if emailed is True else "alert-unconfirmed"
    return "invalid-response"


def classify_retention(result):
    if result.get("enabled") is False:
        return "disabled"
    if result.get("enabled") is True and has_counts(
        result.get("deleted"), ("inviteTokens", "auditLogs", "rejectedApplications")
    ):
        return "completed"
    return "invalid-response"


def classify(sweep, result):
    if not isinstance(result, dict):
        return "invalid-response"
    if sweep == "backup-alerts":
        return classify_backup(result)
    if sweep == "retention":
        return classify_retention(result)
    if sweep not in MAIL_COUNTS or not has_counts(result, MAIL_COUNTS[sweep]):
        return "invalid-response"
    skipped = result.get("skipped")
    if not isinstance(skipped, dict) or not all(is_count(count) for count in skipped.values()):
        return "invalid-response"
    if any(skipped.get(reason, 0) > 0 for reason in MAIL_FAILURES[sweep]):
        return "mail-failures"
    return "completed"


def main():
    try:
        result = json.load(sys.stdin)
    except ValueError:
        verdict = "invalid-response"
    else:
        verdict = classify(sys.argv[1], result)
    print(verdict)
    return 0 if verdict in ("completed", "disabled") else 1


if __name__ == "__main__":
    sys.exit(main())
