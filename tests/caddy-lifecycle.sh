#!/usr/bin/env bash
# Disposable fixture for the actual route transaction and box lock.
set -euo pipefail

here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
fixture=$(mktemp -d)
trap 'rm -r -- "$fixture"' EXIT
cd "$fixture"
mkdir bin caddy-tenants
export PATH="$fixture/bin:$PATH"

cat > bin/docker <<'DOCKER'
#!/usr/bin/env bash
set -euo pipefail
[[ "$*" == 'compose -f docker-compose.prod.yml exec -T caddy '* ]]

# Take a second open of the same directory as the direct operator command.
status=0
flock -n -E 99 caddy-tenants true || status=$?
[[ $status == 99 ]] || { echo 'Caddy operation escaped the directory lock' >&2; exit 2; }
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

render() { printf '%s\n' "$contents" > "$1"; }
broken_renderer() { render "$1"; return 1; }
assert_calls() { [[ $(cat calls) == "$1" ]]; }
assert_state() {
  [[ $(cat caddy-tenants/demo.caddy) == "$1" && $(cat active) == "$1" ]]
  [[ $(cat caddy-tenants/sibling.caddy) == 'other tenant' ]]
}
refuse() {
  local status=0
  with_caddy_lifecycle_lock update_tenant_caddy_route "$@" || status=$?
  [[ $status == 1 ]]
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
# A cold start uses the already-validated on-disk fragment. Preserve the transaction
# evidence before the operator re-opens lifecycle updates.
cp caddy-tenants/demo.caddy active
mv -- "$pending" crash-artifacts
assert_state restartable

: > calls
with_caddy_lifecycle_lock update_tenant_caddy_route demo
[[ ! -e caddy-tenants/demo.caddy && $(cat active) == absent ]]
assert_calls $'validate absent\nreload absent'

: > calls
with_caddy_lifecycle_lock update_tenant_caddy_route demo
[[ ! -s calls ]]

# Validate the direct manual Caddy wrapper uses the same inode and closes on exit.
flock -n -E 99 caddy-tenants bash -c 'status=0; flock -n -E 99 caddy-tenants true || status=$?; [[ $status == 99 ]]'
flock -n -E 99 caddy-tenants true

echo 'Caddy lifecycle tests passed'
