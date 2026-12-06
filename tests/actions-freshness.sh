#!/usr/bin/env bash
set -euo pipefail

cd "$(dirname "$0")/.."
python3 -B - <<'PY'
import argparse
from contextlib import redirect_stderr
from datetime import datetime, timedelta, timezone
from io import BytesIO, StringIO
import os
import runpy
import sys
from tempfile import TemporaryFile
import unittest
from unittest.mock import Mock, patch
from urllib.parse import urlunsplit

checker = runpy.run_path("check-actions-freshness.py")
check = checker["check_workflow"]
trusted_origin = urlunsplit(("https", "api.github.com", "", "", ""))
now = datetime(2026, 12, 3, 12, tzinfo=timezone.utc)
probe_steps = ("Probe the fixture", "Verify teardown")

def run(conclusion="success", age=3, status="completed", *, run_id=41, attempt=2):
    return {
        "event": "schedule",
        "status": status,
        "conclusion": conclusion,
        "id": run_id,
        "run_attempt": attempt,
        "created_at": (now - timedelta(days=age)).isoformat(),
    }

def step(name, conclusion="success", status="completed"):
    return {"name": name, "status": status, "conclusion": conclusion}

def job(conclusion="success", steps=None, *, status="completed", run_id=41, attempt=2):
    return {
        "name": "expected probe", "status": status, "conclusion": conclusion,
        "steps": [step(name) for name in probe_steps] if steps is None else steps,
        "run_id": run_id, "run_attempt": attempt,
    }

def audit(runs, jobs, *, total_count=None):
    def get(path):
        if path == "/actions/workflows/test.yml/runs?event=schedule&per_page=10":
            return {"workflow_runs": runs}
        if path == "/actions/runs/41/attempts/2/jobs?per_page=100":
            return {"jobs": jobs, "total_count": len(jobs) if total_count is None else total_count}
        raise AssertionError(path)
    return check(get, "test.yml", "expected probe", probe_steps, now)[0]

class CheckTrustedApi(unittest.TestCase):
    def test_only_the_exact_https_api_origin_is_allowed(self):
        parse = checker["github_api_origin"]
        self.assertEqual(parse(trusted_origin), trusted_origin)
        self.assertEqual(parse(trusted_origin + "/"), trusted_origin)
        for origin in (
            urlunsplit(("http", "api.github.com", "", "", "")),
            urlunsplit(("https", "api.github.com.example.invalid", "", "", "")),
            urlunsplit(("https", "api.github.com@example.invalid", "", "", "")),
            urlunsplit(("https", "api.github.com:443", "", "", "")),
            trusted_origin + "/repos",
            trusted_origin + "?",
            trusted_origin + "#",
        ):
            with self.subTest(origin=origin), self.assertRaises(argparse.ArgumentTypeError):
                parse(origin)

    def test_bad_origin_is_rejected_before_credentials_or_network(self):
        main = checker["main"]
        untrusted = urlunsplit(("https", "example.invalid", "", "", ""))
        args = ["checker", "--api-origin", untrusted]
        with patch.object(sys, "argv", args), redirect_stderr(StringIO()), \
                patch.dict(main.__globals__, api_client=Mock(), read_token=Mock()) as globals_:
            with self.assertRaises(SystemExit) as failure:
                main()
            self.assertEqual(failure.exception.code, 2)
            globals_["read_token"].assert_not_called()
            globals_["api_client"].assert_not_called()

    def test_trusted_request_preserves_tls_target_and_disallows_redirect(self):
        client = checker["api_client"]
        opener = Mock()
        opener.open.return_value = BytesIO(b'{"workflow_runs":[]}')
        build = Mock(return_value=opener)
        with patch.dict(client.__globals__, build_opener=build):
            get = client(trusted_origin, "fixture")
            self.assertEqual(get("/actions/runs/41/jobs"), {"workflow_runs": []})
        request = opener.open.call_args.args[0]
        self.assertEqual(request.full_url,
                         f"{trusted_origin}/repos/piwas-21/restaurant-app-deploy/actions/runs/41/jobs")
        self.assertEqual(request.get_header("Authorization"), "Bearer fixture")
        handler = build.call_args.args[0]
        redirect_target = urlunsplit(("https", "example.invalid", "", "", ""))
        self.assertIsNone(handler.redirect_request(request, None, 302, "", {}, redirect_target))


