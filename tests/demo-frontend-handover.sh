#!/usr/bin/env bash
set -euo pipefail

repo=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
fixture=$(mktemp -d)
trap 'rm -r -- "$fixture"' EXIT
cd "$fixture"
mkdir -p caddy-tenants tenants/templates
cp "$repo"/{handover-demo-frontend,refresh-demo-caddy-route,caddy-lifecycle,demo-writer-lock,ingress-canary-compose,tenant-caddy-route,demo-frontend-selector-route}.sh .
cp "$repo/tenants/templates/"{site.caddy.tpl,demo-frontend-selector.caddy.inc} tenants/templates/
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
      [[ $(umask) == 0022 && ! -e interrupt-after-arm ]] || return 1
      touch alternate
      ;;
    direct:candidate) [[ ! -e unready && -f alternate ]] ;;
    direct:prior) [[ -f incumbent ]] ;;
    loaded:*) cmp -s "$route" active.caddy ;;
    incumbent:*)
      [[ -f incumbent && ! -e reject-prior && ! -e "$state/selected" ]] &&
        { [[ ! -s identity ]] && printf '%064d\n' 0 || cat identity; }
      ;;
    select:candidate) [[ -f alternate ]] && touch "$state/selected" ;;
    select:prior) rm -f "$state/selected" ;;
    edge:prior) [[ -f incumbent && ! -e reject-prior && ! -e "$state/selected" ]] ;;
    edge:candidate) [[ -f alternate && ! -e reject-candidate && -f "$state/selected" ]] ;;
    edge:candidate-current)
      [[ -f alternate && ! -e reject-candidate ]] && cmp -s "$state/candidate.caddy" active.caddy ;;
    remove:*) [[ -f incumbent && ! -e reject-drain && ! -e "$state/selected" ]] && rm -f alternate ;;
    finish:*) [[ ! -e alternate ]] && rm -r "$state" ;;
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

refuse locked_roll --apply "$digest" "$old_revision"
[[ ! -e "$state" && ! -e alternate && ! -s reloads ]]

plan=$(locked_roll --plan-selector)
refuse locked_roll --install-selector "$old_revision"
[[ ! -e "$state" && ! -e alternate && ! -s reloads ]]
printf '%064d\n' 1 > identity
refuse locked_roll --install-selector "${plan##* }"
[[ ! -s reloads ]]
rm identity
locked_roll --install-selector "${plan##* }"
cmp "$route" active.caddy
cp "$route" selector.caddy
[[ $(< reloads) == reload ]]
grep -Fq 'reverse_proxy backend-demo:8080 {' selector.caddy
grep -Fq 'reverse_proxy @demoCandidate frontend-demo-b:3000' selector.caddy
refuse require_demo_route_without_selector
: > reloads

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
cmp selector.caddy "$route"
cmp selector.caddy active.caddy
[[ -f alternate && -d "$state" && ! -s reloads ]]
refuse acquire_demo_writer_lock
refuse require_no_demo_frontend_handover
locked_roll --rollback
[[ ! -e alternate && ! -e "$state" && ! -s reloads ]]
rm unready

touch reject-candidate
refuse locked_roll --apply "$digest" "$old_revision"
[[ -f alternate && -d "$state" && ! -e "$state/selected" && ! -s reloads ]]
cmp selector.caddy active.caddy
locked_roll --rollback
rm reject-candidate

(
  umask 002
  locked_roll --apply "$digest" "$old_revision"
  [[ $(umask) == 0002 ]]
)
[[ -f incumbent && -f alternate && -f "$state/selected" && ! -s reloads ]]
cmp selector.caddy "$route"
cmp selector.caddy active.caddy
refuse acquire_demo_writer_lock
refuse locked_roll --plan-remove-selector
touch reject-drain
refuse locked_roll --rollback
[[ ! -e "$state/selected" && -e alternate && ! -s reloads ]]
rm reject-drain
locked_roll --rollback
cmp selector.caddy active.caddy
[[ -f incumbent && ! -e alternate && ! -e "$state" && ! -s reloads ]]

plan=$(locked_roll --plan-remove-selector)
locked_roll --remove-selector "${plan##* }"
cmp original.caddy active.caddy
require_demo_route_without_selector
[[ $(< reloads) == reload ]]

# A staged handover recorded by the preceding deployed version stays reversible.
mkdir -m 700 "$state"
cp original.caddy "$state/prior.caddy"
sed 's/frontend-demo:3000/frontend-demo-b:3000/g' original.caddy > "$state/candidate.caddy"
cp "$state/candidate.caddy" "$route"
cp "$route" active.caddy
touch alternate
: > reloads
locked_roll --rollback
cmp original.caddy active.caddy
[[ -f incumbent && ! -e alternate && ! -e "$state" && $(< reloads) == reload ]]

python3 -B "$repo/tests/demo-frontend-handover-adapter.py"
echo 'Demo handover controls passed'
