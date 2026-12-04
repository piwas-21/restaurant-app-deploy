#!/usr/bin/env bash
# Run the real rsync client and receiver through a disposable transport.
set -euo pipefail

repo=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
fixture=$(mktemp -d)
trap 'rm -r -- "$fixture"' EXIT
export FIXTURE="$fixture" REAL_FLOCK RSYNC_CLIENT RSYNC_RECEIVER
REAL_FLOCK=$(command -v flock)
RSYNC_CLIENT=$(command -v rsync)
RSYNC_RECEIVER=${STATIC_SYNC_TEST_RECEIVER:-$RSYNC_CLIENT}
mkdir -p "$fixture"/{bin,source/caddy-tenants,box/caddy-tenants}
cp "$repo/caddy-lifecycle.sh" "$fixture/box/"
printf 'previous release\n' > "$fixture/box/static"
printf 'new release contents\n' > "$fixture/source/static"
printf '# existing generated route\n' > "$fixture/box/caddy-tenants/demo.caddy"
printf '# release placeholder\n' > "$fixture/source/caddy-tenants/00-placeholder.caddy"
printf 'box-only setting\n' > "$fixture/box/.env"
printf 'source setting\n' > "$fixture/source/.env"
: > "$fixture/deploy.lock"

cat > "$fixture/bin/fixture-ssh" <<'TRANSPORT'
#!/usr/bin/env bash
set -euo pipefail
host=$1
[[ "$host" == fixture.invalid ]]
shift
remote=${*//\/tmp\/rumi-deploy.lock/$FIXTURE/deploy.lock}
remote=${remote//\/opt\/rumi\/deploy/$FIXTURE/box}
if [[ "$remote" == *require_clear_caddy_activation* ]]; then
  export EXPECT_RECEIVER_LOCKS=1
fi
exec bash -c "$remote"
TRANSPORT
cat > "$fixture/bin/flock" <<'LOCK'
#!/usr/bin/env bash
set -euo pipefail
# Exercise real file-descriptor contention without a multi-minute test wait.
option=$1 timeout=$2
[[ "$option" == -w ]]
case "$timeout" in
  300) printf 'deploy\n' >> "$FIXTURE/lock-order" ;;
  30) printf 'caddy\n' >> "$FIXTURE/lock-order" ;;
  *) exit 2 ;;
esac
shift 2
exec "$REAL_FLOCK" -n "$@"
LOCK
cat > "$fixture/bin/rsync" <<'RSYNC'
#!/usr/bin/env bash
set -euo pipefail
mode=${1:-}
if [[ "$mode" == --server ]]; then
  if [[ ${EXPECT_RECEIVER_LOCKS:-0} == 1 ]]; then
    for guard in "$FIXTURE/deploy.lock" "$FIXTURE/box/caddy-tenants"; do
      status=0
      "$REAL_FLOCK" -n -E 99 "$guard" true || status=$?
      [[ "$status" == 99 ]]
    done
  fi
  exec "$RSYNC_RECEIVER" "$@"
fi
exec "$RSYNC_CLIENT" "$@"
RSYNC
chmod +x "$fixture/bin/fixture-ssh" "$fixture/bin/flock" "$fixture/bin/rsync"
export PATH="$fixture/bin:$PATH"

sync_args=(-az --human-readable --itemize-changes --exclude=.env -e "$fixture/bin/fixture-ssh")
source_path="$fixture/source/"
expected_lock_order=$'deploy\ncaddy'
receiver="fixture.invalid:$fixture/box/"

expect_refusal() {
  : > "$fixture/lock-order"
  if "$repo/.github/scripts/locked-deploy-rsync.sh" "${sync_args[@]}" "$source_path" "$receiver" \
      > "$fixture/sync.out" 2>&1; then
    echo 'Expected the static sync receiver to refuse the transfer' >&2
    return 1
  fi
  [[ $(cat "$fixture/box/static") == 'previous release' ]]
  [[ ! -e "$fixture/box/caddy-tenants/00-placeholder.caddy" ]]
}

# Refuse before touching the destination if either lock is already held.
(
  "$REAL_FLOCK" -n 8
  expect_refusal
  [[ $(cat "$fixture/lock-order") == deploy ]]
) 8< "$fixture/deploy.lock"
(
  "$REAL_FLOCK" -n 9
  expect_refusal
  [[ $(cat "$fixture/lock-order") == "$expected_lock_order" ]]
) 9< "$fixture/box/caddy-tenants"

# The report remains a read-only dry run even while the deployment lock is held.
(
  "$REAL_FLOCK" -n 8
  : > "$fixture/lock-order"
  rsync "${sync_args[@]}" --dry-run --delete "$source_path" "$receiver" > "$fixture/dry-run"
  grep -Fq 'deleting' "$fixture/dry-run"
  [[ ! -s "$fixture/lock-order" ]]
  [[ $(cat "$fixture/box/static") == 'previous release' ]]
  [[ -f "$fixture/box/caddy-tenants/demo.caddy" ]]
) 8< "$fixture/deploy.lock"

# Locks alone are insufficient when an interrupted route activation is pending.
mkdir "$fixture/box/caddy-tenants/.demo.stopped"
: > "$fixture/box/caddy-tenants/.demo.stopped/activating"
expect_refusal
[[ $(cat "$fixture/lock-order") == "$expected_lock_order" ]]
grep -Fq 'interrupted Caddy activation' "$fixture/sync.out"
rm "$fixture/box/caddy-tenants/.demo.stopped/activating"

