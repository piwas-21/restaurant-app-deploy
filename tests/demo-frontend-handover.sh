#!/usr/bin/env bash
set -euo pipefail

repo=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
fixture=$(mktemp -d)
trap 'rm -r -- "$fixture"' EXIT
cd "$fixture"
mkdir -p caddy-tenants tenants/templates
cp "$repo"/{handover-demo-frontend,refresh-demo-caddy-route,caddy-lifecycle,demo-writer-lock,ingress-canary-compose,tenant-caddy-route}.sh .
cp "$repo/tenants/templates/site.caddy.tpl" tenants/templates/
touch Caddyfile.staging host.lock

# shellcheck source=handover-demo-frontend.sh
source ./handover-demo-frontend.sh
domain=demo.example.invalid
read_demo_domain() { printf '%s\n' "$domain"; }
read_caddy_runtime() { printf 'fixture-runtime\n'; }
read_route_snapshot() { sha256sum < "$route"; }
validate_tenant_caddy_candidate() {
  local pending=$2
  [[ -s "$pending/replacement" ]]
}
validate_demo_shadow_and_snapshot() { [[ $(read_route_snapshot) == "$snapshot" ]]; }
reload_tenant_caddy_routes() { cp "$route" active.caddy && printf 'reload\n' >> reloads; }
stat() {
  if [[ $(uname) == Darwin ]]; then
    local format_arg=$2 entry=$3
    [[ "$format_arg" == '%a:%u' ]] && command stat -f '%Lp:%u' "$entry"
  else
    command stat "$@"
  fi
}
chmod() {
  local reference=$1 target=${2:-}
  if [[ "$reference" == --reference=* && $(uname) == Darwin ]]; then
    command chmod "$(command stat -f '%Lp' "${reference#--reference=}")" "$target"
  else
    command chmod "$@"
  fi
}

run_adapter() {
  local step=$1 target=${2:-}
  case "$step:$target" in
    arm:*)
      [[ ! -e reject-preflight ]] || return 1
      mkdir -m 700 -- "$state"
      cp -p -- "$route" "$state/prior.caddy"
      ;;
    prepare:*)
      [[ ! -e interrupt-after-arm ]] || return 1
      : > "$state/assets.caddy"
      touch alternate
      ;;
    direct:candidate) [[ ! -e unready && -f alternate ]] ;;
    direct:prior) [[ -f incumbent ]] ;;
    edge:prior) [[ -f incumbent && ! -e reject-prior ]] && cmp -s original.caddy active.caddy ;;
    edge:candidate|edge:candidate-current)
      [[ -f alternate && ! -e reject-candidate ]] &&
        cmp -s "$state/candidate.caddy" active.caddy
      ;;
    remove:*) [[ -f incumbent ]] && rm -f alternate ;;
    *) return 1 ;;
  esac
}

locked_roll() (
  flock -n 8 && lock_demo_writer && with_caddy_lifecycle_lock handover_demo_locked "$@"
) 8< host.lock

refuse() {
  if "$@" > refusal 2>&1; then
    echo "Expected refusal" >&2
    return 1
  fi
}

old_revision=1111111111111111111111111111111111111111
digest=sha256:2222222222222222222222222222222222222222222222222222222222222222
render_tenant_caddy_route original.caddy demo "$domain" active backend-demo
cp original.caddy "$route"
cp original.caddy active.caddy
touch reloads incumbent

refuse handover_route_transaction candidate candidate
grep -Fq 'expected a Demo frontend route transaction between candidate and prior' refusal
[[ ! -s reloads ]]

touch reject-preflight
refuse locked_roll --apply "$digest" "$old_revision"
[[ ! -e "$state" && ! -e alternate && ! -s reloads ]]
rm reject-preflight

touch interrupt-after-arm
refuse locked_roll --apply "$digest" "$old_revision"
[[ -d "$state" && ! -e alternate && ! -s reloads ]]
locked_roll --rollback
[[ ! -e "$state" && ! -e alternate && ! -s reloads ]]
rm interrupt-after-arm

touch unready
refuse locked_roll --apply "$digest" "$old_revision"
cmp original.caddy "$route"
cmp original.caddy active.caddy
[[ -f alternate && -d "$state" && ! -s reloads ]]
refuse acquire_demo_writer_lock
refuse require_no_demo_frontend_handover
locked_roll --rollback
[[ ! -e alternate && ! -e "$state" && ! -s reloads ]]
rm unready

touch reject-candidate
refuse locked_roll --apply "$digest" "$old_revision"
[[ $(< reloads) == $'reload\nreload' ]]
cmp original.caddy active.caddy
locked_roll --rollback
rm reject-candidate

: > reloads
locked_roll --apply "$digest" "$old_revision"
[[ -f incumbent && -f alternate && -d "$state" && $(< reloads) == reload ]]
[[ $(grep -c 'reverse_proxy frontend-demo-b:3000' active.caddy) == 2 ]]
grep -Fq 'reverse_proxy backend-demo:8080 {' active.caddy
refuse acquire_demo_writer_lock
locked_roll --rollback
cmp original.caddy active.caddy
[[ -f incumbent && ! -e alternate && ! -e "$state" && $(< reloads) == $'reload\nreload' ]]

python3 -B "$repo/tests/demo-frontend-handover-adapter.py"
echo 'Demo handover controls passed'
