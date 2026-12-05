#!/usr/bin/env bash
set -euo pipefail

here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
fixture=$(mktemp -d)
trap 'rm -r -- "$fixture"' EXIT
cp "$here/../"{caddy-lifecycle,deprovision-tenant,managed-tenant-writer-lock,provision-tenant,refresh-tenant-images,tenant-feature-flags}.sh "$fixture/"
cd "$fixture"
mkdir -p bin caddy-tenants tenants/writer-leases/{kebabdilhan,pidegrill-preview} runtime/{kebabdilhan,pidegrill-preview}
cp "$here/../tenants/managed_writer_lease.py" tenants/
export PATH="$fixture/bin:$PATH" FIXTURE_RUNTIME="$fixture/runtime" FIXTURE_LOG="$fixture/operations"
printf 'BOX_ROLE=staging\n' > .env
printf 'baseline route\n' > caddy-tenants/kebabdilhan.caddy
printf 'baseline route\n' > caddy-tenants/pidegrill-preview.caddy
: > legacy-deploy-lock
cat > tenants/registry.yml <<'YAML'
tenants:
  kebabdilhan: {box: staging, managed: scripts, frontend_tag: fixture, compose_project: tenant-kebabdilhan}
  pidegrill-preview: {box: staging, managed: scripts, frontend_tag: fixture, compose_project: tenant-pidegrill-preview}
  unrelated: {box: prod, managed: scripts, frontend_tag: other}
YAML
for slug in kebabdilhan pidegrill-preview; do
  printf 'fixture previous Compose\n' > "runtime/$slug/docker-compose.yml"
  printf 'fixture previous env\n' > "runtime/$slug/.env"
done
# Keep the lifecycle tests isolated even if a contention guard regresses.
python3 - <<'PY'
from pathlib import Path
source = Path('refresh-tenant-images.sh')
text = source.read_text()
old = 'DIR="/opt/rumi/tenants/${SLUG}"'
assert text.count(old) == 1
source.write_text(text.replace(old, 'DIR="$FIXTURE_RUNTIME/${SLUG}"'))
PY
cat > tenants/render-runtime-branding.py <<'PY'
import os
from pathlib import Path
Path(os.environ['FIXTURE_LOG']).write_text('unexpected render\n')
raise SystemExit(1)
PY
cat > bin/docker <<'DOCKER'
#!/usr/bin/env bash
set -euo pipefail
[[ "$PWD" == "$FIXTURE_RUNTIME/pidegrill-preview" ]]
anchor="$FIXTURE_RUNTIME/../tenants/writer-leases/pidegrill-preview"
result=0
flock -n -E 75 "$anchor" true || result=$?
[[ "$result" == 75 ]]
printf '%s\n' "$*" >> "$FIXTURE_LOG"
case "$*" in
  'compose config --format json frontend-pidegrill-preview')
    printf '%s\n' '{"services":{"frontend-pidegrill-preview":{"image":"fixture:tag"}}}' ;;
  inspect*) printf 'fixture-revision\n' ;;
  'compose pull frontend-pidegrill-preview'|'compose up -d --no-deps --pull never frontend-pidegrill-preview') ;;
  *) exit 2 ;;
esac
DOCKER
chmod +x bin/docker

# shellcheck source=managed-tenant-writer-lock.sh
source ./managed-tenant-writer-lock.sh
# shellcheck source=caddy-lifecycle.sh
source ./caddy-lifecycle.sh

expect_refusal() {
  local expected=$1 message=$2 status=0
  shift 2
  "$@" > operation.log 2>&1 || status=$?
  if [[ "$status" != "$expected" ]] || ! grep -Fq "$message" operation.log; then
    cat operation.log >&2
    return 1
  fi
}

require_held() {
  local lock status=0
  for lock in "$@"; do
    flock -n -E 75 "$lock" true || status=$?
    [[ "$status" == 75 ]] || return 1
    status=0
  done
}

for slug in kebabdilhan pidegrill-preview; do
  (
    flock -n 8
    acquire_managed_tenant_writer_lock "$slug"
    with_caddy_lifecycle_lock require_held legacy-deploy-lock "tenants/writer-leases/$slug" caddy-tenants
  ) 8< legacy-deploy-lock
  (
    flock -n 8
    flock -n 6
    expect_refusal 75 'could not acquire the managed writer lease' bash ./provision-tenant.sh "$slug"
    expect_refusal 75 'could not acquire the managed writer lease' bash ./provision-tenant.sh "$slug" --runtime-branding-only
    expect_refusal 75 'could not acquire the managed writer lease' bash ./deprovision-tenant.sh "$slug" --purge
    expect_refusal 1 "belongs on box 'prod'" bash ./provision-tenant.sh unrelated
    expect_refusal 1 "belongs on box 'prod'" bash ./deprovision-tenant.sh unrelated
  ) 8< legacy-deploy-lock 6< "tenants/writer-leases/$slug"
  [[ ! -e "$FIXTURE_LOG" && $(< "caddy-tenants/$slug.caddy") == 'baseline route' &&
    $(< "runtime/$slug/docker-compose.yml") == 'fixture previous Compose' &&
    $(< "runtime/$slug/.env") == 'fixture previous env' && ! -e "runtime/$slug/.compose-only-logging-backup" ]]
