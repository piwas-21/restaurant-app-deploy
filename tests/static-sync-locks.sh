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
from pathlib import Path
import sys
import yaml

workflows = Path(sys.argv[1]) / ".github/workflows"
for workflow in ("sync-to-box", "sync-to-staging", "sync-registry-to-staging"):
    data = yaml.safe_load((workflows / f"{workflow}.yml").read_text())
    scripts = [step.get("run", "") for job in data["jobs"].values() for step in job["steps"]]
    (writer,) = (script for script in scripts if "locked-deploy-rsync.sh" in script)
    assert "--delete" not in writer and "--dry-run" not in writer
    assert "StrictHostKeyChecking=yes" in writer and "UserKnownHostsFile=" in writer
    destination = "/opt/rumi/deploy/tenants/registry.yml" if "registry" in workflow else "/opt/rumi/deploy/"
    assert destination in writer
    if "registry" not in workflow:
        assert "--exclude='.github/'" in writer
    reports = [script for script in scripts if "--delete" in script]
    assert len(reports) == (0 if "registry" in workflow else 1)
    assert all("rsync -az --dry-run --delete" in report and "locked-deploy-rsync.sh" not in report
               and "StrictHostKeyChecking=yes" in report for report in reports)
PY
printf 'Static sync locking and read-only inventory controls passed\n'