class CheckTokenInput(unittest.TestCase):
    def test_reads_one_token_from_an_owner_only_regular_file(self):
        with TemporaryFile(mode="w+") as stream:
            stream.write("fixture-token\n")
            stream.seek(0)
            self.assertEqual(checker["read_token"](stream), "fixture-token")

    def test_rejects_group_readable_file_before_reading(self):
        with TemporaryFile(mode="w+") as stream:
            os.fchmod(stream.fileno(), 0o640)
            with self.assertRaises(ValueError), patch.object(stream, "read") as read:
                checker["read_token"](stream)
            read.assert_not_called()

    def test_rejects_a_file_owned_by_another_user_before_reading(self):
        with TemporaryFile(mode="w+") as stream:
            with patch.object(os, "geteuid", return_value=os.geteuid() + 1), \
                    self.assertRaises(ValueError), patch.object(stream, "read") as read:
                checker["read_token"](stream)
            read.assert_not_called()

    def test_rejects_non_regular_input(self):
        read_end, write_end = os.pipe()
        with os.fdopen(read_end) as stream, os.fdopen(write_end, "w"):
            with self.assertRaises(ValueError):
                checker["read_token"](stream)


class CheckActionsEvidence(unittest.TestCase):
    def test_recent_run_with_executed_probe_is_fresh(self):
        self.assertEqual(audit([run()], [job()]), "fresh")

    def test_old_scheduled_success_is_stale(self):
        self.assertEqual(audit([run(age=9)], None), "stale")

    def test_incomplete_run_does_not_hide_recent_completed_evidence(self):
        self.assertEqual(audit(
            [run(age=1, status="in_progress", run_id=42), run()],
            [job()],
        ), "fresh")

    def test_no_completed_run_is_stale(self):
        self.assertEqual(audit([run(status="queued")], None), "stale")

    def test_billing_failure_before_runner_start_is_missed(self):
        self.assertEqual(audit([run("failure")], [job("failure", [])]), "missed")

    def test_job_failure_after_execution_is_failed(self):
        self.assertEqual(audit([run("failure")], [job("failure", [step("Setup", "failure")])]), "failed")

    def test_skipped_probe_cannot_prove_success(self):
        steps = [step("Setup"), step(probe_steps[0], "skipped"), step(probe_steps[1])]
        with self.assertRaises(ValueError):
            audit([run()], [job(steps=steps)])

    def test_nonterminal_probe_job_cannot_prove_success(self):
        with self.assertRaises(ValueError):
            audit([run()], [job(status="in_progress")])

    def test_nonterminal_or_missing_verification_step_cannot_prove_success(self):
        for steps in (
            [step(probe_steps[0], status="in_progress"), step(probe_steps[1])],
            [step("Setup"), step(probe_steps[0])],
            [step(probe_steps[0]), step(probe_steps[1]), step(probe_steps[1], "failure")],
        ):
            with self.subTest(steps=steps), self.assertRaises(ValueError):
                audit([run()], [job(steps=steps)])

    def test_job_must_belong_to_the_requested_run_and_attempt(self):
        for candidate in (job(run_id=39), job(attempt=1)):
            with self.subTest(candidate=candidate), self.assertRaises(ValueError):
                audit([run()], [candidate])

    def test_ambiguous_or_incomplete_job_evidence_is_an_error(self):
        for jobs, count in (([job(), job()], 2), ([job()], 2)):
            with self.subTest(jobs=jobs, count=count), self.assertRaises(ValueError):
                audit([run()], jobs, total_count=count)

    def test_invalid_attempt_is_an_error_before_fetching_jobs(self):
        for attempt in (0, -1, True, "2", None):
            with self.subTest(attempt=attempt), self.assertRaises(ValueError):
                audit([run(attempt=attempt)], None)

    def test_missing_action_evidence_is_an_error(self):
        with self.assertRaises(ValueError):
            audit([run("failure")], [])

    def test_manual_run_is_not_accepted_as_schedule_evidence(self):
        with self.assertRaises(ValueError):
            audit([dict(run(), event="workflow_dispatch")], [])

unittest.main()
PY