done
printf 'PASS both direct lifecycle paths refuse under contention before any tenant, Docker or Caddy writes\n'

(
  flock -n 8
  flock -n 6
  expect_refusal 1 'failed to refresh: frontend-kebabdilhan' bash ./refresh-tenant-images.sh frontend fixture
  grep -Fxq 'compose pull frontend-pidegrill-preview' "$FIXTURE_LOG"
  grep -Fxq 'compose up -d --no-deps --pull never frontend-pidegrill-preview' "$FIXTURE_LOG"
  flock -n tenants/writer-leases/pidegrill-preview true
) 8< legacy-deploy-lock 6< tenants/writer-leases/kebabdilhan
printf 'PASS legacy-wrapped refresh refuses only the busy tenant and releases the other lease\n'

(
  acquire_managed_tenant_writer_lock kebabdilhan
  mv runtime/kebabdilhan runtime/kebabdilhan.previous
  mkdir runtime/kebabdilhan
  require_held tenants/writer-leases/kebabdilhan
  rmdir runtime/kebabdilhan
  mv runtime/kebabdilhan.previous runtime/kebabdilhan
)
printf 'PASS runtime directory replacement leaves the managed writer lease held\n'

anchor=tenants/writer-leases/kebabdilhan
chmod g+w "$anchor"
expect_refusal 1 'untrusted owner or mode' acquire_managed_tenant_writer_lock kebabdilhan
chmod g-w "$anchor"
mv "$anchor" "$anchor.previous"
ln -s kebabdilhan.previous "$anchor"
expect_refusal 1 'securely open' acquire_managed_tenant_writer_lock kebabdilhan
rm "$anchor"
mv "$anchor.previous" "$anchor"
mv tenants/writer-leases tenants/writer-leases.previous
ln -s writer-leases.previous tenants/writer-leases
expect_refusal 1 'securely open' acquire_managed_tenant_writer_lock kebabdilhan
rm tenants/writer-leases
mv tenants/writer-leases.previous tenants/writer-leases
lease_identity=$(python3 tenants/managed_writer_lease.py kebabdilhan)
mv "$anchor" "$anchor.previous"
mkdir "$anchor"
expect_refusal 1 'directory identity changed' python3 tenants/managed_writer_lease.py kebabdilhan --verify-fd 7 --expected "$lease_identity" 7< "$anchor"

PYTHONDONTWRITEBYTECODE=1 python3 - "$here/.." "$fixture" <<'PY'
import fcntl
import os
from pathlib import Path
import sys
from unittest.mock import patch

source, root = map(Path, sys.argv[1:])
sys.path.insert(0, str(source / "tenants"))
import managed_writer_lease as writer
import render_tenant_compose as compose

lock = root / "legacy-deploy-lock"

with patch.object(writer.os, "open", side_effect=AssertionError("Opened a path for an unsupported tenant")):
    try:
        with writer.opened_anchor(root, "demo"):
            raise AssertionError("An unrelated tenant received a managed writer lease")
    except writer.WriterLeaseRefused as refused:
        assert "no managed writer lease" in str(refused)
print("PASS unsupported benign tenant refused before opening any lease path")


def require_taken(path):
    descriptor = os.open(path, os.O_RDONLY)
    try:
        try:
            fcntl.flock(descriptor, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except BlockingIOError:
            return
        raise AssertionError(f"Lease was absent for {path.name}")
    finally:
        os.close(descriptor)


for slug in writer.MANAGED_WRITERS:
    project = root / "runtime" / slug
    anchor = root / "tenants/writer-leases" / slug
    evidence = (project / "docker-compose.yml").read_bytes()
    descriptor = os.open(anchor, os.O_RDONLY | os.O_DIRECTORY)
    try:
        fcntl.flock(descriptor, fcntl.LOCK_EX | fcntl.LOCK_NB)
        with patch.object(compose, "sample", side_effect=AssertionError("sampled before lease")):
            for rollback in (False, True):
                try:
                    compose.regenerate(root, project, lock, rollback, "0" * 64)
                except compose.PlanRefused as refused:
                    assert "is busy" in str(refused)
                else:
                    raise AssertionError("Compose admitted a second writer")
    finally:
        os.close(descriptor)
    assert (project / "docker-compose.yml").read_bytes() == evidence
    assert not (project / ".compose-only-logging-backup").exists()

    def sample(_deploy_dir, _project, rollback):
        assert not rollback
        require_taken(lock)
        require_taken(anchor)
        return "0" * 64, evidence, (), evidence, {}

    with patch.object(compose, "sample", sample):
        compose.regenerate(root, project, lock, False, None)
    assert (project / "docker-compose.yml").read_bytes() == evidence
    with writer.hold_managed_writer(root, slug):
        kind = (root / "tenants" / "writer-leases" / slug).stat()
        rejected_owner = os.stat_result((*kind[:4], kind.st_uid + 1, *kind[5:]))
        try:
            writer.identity(rejected_owner, (kind.st_uid,))
        except writer.WriterLeaseRefused:
            pass
        else:
            raise AssertionError("Untrusted anchor owner accepted")
print("PASS Compose plans hold both locks and apply/rollback refuse either Bash-compatible tenant lease before sampling")
PY
printf 'PASS wrong mode, owner, symlink and replaced inode refused\n'
