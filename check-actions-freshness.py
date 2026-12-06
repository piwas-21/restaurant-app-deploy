#!/usr/bin/env python3
"""Read scheduled deploy workflow evidence from outside GitHub Actions."""

import argparse
import json
import os
import stat
import sys
from datetime import datetime, timedelta, timezone
from urllib.error import URLError
from urllib.parse import urlunsplit
from urllib.request import HTTPRedirectHandler, Request, build_opener

REPOSITORY = "piwas-21/restaurant-app-deploy"
GITHUB_API_HOST = "api.github.com"
GITHUB_WEB_HOST = "github.com"
WORKFLOWS = {
    "provisioning-smoke.yml": (
        "provision, verify, destroy",
        (
            "Lease and provision the disposable fixture",
            "Verify the running frontend image revision",
            "Verify the tenant over the public internet",
            "Verify the registry reached the container (email languages)",
            "Destroy the leased fixture and verify absence",
        ),
    ),
    "token-check.yml": (
        "are both funnel tokens still valid",
        (
            "PROVISION_GITHUB_TOKEN (on the box, where it lives)",
            "FRONTEND_DISPATCH_TOKEN (an Actions secret, so checked here)",
            # The probe steps record their exit codes. The report enforces them.
            "Report — and say what was NOT proven",
        ),
    ),
}
# Weekly schedules with one day of slack for queueing.
MAX_AGE = timedelta(days=8)


class NoRedirect(HTTPRedirectHandler):
    def redirect_request(self, req, fp, code, msg, headers, newurl):
        return None


def github_api_origin(value):
    trusted = urlunsplit(("https", GITHUB_API_HOST, "", "", ""))
    if value not in (trusted, f"{trusted}/"):
        raise argparse.ArgumentTypeError("expected the HTTPS origin for api.github.com")
    return value.rstrip("/")


def api_client(api_origin, token):
    root = f"{github_api_origin(api_origin)}/repos/{REPOSITORY}"
    opener = build_opener(NoRedirect())

    def get(path):
        request = Request(f"{root}{path}", headers={
            "Accept": "application/vnd.github+json",
            "Authorization": f"Bearer {token}",
        })
        with opener.open(request, timeout=15) as response:
            return json.load(response)

    return get


def checked_at(run):
    return datetime.fromisoformat(run["created_at"].replace("Z", "+00:00"))


def executed(job):
    return any(step.get("conclusion") in {"success", "failure", "cancelled", "timed_out"}
               for step in job["steps"])


def successful_probe(jobs, probe_job, probe_steps):
    matching = [job for job in jobs if job["name"] == probe_job]
    if len(matching) != 1 or matching[0]["conclusion"] != "success":
        return False
    steps = matching[0]["steps"]
    for name in probe_steps:
        matches = [step for step in steps if step.get("name") == name]
        if len(matches) != 1 or (matches[0].get("status"), matches[0].get("conclusion")) != ("completed", "success"):
            return False
    return True


def attempt_jobs(get, run_id, attempt, url):
    evidence = get(f"/actions/runs/{run_id}/attempts/{attempt}/jobs?per_page=100")
    jobs = evidence["jobs"]
    if not isinstance(jobs, list) or not jobs or evidence["total_count"] != len(jobs):
        raise ValueError(f"incomplete job evidence for the completed run ({url})")
    if any((job["run_id"], job["run_attempt"], job["status"]) != (run_id, attempt, "completed")
           for job in jobs):
        raise ValueError(f"unexpected job identity or status for the completed run ({url})")
    return jobs


def check_workflow(get, workflow, probe_job, probe_steps, now):
    runs = get(f"/actions/workflows/{workflow}/runs?event=schedule&per_page=10")["workflow_runs"]
    if not isinstance(runs, list) or any(run["event"] != "schedule" for run in runs):
        raise ValueError("unexpected scheduled run list")
    completed = [run for run in runs if run["status"] == "completed"]
    if not completed:
        return "stale", "no completed scheduled run is visible"
    run = max(completed, key=checked_at)
    age = now - checked_at(run)
    if age < timedelta(0):
        raise ValueError("run creation time is in the future")
    run_id, attempt = run["id"], run["run_attempt"]
    if any(type(value) is not int or value < 1 for value in (run_id, attempt)):
        raise ValueError("invalid run or attempt number")
    url = urlunsplit(("https", GITHUB_WEB_HOST, f"/{REPOSITORY}/actions/runs/{run_id}/attempts/{attempt}", "", ""))
    if age > MAX_AGE:
        return "stale", f"last completed scheduled run was {age.days} days ago ({url})"

    jobs = attempt_jobs(get, run_id, attempt, url)
    if run["conclusion"] != "success":
        if any(executed(job) for job in jobs):
            return "failed", f"at least one runner step executed (conclusion {run['conclusion']}, {url})"
        return "missed", f"no runner steps executed (conclusion {run['conclusion']}, {url})"

    if not successful_probe(jobs, probe_job, probe_steps):
        raise ValueError(f"successful run lacks the expected verification steps ({url})")
    return "fresh", f"scheduled probe ran successfully on {checked_at(run).isoformat()} ({url})"


def read_token(stream):
    metadata = os.fstat(stream.fileno())
    if (not stat.S_ISREG(metadata.st_mode) or metadata.st_uid != os.geteuid()
            or metadata.st_mode & 0o077):
        raise ValueError("redirect stdin from a private file owned by the cron user")
    token = stream.read().strip()
    if not token or any(char.isspace() for char in token):
        raise ValueError("expected one GitHub token in the file")
    return token


def main():
    parser = argparse.ArgumentParser(
        description=__doc__,
        epilog="Redirect stdin from a private file holding a deploy-repository Actions:read credential.",
    )
    parser.add_argument("--api-origin", required=True, type=github_api_origin,
                        help="Trusted HTTPS GitHub API origin")
    args = parser.parse_args()
    try:
        token = read_token(sys.stdin)
    except (OSError, ValueError) as error:
        print(f"Actions evidence unavailable ({type(error).__name__}): check the private token file", file=sys.stderr)
        return 2

    get = api_client(args.api_origin, token)
    now = datetime.now(timezone.utc)
    exit_code = 0
    for workflow, (probe_job, probe_steps) in WORKFLOWS.items():
        try:
            status, details = check_workflow(get, workflow, probe_job, probe_steps, now)
        except (URLError, TimeoutError, ValueError, KeyError, TypeError) as error:
            status, details = "unavailable", f"could not validate GitHub data ({type(error).__name__})"
        print(f"{status.upper():11s} {workflow} {details}")
        if status != "fresh":
            exit_code = 1
    return exit_code


if __name__ == "__main__":
    sys.exit(main())
