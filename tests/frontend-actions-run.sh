#!/usr/bin/env bash
# Exercise the GitHub response contract without dispatching a hosted workflow.
set -euo pipefail

root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
python3 - "$root" <<'PY'
import json
import os
from pathlib import Path
import re
import subprocess
import sys
from tempfile import TemporaryDirectory
from urllib.parse import urlunsplit

root = Path(sys.argv[1])
repo = "fixture/frontend"
workflow_id = 8
run_id = 22
sha = "1" * 40
server = urlunsplit(("https", "git", "", "", ""))
api = urlunsplit(("https", "api.git", "", "", ""))
workflow = "token-probe.yml"
workflow_path = f".github/workflows/{workflow}"
workflow_route = f"repos/{repo}/actions/workflows/{workflow}"
run_path = f"/{repo}/actions/runs/{run_id}"
run_route = f"repos{run_path}"
metadata = {"id": workflow_id, "path": workflow_path, "state": "active"}
dispatch = {"workflow_run_id": run_id, "html_url": server + run_path, "run_url": api + "/" + run_route}
run = {
    "id": run_id, "workflow_id": workflow_id, "event": "workflow_dispatch", "head_branch": "main",
    "repository": {"full_name": repo}, "head_repository": {"full_name": repo},
    "path": workflow_path, "head_sha": sha, "status": "completed", "conclusion": "success",
}

with TemporaryDirectory() as directory:
    scratch = Path(directory)
    fixture = scratch / "response.json"
    calls = scratch / "calls.jsonl"
    fake = scratch / "gh"
    fake.write_text(
        """#!/usr/bin/env python3
import json
import os
from pathlib import Path
import sys

config = json.loads(Path(os.environ["MOCK_RESPONSE"]).read_text())
log = Path(os.environ["MOCK_CALLS"])
previous = log.read_text().splitlines()
args = sys.argv[1:]
with log.open("a") as output:
    output.write(json.dumps(args) + "\\n")
assert os.environ["GH_TOKEN"] == os.environ["FRONTEND_DISPATCH_TOKEN"]
assert args[:5] == ["api", "--hostname", "git", "--header", "X-GitHub-Api-Version: 2022-11-28"]
step = len(previous)
routes = config["routes"]
assert args[5:] == routes[min(step, len(routes) - 1)]
if step == 2 and config["retry"]:
    raise SystemExit(1)
response = config["response"][min(step, len(routes) - 1)]
if response != "":
    print(json.dumps(response))
""",
        encoding="utf-8",
    )
    fake.chmod(0o700)
    sleeper = scratch / "sleep"
    sleeper.write_text("#!/bin/sh\nexit 0\n", encoding="utf-8")
    sleeper.chmod(0o700)
    env = {
        **os.environ, "PATH": f"{scratch}{os.pathsep}{os.environ['PATH']}",
        "FRONTEND_REPO": repo, "FRONTEND_REF": "main",
        "FRONTEND_DISPATCH_TOKEN": "test-credential-" + str(os.getpid()),
        "GITHUB_API_URL": api, "GITHUB_SERVER_URL": server,
        "MOCK_RESPONSE": str(fixture), "MOCK_CALLS": str(calls),
    }

    def check(label, result, *, accepted=False, attempts=3, retry=False, selected_workflow=workflow, inputs=()):
        route = workflow_route.replace(workflow, selected_workflow)
        dispatch_args = ["--method", "POST", route + "/dispatches", "--field", "return_run_details=true",
                         "--raw-field", "ref=refs/heads/main"]
        for value in inputs:
            key, body = value.split("=", 1)
            dispatch_args += ["--raw-field", f"inputs[{key}]={body}"]
        routes = [[route], dispatch_args, [run_route]]
        fixture.write_text(json.dumps({"routes": routes, "response": result, "retry": retry}), encoding="utf-8")
        calls.write_text("", encoding="utf-8")
        response = subprocess.run(
            ["bash", str(root / "frontend-actions-run.sh"), selected_workflow, "5", *inputs],
            env=env, text=True, capture_output=True, timeout=8, check=False,
        )
        seen = [json.loads(line) for line in calls.read_text().splitlines()]
        expected_route_log = [route for route in routes[:attempts]]
        if attempts > len(routes):
            expected_route_log += [[run_route]] * (attempts - len(routes))
        assert [call[5:] for call in seen] == expected_route_log, f"{label}: wrong requests, {response.stderr}"
        assert env["FRONTEND_DISPATCH_TOKEN"] not in response.stdout + response.stderr, f"{label}: credential leaked"
        if accepted:
            assert response.returncode == 0 and response.stdout.strip() == sha, f"{label}: {response.stderr}"
        else:
            assert response.returncode != 0 and not response.stdout, f"{label}: incorrectly yielded a SHA"
        print(f"ok - {label}")

    check("active main probe", [metadata, dispatch, run], accepted=True)
    check("unavailable run retries only its exact read", [metadata, dispatch, run],
          accepted=True, retry=True, attempts=4)
    build_workflow = "build-tenant-image.yml"
    build_path = f".github/workflows/{build_workflow}"
    check("build dispatch passes the pinned source with structured inputs",
          [{**metadata, "path": build_path}, dispatch, {**run, "path": build_path}],
          accepted=True, selected_workflow=build_workflow,
          inputs=(f"source_ref={sha}", "restaurant_name=Smoke Test"))
    check("inactive metadata", [{**metadata, "state": "disabled"}, dispatch, run], attempts=1)
    check("no correlated dispatch response", [metadata, "", run], attempts=2)
    check("invalid run ID", [metadata, {**dispatch, "workflow_run_id": "22"}, run], attempts=2)
    check("dispatch run URL points elsewhere", [metadata, {**dispatch, "run_url": api + "/other"}, run], attempts=2)
    for field, invalid in (
        ("id", 23), ("workflow_id", 9), ("event", "push"), ("head_branch", "develop"),
        ("repository", {"full_name": "other/frontend"}), ("head_repository", None),
        ("path", workflow_path + "@refs/tags/main"), ("head_sha", "123"),
        ("status", "unexpected"), ("conclusion", "cancelled"),
    ):
        check(f"mismatched run {field}", [metadata, dispatch, {**run, field: invalid}])

