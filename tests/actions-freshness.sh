#!/usr/bin/env bash
set -euo pipefail

cd "$(dirname "$0")/.."
python3 -B - <<'PY'
from datetime import datetime, timedelta, timezone
import runpy
import unittest

check = runpy.run_path("check-actions-freshness.py")["check_workflow"]
now = datetime(2026, 12, 3, 12, tzinfo=timezone.utc)

def run(conclusion="success", age=3, status="completed"):
    return {
        "event": "schedule",
        "status": status,
        "conclusion": conclusion,
        "id": 41,
        "created_at": (now - timedelta(days=age)).isoformat(),
    }

def job(conclusion, steps):
    return {"name": "expected probe", "conclusion": conclusion, "steps": steps}

def audit(runs, jobs):
    def get(path):
        if path == "/actions/workflows/test.yml/runs?event=schedule&per_page=10":
            return {"workflow_runs": runs}
        if path == "/actions/runs/41/jobs?filter=latest&per_page=100":
            return {"jobs": jobs}
        raise AssertionError(path)
    return check(get, "test.yml", "expected probe", now)[0]

class CheckActionsEvidence(unittest.TestCase):
    def test_recent_run_with_executed_probe_is_fresh(self):
        self.assertEqual(audit([run()], [job("success", [{"conclusion": "success"}])]), "fresh")

    def test_old_scheduled_success_is_stale(self):
        self.assertEqual(audit([run(age=9)], None), "stale")

    def test_incomplete_run_does_not_hide_recent_completed_evidence(self):
        self.assertEqual(audit(
            [run(age=1, status="in_progress"), run()],
            [job("success", [{"conclusion": "success"}])],
        ), "fresh")

    def test_no_completed_run_is_stale(self):
        self.assertEqual(audit([run(status="queued")], None), "stale")

    def test_billing_failure_before_runner_start_is_missed(self):
        self.assertEqual(audit([run("failure")], [job("failure", [])]), "missed")

    def test_job_failure_after_execution_is_failed(self):
        self.assertEqual(audit([run("failure")], [job("failure", [{"conclusion": "failure"}])]), "failed")

    def test_skipped_probe_cannot_prove_success(self):
        with self.assertRaises(ValueError):
            audit([run()], [job("skipped", [{"conclusion": "skipped"}])])

    def test_missing_action_evidence_is_an_error(self):
        with self.assertRaises(ValueError):
            audit([run("failure")], [])

    def test_manual_run_is_not_accepted_as_schedule_evidence(self):
        with self.assertRaises(ValueError):
            audit([dict(run(), event="workflow_dispatch")], [])

unittest.main()
PY
