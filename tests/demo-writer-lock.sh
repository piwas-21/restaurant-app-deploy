#!/usr/bin/env bash
set -euo pipefail

here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
fixture=$(mktemp -d)
trap 'rm -r -- "$fixture"' EXIT
cp "$here/../"{caddy-lifecycle,demo-writer-lock,deprovision-tenant,provision-tenant,refresh-tenant-images,tenant-feature-flags}.sh "$fixture/"
cd "$fixture"
mkdir bin tenants caddy-tenants
export PATH="$fixture/bin:$PATH"
printf 'BOX_ROLE=staging\n' > .env
printf 'baseline route\n' > caddy-tenants/demo.caddy
: > legacy-deploy-lock
cat > tenants/registry.yml <<'YAML'
tenants:
  demo:
    box: staging
    managed: scripts
    status: active
    compose_project: tenant-demo
    frontend_tag: tenant-demo
  other:
    box: prod
    managed: scripts
    frontend_tag: unrelated
YAML
cat > bin/docker <<'DOCKER'
#!/usr/bin/env bash
printf 'unexpected Docker invocation\n' > docker-invoked
exit 67
DOCKER
chmod +x bin/docker

# shellcheck source=demo-writer-lock.sh
source ./demo-writer-lock.sh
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
  [[ ! -e docker-invoked && $(< caddy-tenants/demo.caddy) == 'baseline route' ]]
}

check_held() {
  local lock status=0
  for lock in "$@"; do
    flock -n -E 99 "$lock" true || status=$?
    [[ "$status" == 99 ]] || return 1
    status=0
  done
}

# A distinct deploy descriptor comes first, so an already wrapped caller never retakes it.
(
  flock -n 8
  acquire_demo_writer_lock
  with_caddy_lifecycle_lock check_held legacy-deploy-lock tenants caddy-tenants
) 8< legacy-deploy-lock

(
  flock -n 8
  flock -n 6
  expect_refusal 99 'acquire the Demo writer lock' bash ./provision-tenant.sh demo
  expect_refusal 99 'acquire the Demo writer lock' bash ./provision-tenant.sh demo --runtime-branding-only
  expect_refusal 99 'acquire the Demo writer lock' bash ./deprovision-tenant.sh demo
  expect_refusal 1 'failed to refresh: frontend-demo' bash ./refresh-tenant-images.sh frontend tenant-demo
  expect_refusal 1 "belongs on box 'prod'" bash ./provision-tenant.sh other
  expect_refusal 1 "belongs on box 'prod'" bash ./deprovision-tenant.sh other
  bash ./refresh-tenant-images.sh frontend unrelated > operation.log
  grep -Fq 'nothing to refresh' operation.log
) 8< legacy-deploy-lock 6< tenants

flock -n tenants true
[[ ! -e docker-invoked && $(< caddy-tenants/demo.caddy) == 'baseline route' ]]
printf 'Demo writer contention, lock order, scope and release passed\n'

# A caller's unrelated descriptor must survive refusal.
printf 'reserved descriptor\n' > descriptor
(
  status=0
  acquire_demo_writer_lock > operation.log 2>&1 || status=$?
  [[ "$status" == 1 && $(cat <&7) == 'reserved descriptor' ]]
  grep -Fq 'descriptor 7 is already in use' operation.log
) 7< descriptor