# A missing bootstrap helper also stops before rsync and is explained by bash.
mv "$fixture/box/caddy-lifecycle.sh" "$fixture/caddy-lifecycle.sh"
expect_refusal
[[ $(cat "$fixture/lock-order") == deploy ]]
grep -Fq 'caddy-lifecycle.sh' "$fixture/sync.out"
mv "$fixture/caddy-lifecycle.sh" "$fixture/box/caddy-lifecycle.sh"

# Successful write keeps the existing excludes and does not delete live files.
: > "$fixture/lock-order"
"$repo/.github/scripts/locked-deploy-rsync.sh" "${sync_args[@]}" "$source_path" "$receiver"
[[ $(cat "$fixture/lock-order") == "$expected_lock_order" ]]
cmp "$fixture/source/static" "$fixture/box/static"
cmp "$fixture/source/caddy-tenants/00-placeholder.caddy" "$fixture/box/caddy-tenants/00-placeholder.caddy"
[[ $(cat "$fixture/box/.env") == 'box-only setting' ]]
[[ $(cat "$fixture/box/caddy-tenants/demo.caddy") == '# existing generated route' ]]

# First use can establish the shared lock after a temporary directory cleanup.
rm "$fixture/deploy.lock"
printf 'second release contents\n' > "$fixture/source/static"
"$repo/.github/scripts/locked-deploy-rsync.sh" "${sync_args[@]}" "$source_path" "$receiver"
[[ -f "$fixture/deploy.lock" ]]
cmp "$fixture/source/static" "$fixture/box/static"

python3 - "$repo" <<'PY'
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import yaml

root = Path(sys.argv[1])
workflows = root / ".github/workflows"
reports = {}
for workflow in ("sync-to-box", "sync-to-staging", "sync-registry-to-staging"):
    data = yaml.safe_load((workflows / f"{workflow}.yml").read_text())
    steps = [step for job in data["jobs"].values() for step in job["steps"]]
    scripts = [step.get("run", "") for step in steps]
    (writer,) = (script for script in scripts if "locked-deploy-rsync.sh" in script)
    assert "--delete" not in writer and "--dry-run" not in writer
    assert "StrictHostKeyChecking=yes" in writer and "UserKnownHostsFile=" in writer
    destination = "/opt/rumi/deploy/tenants/registry.yml" if "registry" in workflow else "/opt/rumi/deploy/"
    assert destination in writer
    if "registry" not in workflow:
        assert "--exclude='.github/'" in writer
    report_steps = [step for step in steps if "report-static-sync-drift.sh" in step.get("run", "")]
    assert len(report_steps) == (0 if "registry" in workflow else 1)
    for report in report_steps:
        assert report["continue-on-error"] is True
        assert "locked-deploy-rsync.sh" not in report["run"] and "StrictHostKeyChecking=yes" in report["run"]
        reports[workflow] = report["run"]

rsync_stub = """#!/usr/bin/env bash
set -euo pipefail
printf '%s\\n' "$@" > "$RUMI_DRIFT_FIXTURE_ARGS"
case "$RUMI_DRIFT_FIXTURE_MODE" in
  clean) exit 0 ;;
  drift) printf '%s\\n' '*deleting fixture-file' '>f fixture-update'; exit 0 ;;
  failed) echo 'fixture rsync read error' >&2; exit 23 ;;
  partial) echo '*deleting fixture-file'; echo 'fixture rsync read error' >&2; exit 23 ;;
  *) exit 99 ;;
esac
"""
with tempfile.TemporaryDirectory(prefix="static-drift-fixture-") as temp:
    fixture = Path(temp)
    stub = fixture / "rsync"
    stub.write_text(rsync_stub)
    stub.chmod(0o700)
    args = fixture / "args"
    for workflow, report in reports.items():
        for mode, status in (("clean", 0), ("drift", 0), ("failed", 23), ("partial", 23)):
            env = dict(os.environ, PATH=f"{fixture}:{os.environ['PATH']}",
                       RUMI_DRIFT_FIXTURE_MODE=mode, RUMI_DRIFT_FIXTURE_ARGS=str(args),
                       STAGING_USER="fixture", STAGING_HOST="loopback.invalid",
                       DEPLOY_USER="fixture", DEPLOY_HOST="loopback.invalid")
            result = subprocess.run(["bash", "-e", "-c", report], cwd=root, env=env,
                                    capture_output=True, text=True, timeout=10)
            evidence = (workflow, mode, result.returncode, result.stdout, result.stderr)
            assert result.returncode == status, evidence
            assert ("no leftover static files reported" in result.stdout) == (mode == "clean"), evidence
            assert ("*deleting fixture-file" in result.stdout) == (mode == "drift"), evidence
            assert "fixture-update" not in result.stdout, evidence
            assert ("::warning::Static drift report unavailable (rsync exit 23)" in result.stdout) == (mode == "failed"), evidence
            assert ("::warning::Static drift report incomplete (rsync exit 23)" in result.stdout) == (mode == "partial"), evidence
            assert ("fixture rsync read error" in result.stderr) == bool(status), evidence
            actual_args = args.read_text().splitlines()
            assert actual_args[:4] == ["-az", "--dry-run", "--delete", "--itemize-changes"], actual_args
            assert actual_args[-2:] == ["./", "fixture@loopback.invalid:/opt/rumi/deploy/"], actual_args
            assert {"--exclude=.env", "--exclude=app-secrets.json", "--exclude=dozzle-users.yml",
                    "--exclude=caddy-tenants/*.caddy"} <= set(actual_args), actual_args
            print(f"{workflow} {mode} report: exit {status}")
PY
printf 'Static sync locking and read-only inventory controls passed\n'
