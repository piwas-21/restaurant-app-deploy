#!/usr/bin/env bash
# Disposable fixture for the actual route transaction and box lock.
set -euo pipefail

here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
fixture=$(mktemp -d)
trap 'rm -r -- "$fixture"' EXIT
cd "$fixture"
mkdir bin caddy-tenants
export PATH="$fixture/bin:$PATH"
unset BACKEND_TAG FRONTEND_TAG IMAGE_TAG COMPOSE_FILE
cp "$here/../"{caddy-lifecycle,deploy,ingress-canary-compose,recreate-caddy,tenant-feature-flags}.sh .
printf 'BACKEND_TAG=fixture\nFRONTEND_TAG=fixture\n' > .env
printf '{}\n' > app-secrets.json

cat > bin/docker <<'DOCKER'
#!/usr/bin/env bash
set -euo pipefail
case "$*" in
  'compose -f docker-compose.prod.yml config'|'compose -f docker-compose.prod.yml pull'|\
  'compose -f docker-compose.prod.yml ps'|'image prune -f'|'run --rm --entrypoint sh '*) exit 0 ;;
esac

# Take a second open of the same directory as the direct operator command.
status=0
flock -n -E 99 caddy-tenants true || status=$?
[[ $status == 99 ]] || { echo 'Caddy operation escaped the directory lock' >&2; exit 2; }
case "$*" in
  'compose -f docker-compose.prod.yml up -d')
    printf 'stack startup %s\n' "$(cat disk.Caddyfile)" >> startup-calls
    exit 0
    ;;
  'compose -f docker-compose.prod.yml up -d --no-deps --pull never --force-recreate caddy')
    printf 'Caddy recreation %s\n' "$(cat disk.Caddyfile)" >> startup-calls
    exit 0
    ;;
esac
[[ "$*" == 'compose -f docker-compose.prod.yml exec -T caddy '* ]]
current=absent
if [[ -f caddy-tenants/demo.caddy ]]; then
  current=$(cat caddy-tenants/demo.caddy)
fi
case "$7" in
  sh)
    [[ "$*" == *'caddy validate --config - --adapter caddyfile'* ]]
    shadow=${!#}
    [[ "$shadow" == /etc/caddy/tenants/.*.*/routes/'*.caddy' ]]
    shadow=${shadow#/etc/caddy/tenants/}
    shadow="caddy-tenants/${shadow%/*.caddy}"
    [[ $(cat "$shadow/sibling.caddy") == 'other tenant' ]]
    proposed=absent
    [[ ! -f "$shadow/demo.caddy" ]] || proposed=$(cat "$shadow/demo.caddy")
    printf 'validate %s\n' "$proposed" >> calls
    [[ "$current" == "$(cat active)" ]]
    if grep -qx 'invalid' "$shadow/"*.caddy; then
      exit 1
    fi
    ;;
  caddy)
    [[ "$*" == 'compose -f docker-compose.prod.yml exec -T caddy caddy reload --config /etc/caddy/Caddyfile' ]]
    printf 'reload %s\n' "$current" >> calls
    if [[ -f crash-before-reload ]]; then
      kill -KILL "$PPID"
      exit 137
    fi
    if [[ -f acknowledge-without-serving && "$current" == "$(< acknowledge-without-serving)" ]]; then
      exit 0
    fi
    # Apply before simulating a lost acknowledgement to test true rollback.
    printf '%s\n' "$current" > active
    if [[ -f refuse-next-reload ]]; then
      rm -- refuse-next-reload
      exit 1
    fi
    [[ ! -f refuse-reloads ]]
    ;;
  *) exit 2 ;;
esac
DOCKER
chmod +x bin/docker

# shellcheck source=caddy-lifecycle.sh
source "$here/../caddy-lifecycle.sh"

render() {
  local destination=$1
  printf '%s\n' "$contents" > "$destination"
}
broken_renderer() {
  local destination=$1
  render "$destination"
  return 1
}
assert_calls() {
  local expected=$1
  [[ $(cat calls) == "$expected" ]]
}
assert_state() {
  local expected=$1
  [[ $(cat caddy-tenants/demo.caddy) == "$expected" && $(cat active) == "$expected" ]]
  [[ $(cat caddy-tenants/sibling.caddy) == 'other tenant' ]]
}
refuse() {
  local status=0
  with_caddy_lifecycle_lock update_tenant_caddy_route "$@" || status=$?
  [[ $status == 1 ]]
}

check_readback_boundary() {
  local pending=$1 status=0
  flock -n -E 99 caddy-tenants true || status=$?
  [[ "$status" == 99 && -f "$pending/activating" ]]
}

read_candidate() {
  local pending=$1
  check_readback_boundary "$pending" || return 1
  printf 'read candidate\n' >> calls
  [[ $(< active) == "$contents" && ! -f refuse-candidate-readback ]]
}

read_previous() {
  local pending=$1
  check_readback_boundary "$pending" || return 1
  printf 'read previous\n' >> calls
  cmp -s "$pending/previous" active
}

printf 'original\n' > caddy-tenants/demo.caddy
printf 'other tenant\n' > caddy-tenants/sibling.caddy
printf 'original\n' > active
chmod 640 caddy-tenants/demo.caddy
cp -p caddy-tenants/demo.caddy expected-original

: > calls
contents=replacement
refuse demo broken_renderer
assert_state original
[[ ! -s calls ]]

contents=invalid
refuse demo render
assert_state original
assert_calls 'validate invalid'
cmp -s caddy-tenants/demo.caddy expected-original
[[ -z $(find caddy-tenants -maxdepth 1 -type d -name '.demo.*' -print) ]]

: > calls
refuse never-published render
[[ ! -e caddy-tenants/never-published.caddy && $(cat active) == original ]]

