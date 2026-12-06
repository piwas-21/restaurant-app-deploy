#!/usr/bin/env bash
# Exercise the exact route transaction without any Docker, Caddy or tenant writes.
set -euo pipefail

root=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
fixture=$(mktemp -d)
trap 'rm -r -- "$fixture"' EXIT
cd "$fixture"
mkdir -p caddy-tenants tenants/templates
cp "$root"/{caddy-lifecycle,demo-writer-lock,tenant-caddy-route,ingress-canary-compose,refresh-demo-caddy-route,demo-frontend-selector-route,switch-demo-ingress-route}.sh .
cp "$root"/tenants/templates/{site.caddy.tpl,demo-frontend-selector.caddy.inc} tenants/templates/
touch Caddyfile.staging host.lock reloads

# shellcheck source=switch-demo-ingress-route.sh
source ./switch-demo-ingress-route.sh
route=caddy-tenants/demo.caddy
test_domain=demo.example.invalid
read_demo_domain() { printf '%s\n' "$test_domain"; }
read_caddy_runtime() { [[ "$1" == peer ]] && printf 'fixture-peer-runtime\n'; }
read_route_snapshot() { sha256sum "$route" Caddyfile.staging | sha256sum; }
validate_tenant_caddy_candidate() { [[ -s "$2/replacement" ]]; }
validate_demo_shadow_and_snapshot() {
  # switch_ingress_locked supplies the snapshot to its callbacks.
  # shellcheck disable=SC2154
  [[ "$2" == peer && $(read_route_snapshot) == "$snapshot" && ! -e reject-shadow ]]
}
reload_tenant_caddy_routes() { cp "$route" active.caddy && printf 'reload\n' >> reloads; }
verify_ingress_runtime() {
  cmp -s "$route" active.caddy || return 1
  if [[ -e reject-peer ]] && grep -Fq 'reverse_proxy sofra-ingress-demo-backend:8080 {' "$route"; then
    return 1
  fi
  printf '%064d\n' 0
}

if [[ $(uname) == Darwin ]]; then
  chmod() {
    local reference=$1 target=$2
    command chmod "$(command stat -f '%Lp' "${reference#--reference=}")" "$target"
  }
fi

locked_switch() (
  flock -n 8 && acquire_demo_writer_lock && with_caddy_lifecycle_lock switch_ingress_locked "$@"
) 8< host.lock

refuse() {
  local diagnostic=$1
  shift
  if "$@" > refusal 2>&1; then
    printf 'Expected ingress route refusal\n' >&2
    return 1
  fi
  grep -Fq "$diagnostic" refusal
}

# canonical_demo_route uses this variable.
# shellcheck disable=SC2034
demo_domain=$test_domain
render_demo_selector_route original.caddy
render_demo_selector_route peer.caddy sofra-ingress-demo-backend
cp original.caddy "$route"
cp original.caddy active.caddy

sed 's/reverse_proxy backend-demo:8080 {/reverse_proxy sofra-ingress-demo-backend:8080 {/' original.caddy |
  cmp -s peer.caddy -
if render_demo_selector_route invalid.caddy other-tenant; then
  printf 'Expected refusal of an unapproved upstream\n' >&2
  exit 1
fi

plan=$(locked_switch --plan peer)
[[ ! -s reloads ]]

mkdir caddy-tenants/.demo-frontend-handover
refuse 'resolve the active Demo frontend handover' locked_switch --apply peer "${plan##* }"
rmdir caddy-tenants/.demo-frontend-handover
printf 'base changed\n' > Caddyfile.staging
refuse 'route plan changed' locked_switch --apply peer "${plan##* }"
[[ ! -s reloads ]]

plan=$(locked_switch --plan peer)
touch reject-shadow
if locked_switch --apply peer "${plan##* }"; then
  printf 'Expected rejection of invalid cold config\n' >&2
  exit 1
fi
rm reject-shadow
[[ ! -s reloads ]]

touch reject-peer
refuse 'restored previous file state' locked_switch --apply peer "${plan##* }"
[[ $(wc -l < reloads) -eq 2 ]]
cmp original.caddy "$route"
cmp original.caddy active.caddy
rm reject-peer

locked_switch --apply peer "${plan##* }"
cmp peer.caddy "$route"
cmp peer.caddy active.caddy
reverse=$(locked_switch --plan default)
locked_switch --apply default "${reverse##* }"
cmp original.caddy "$route"
cmp original.caddy active.caddy
[[ $(wc -l < reloads) -eq 4 ]]

printf '# route drift\n' >> "$route"
refuse 'exact installed Demo selector' locked_switch --plan peer
[[ $(wc -l < reloads) -eq 4 ]]
