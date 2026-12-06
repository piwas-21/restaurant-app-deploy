#!/usr/bin/env bash
# Change only the API upstream in the installed staging Demo selector.
set -euo pipefail

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
  cd -- "$(dirname -- "${BASH_SOURCE[0]}")"
fi
# shellcheck source=refresh-demo-caddy-route.sh
source ./refresh-demo-caddy-route.sh
# shellcheck source=demo-frontend-selector-route.sh
source ./demo-frontend-selector-route.sh

render_ingress_route() {
  local output=$1
  render_demo_selector_route "$output" "$next_upstream" && chmod --reference="$route" "$output"
}

verify_ingress_runtime() {
  local reserved_ip
  select_edge_compose || return 1
  reserved_ip=$DEMO_INGRESS_EDGE_IP
  [[ -n "$reserved_ip" ]] &&
    python3 -I -B tenants/demo_frontend_handover.py ingress-peer "$demo_domain" "$reserved_ip"
}

verify_expected_route() {
  local upstream=$1
  render_demo_selector_route /dev/stdout "$upstream" | cmp -s "$route" - &&
    [[ $(verify_ingress_runtime) == "$incumbent_hash" ]]
}

verify_ingress_candidate() {
  local pending=$1
  [[ $(sha256sum < "$pending/replacement") == "$candidate_hash" ]] &&
    validate_demo_shadow_and_snapshot "$pending" peer &&
    verify_expected_route "$previous_upstream"
}

verify_ingress_applied() { verify_expected_route "$next_upstream"; }
verify_ingress_restored() { verify_expected_route "$previous_upstream"; }

switch_ingress_locked() {
  local operation=$1 target=$2 expected=${3:-}
  local demo_domain runtime_fingerprint snapshot incumbent_hash previous_upstream next_upstream candidate_hash plan_hash
  require_clear_caddy_activation && require_no_demo_frontend_handover || return 1
  [[ -f "$route" && ! -L "$route" && -f "$cold_base" && ! -L "$cold_base" ]] ||
    { stop 'expected regular Demo route and staging Caddy base'; return 1; }
  if [[ "$target" == peer ]]; then
    previous_upstream=backend-demo
    next_upstream=sofra-ingress-demo-backend
  else
    previous_upstream=sofra-ingress-demo-backend
    next_upstream=backend-demo
  fi
  demo_domain=$(read_demo_domain) || return 1
  if ! render_demo_selector_route /dev/stdout "$previous_upstream" | cmp -s "$route" -; then
    stop 'expected the exact installed Demo selector and opposite API upstream'
    return 1
  fi
  runtime_fingerprint=$(read_caddy_runtime peer) || return 1
  snapshot=$(read_route_snapshot "$runtime_fingerprint") || return 1
  incumbent_hash=$(verify_ingress_runtime) || return 1
  [[ "$incumbent_hash" =~ ^[0-9a-f]{64}$ ]] || return 1
  candidate_hash=$(render_demo_selector_route /dev/stdout "$next_upstream" | sha256sum) || return 1
  plan_hash=$(printf '%s\n' "$target" "$snapshot" "$incumbent_hash" "$candidate_hash" | sha256sum)
  plan_hash=${plan_hash%% *}
  if [[ "$operation" == --plan ]]; then
    printf 'Demo ingress %s route plan digest %s\n' "$target" "$plan_hash"
    return 0
  fi
  [[ "$plan_hash" == "$expected" ]] || { stop 'Demo ingress route plan changed; rerun the plan'; return 1; }
  update_tenant_caddy_route demo render_ingress_route verify_ingress_candidate \
    verify_ingress_applied verify_ingress_restored
}

main_ingress_route() {
  local operation=${1:-} target=${2:-} expected=${3:-} lock=/tmp/rumi-deploy.lock
  case "$operation:$target:$#" in
    --plan:peer:2|--plan:default:2) ;;
    --apply:peer:3|--apply:default:3) [[ "$expected" =~ ^[0-9a-f]{64}$ ]] || return 2 ;;
    *) stop 'usage ./switch-demo-ingress-route.sh --plan peer|default | --apply peer|default PLAN_DIGEST'; return 2 ;;
  esac
  [[ "$PWD" == /opt/rumi/deploy && -f .env && ! -L .env ]] &&
    [[ $(grep '^BOX_ROLE=' .env) == BOX_ROLE=staging ]] &&
    [[ -f "$tenant_dir/.provisioned" && ! -L "$tenant_dir/.provisioned" ]] &&
    [[ -d caddy-tenants && ! -L caddy-tenants && -f "$lock" && ! -L "$lock" ]] ||
    { stop 'requires the existing staging Demo and deploy lock'; return 1; }
  if [[ ${DOCKER_HOST+x}${DOCKER_CONTEXT+x}${DOCKER_CONFIG+x}${COMPOSE_FILE+x}${COMPOSE_ENV_FILES+x}${COMPOSE_PROFILES+x}${COMPOSE_DISABLE_ENV_FILE+x}${COMPOSE_PROJECT_NAME+x}${COMPOSE_PATH_SEPARATOR+x}${SOFRA_DEMO_INGRESS_CADDY_IP+x} ]]; then
    stop 'refusing Docker and Compose environment overrides'
    return 1
  fi
  (
    flock -w 30 8 && [[ "$lock" -ef /proc/self/fd/8 ]] || return 1
    acquire_demo_writer_lock || return "$?"
    with_caddy_lifecycle_lock switch_ingress_locked "$@"
  ) 8< "$lock"
}

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
  main_ingress_route "$@"
fi