smoke = (root / ".github" / "workflows" / "provisioning-smoke.yml").read_text(encoding="utf-8")
token_check = (root / ".github" / "workflows" / "token-check.yml").read_text(encoding="utf-8")
for workflow_source in (smoke, token_check):
    assert 'FRONTEND_REF: main' in workflow_source
    assert 'bash ./frontend-actions-run.sh token-probe.yml "$PROBE_WAIT_SECS"' in workflow_source
    assert "/commits/" not in workflow_source
assert '"source_ref=$FRONTEND_SOURCE_SHA"' in smoke
assert "FRONTEND_SOURCE_SHA: ${{ steps.decide.outputs.sha }}" in smoke
assert smoke.count("tenant-smoke-pinned-image-${{ steps.decide.outputs.sha }}") == 2
assert "FRONTEND_SOURCE_SHA: ${{ needs.image.outputs.frontend_sha }}" in smoke
assert 'org.opencontainers.image.revision' in smoke
assert '"$revision" != "$FRONTEND_SOURCE_SHA"' in smoke
assert "    needs: image" in smoke and "group: provision-tenant" in smoke
revision_step = re.search(
    r"      - name: Verify the running frontend image revision.*?        run: \|\n(.*?)\n      - name:",
    smoke, re.S,
)
assert revision_step
revision_check = "\n".join(line[10:] for line in revision_step[1].splitlines())
with TemporaryDirectory() as directory:
    ssh = Path(directory) / "ssh"
    ssh.write_text('#!/bin/sh\nprintf "%s\\n" "$MOCK_FRONTEND_REVISION"\n', encoding="utf-8")
    ssh.chmod(0o700)
    for running_sha, expected in ((sha, 0), ("2" * 40, 1), ("", 1)):
        response = subprocess.run(
            ["bash", "-c", revision_check], check=False, capture_output=True,
            env={**os.environ, "PATH": f"{directory}{os.pathsep}{os.environ['PATH']}",
                 "MOCK_FRONTEND_REVISION": running_sha, "FRONTEND_SOURCE_SHA": sha,
                 "STAGING_USER": "fixture", "STAGING_HOST": "host", "SLUG": "smoke"},
        )
        assert response.returncode == expected
destroy = smoke.split("      - name: Destroy the leased fixture", 1)[1].split("  # Its own job", 1)[0]
assert "always() &&" in destroy
for attempted in ("success", "failure", "cancelled"):
    assert f"steps.provision.outcome == '{attempted}'" in destroy
assert "./provisioning-smoke-lease.py teardown" in destroy
assert "deprovision-tenant.sh" not in destroy
print("ok - probe, source pin/readback, cache, lease and teardown are wired into both workflows")
PY