: > calls
: > refuse-next-reload
contents=replacement
refuse demo render
assert_state original
cmp -s caddy-tenants/demo.caddy expected-original
assert_calls $'validate replacement\nreload replacement\nreload original'

: > calls
: > refuse-next-reload
refuse demo
assert_state original
assert_calls $'validate absent\nreload absent\nreload original'

: > calls
: > refuse-reloads
refuse demo render 2> rollback.log
assert_state original
assert_calls $'validate replacement\nreload replacement\nreload original'
grep -Fq 'did not confirm the rollback' rollback.log
previous_files=(caddy-tenants/.demo.*/previous)
[[ ${#previous_files[@]} == 1 ]]
cmp -s "${previous_files[0]}" expected-original
rm -- refuse-reloads
refuse demo render 2> interrupted.log
grep -q 'interrupted Caddy activation needs review' interrupted.log
mv -- "${previous_files[0]%/previous}" rollback-artifacts

: > calls
with_caddy_lifecycle_lock update_tenant_caddy_route demo render
assert_state replacement
assert_calls $'validate replacement\nreload replacement'

: > calls
: > crash-before-reload
contents=restartable
status=0
with_caddy_lifecycle_lock update_tenant_caddy_route demo render 2> crash.log || status=$?
rm -- crash-before-reload
[[ $status == 137 ]]
[[ $(cat caddy-tenants/demo.caddy) == restartable && $(cat active) == replacement ]]
assert_calls $'validate restartable\nreload restartable'
pending=$(find caddy-tenants -maxdepth 1 -type d -name '.demo.*' -print)
[[ $(cat "$pending/activating") == caddy-tenants/demo.caddy ]]
[[ $(cat "$pending/previous") == replacement ]]
refuse demo 2> interrupted.log
grep -q 'interrupted Caddy activation needs review' interrupted.log

# A static sync can replace the base after the fragment has been validated against
# the running one. Neither operator command may start Caddy while the marker exists.
printf 'synced base\n' > disk.Caddyfile
for script in recreate-caddy.sh deploy.sh; do
  status=0
  bash "$script" > "$script.log" 2>&1 || status=$?
  [[ $status == 1 && ! -e startup-calls ]]
  grep -Fq "$pending/activating" "$script.log"
done
[[ $(cat caddy-tenants/demo.caddy) == restartable && $(cat active) == replacement ]]
assert_calls $'validate restartable\nreload restartable'

# Simulate operator reconciliation, retaining the transaction evidence. Both
# controlled paths can start again with no activation pending and use the lock.
mv -- "$pending" crash-artifacts
printf 'reconciled base\n' > disk.Caddyfile
bash recreate-caddy.sh > recreate-caddy.sh.log 2>&1
bash deploy.sh > deploy.sh.log 2>&1
[[ $(cat startup-calls) == $'Caddy recreation reconciled base\nstack startup reconciled base' ]]
cp caddy-tenants/demo.caddy active
assert_state restartable

: > calls
with_caddy_lifecycle_lock update_tenant_caddy_route demo
[[ ! -e caddy-tenants/demo.caddy && $(cat active) == absent ]]
assert_calls $'validate absent\nreload absent'

: > calls
with_caddy_lifecycle_lock update_tenant_caddy_route demo
[[ ! -s calls ]]

# Serving checks run under the same lock as publication and cleanup.
printf 'original\n' > caddy-tenants/demo.caddy
printf 'original\n' > active
contents=replacement
refuse demo render '' read_candidate 2> callbacks.log
grep -Fq 'requires both candidate and rollback readback functions' callbacks.log
refuse demo render '' read_candidate missing_callback
assert_state original
[[ ! -s calls ]]

with_caddy_lifecycle_lock update_tenant_caddy_route demo render '' read_candidate read_previous
assert_state replacement
assert_calls $'validate replacement\nreload replacement\nread candidate'
require_clear_caddy_activation

# A lost reload acknowledgement still requires a serving readback of the rollback.
contents=next
: > calls
: > refuse-next-reload
refuse demo render '' read_candidate read_previous
assert_state replacement
assert_calls $'validate next\nreload next\nreload replacement\nread previous'
require_clear_caddy_activation

: > calls
: > refuse-candidate-readback
refuse demo render '' read_candidate read_previous 2> callbacks.log
grep -Fq 'serving readback did not confirm the updated route' callbacks.log
assert_state replacement
assert_calls $'validate next\nreload next\nread candidate\nreload replacement\nread previous'
require_clear_caddy_activation

# A successful reload acknowledgement without the previous service leaves evidence
# and blocks another route change.
: > calls
printf 'replacement\n' > acknowledge-without-serving
refuse demo render '' read_candidate read_previous 2> callbacks.log
grep -Fq 'serving readback did not confirm the rollback' callbacks.log
[[ $(< caddy-tenants/demo.caddy) == replacement && $(< active) == next ]]
assert_calls $'validate next\nreload next\nread candidate\nreload replacement\nread previous'
pending=$(find caddy-tenants -maxdepth 1 -type d -name '.demo.*' -print)
[[ -f "$pending/activating" && $(< "$pending/previous") == replacement ]]
refuse demo render 2> callbacks.log
grep -Fq 'interrupted Caddy activation needs review' callbacks.log
assert_calls $'validate next\nreload next\nread candidate\nreload replacement\nread previous'

# Validate the direct manual Caddy wrapper uses the same inode and closes on exit.
flock -n -E 99 caddy-tenants bash -c 'status=0; flock -n -E 99 caddy-tenants true || status=$?; [[ $status == 99 ]]'
flock -n -E 99 caddy-tenants true

echo 'Caddy lifecycle tests passed'
