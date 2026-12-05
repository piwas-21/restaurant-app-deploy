#!/usr/bin/env bash
# Only for the existing staging Demo. Protect the rollback slot until reconciled.
set -euo pipefail

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
  cd -- "$(dirname -- "${BASH_SOURCE[0]}")"
fi
# shellcheck source=refresh-demo-caddy-route.sh
source ./refresh-demo-caddy-route.sh

# shellcheck source=demo-frontend-selector-route.sh
source ./demo-frontend-selector-route.sh

state=caddy-tenants/.demo-frontend-handover
adapter=tenants/demo_frontend_handover.py

run_adapter() {
  python3 -I -B "$adapter" "$@"
}

no_handover_state() {
  [[ ! -e "$state" && ! -L "$state" ]]
}

has_expected_selector_route() {
  render_demo_selector_route /dev/stdout | cmp -s "$route" -
}

render_selector_installation() {
  local output=$1
  if [[ "$selector_direction" == install ]]; then
    render_demo_selector_route "$output" || return 1
  else
    canonical_demo_route "$output" || return 1
  fi
  chmod --reference="$route" "$output"
}

verify_selector_installation_candidate() {
  local pending=$1
  [[ $(sha256sum < "$pending/replacement") == "$selector_hash" ]] &&
    validate_demo_shadow_and_snapshot "$pending" &&
    verify_selector_installation_serving
}

verify_selector_installation_serving() {
  run_adapter loaded && [[ $(run_adapter incumbent "$demo_domain") == "$incumbent_hash" ]]
}

manage_selector_installation() {
  local operation=$1 expected=${2:-} selector_direction selector_hash incumbent_hash plan
  no_handover_state || { stop 'resolve the Demo handover before changing the selector installation'; return 1; }
  case "$operation" in
    --plan-selector|--install-selector)
      selector_direction=install
      canonical_demo_route /dev/stdout | cmp -s "$route" - || return 1
      selector_hash=$(render_demo_selector_route /dev/stdout | sha256sum) || return 1
      ;;
    --plan-remove-selector|--remove-selector)
      selector_direction=remove
      has_expected_selector_route || return 1
      selector_hash=$(canonical_demo_route /dev/stdout | sha256sum) || return 1
      ;;
    *) return 1 ;;
  esac
  run_adapter loaded || return 1
  incumbent_hash=$(run_adapter incumbent "$demo_domain") || return 1
  [[ "$incumbent_hash" =~ ^[a-f0-9]{64}$ ]] || return 1
  plan=$(printf '%s\n' "$selector_direction" "$snapshot" "$selector_hash" "$incumbent_hash" | sha256sum) || return 1
  plan=${plan%% *}
  if [[ "$operation" == --plan-* ]]; then
    printf 'Demo selector %s plan digest %s\n' "$selector_direction" "$plan"
    return 0
  fi
  [[ "$expected" == "$plan" ]] || { stop 'Demo selector plan changed; rerun the plan'; return 1; }
  update_tenant_caddy_route demo render_selector_installation verify_selector_installation_candidate \
    verify_selector_installation_serving verify_selector_installation_serving
}

render_handover_route() {
  local output=$1
  cp -p -- "$state/$next_route.caddy" "$output"
}

verify_handover_ready() {
  local pending=$1
  cmp -s "$state/$next_route.caddy" "$pending/replacement" &&
    cmp -s "$state/$previous_route.caddy" "$pending/previous" &&
    validate_demo_shadow_and_snapshot "$pending" &&
    run_adapter direct "$next_route" || return 1
  if [[ "$next_route" == candidate ]]; then
    run_adapter edge prior || return 1
  fi
}

verify_handover_candidate() {
  local pending=$1
  [[ -f "$pending/activating" ]] && run_adapter edge "$next_route"
}

verify_handover_restored() {
  local pending=$1 restored=$previous_route
  if [[ "$restored" == candidate ]]; then restored=candidate-current; fi
  [[ -f "$pending/activating" ]] && run_adapter edge "$restored"
}

handover_route_transaction() {
  local next_route=$1 previous_route=$2
  case "$next_route:$previous_route" in
    candidate:prior|prior:candidate) ;;
    *) stop 'expected a Demo frontend route transaction between candidate and prior'; return 1 ;;
  esac
  update_tenant_caddy_route demo render_handover_route verify_handover_ready \
    verify_handover_candidate verify_handover_restored >/dev/null 2>&1 ||
    stop 'Demo frontend activation failed. Keep the saved handover state and inspect the route before retrying.'
}

apply_demo_frontend_handover() {
  local digest=$1 revision=$2
  has_expected_selector_route ||
    { stop 'install the reviewed Demo frontend selector before handover'; return 1; }
  no_handover_state ||
    { stop 'an existing Demo frontend handover needs operator review or rollback'; return 1; }
  run_adapter loaded && run_adapter arm "$digest" "$revision" "$demo_domain" || return 1
  run_adapter prepare || return 1
  run_adapter direct candidate && run_adapter edge prior || return 1
  if ! run_adapter select candidate || ! run_adapter edge candidate; then
    if ! run_adapter select prior || ! run_adapter edge prior; then
      stop 'Demo candidate and incumbent readback failed; preserve both slots and reconcile under the lease'
      return 1
    fi
    stop 'Demo candidate verification failed; incumbent is selected and standby is retained for rollback cleanup'
    return 1
  fi
  printf 'Demo frontend handover verified at %s (%s)\n' "$revision" "$digest"
}

rollback_legacy_demo_frontend() {
  canonical_demo_route /dev/stdout | cmp -s "$state/prior.caddy" - || return 1
  if ! cmp -s "$state/prior.caddy" "$route"; then
    [[ -f "$state/candidate.caddy" && ! -L "$state/candidate.caddy" ]] &&
      cmp -s "$state/candidate.caddy" "$route" || return 1
    handover_route_transaction prior candidate || return 1
  fi
  run_adapter edge prior && run_adapter remove legacy
}

rollback_demo_frontend_handover() {
  [[ -d "$state" && ! -L "$state" && $(stat -c '%a:%u' "$state") == "700:$(id -u)" ]] &&
    [[ -f "$state/prior.caddy" && ! -L "$state/prior.caddy" ]] || return 1
  if has_expected_selector_route && cmp -s "$state/prior.caddy" "$route"; then
    run_adapter select prior && run_adapter edge prior && run_adapter remove || return 1
  else
    rollback_legacy_demo_frontend || return 1
  fi
  run_adapter finish || return 1
  echo 'Prior Demo frontend verified and alternate slot removed'
}

handover_demo_locked() {
  local operation=$1
  shift
  local demo_domain runtime_fingerprint snapshot
  require_clear_caddy_activation && require_default_demo_ingress || return 1
  [[ -f "$route" && ! -L "$route" && -f "$cold_base" && ! -L "$cold_base" ]] || return 1
  demo_domain=$(read_demo_domain 2>/dev/null) || return 1
  runtime_fingerprint=$(read_caddy_runtime) || return 1
  snapshot=$(read_route_snapshot "$runtime_fingerprint") || return 1
  case "$operation" in
    # Rollback requires archive directories without group or world write access.
    --apply) (umask 022; apply_demo_frontend_handover "$@") ;;
    --rollback) rollback_demo_frontend_handover ;;
    *) manage_selector_installation "$operation" "$@" ;;
  esac
}

main_handover() {
  local operation=${1:-} digest=${2:-} revision=${3:-}
  case "$operation:$#" in
    --apply:3)
      [[ "$digest" =~ ^sha256:[a-f0-9]{64}$ && "$revision" =~ ^[a-f0-9]{40}$ ]] || return 2 ;;
    --rollback:1|--plan-selector:1|--plan-remove-selector:1) ;;
    --install-selector:2|--remove-selector:2) [[ "$digest" =~ ^[a-f0-9]{64}$ ]] || return 2 ;;
    *) stop 'usage ./handover-demo-frontend.sh --apply DIGEST REVISION | --rollback | --plan-selector | --install-selector HASH | --plan-remove-selector | --remove-selector HASH'; return 2 ;;
  esac
  [[ "$PWD" == /opt/rumi/deploy && -f .env && ! -L .env ]] &&
    [[ $(grep '^BOX_ROLE=' .env) == BOX_ROLE=staging ]] &&
    [[ -f "$tenant_dir/.provisioned" && ! -L "$tenant_dir/.provisioned" ]] &&
    [[ -d caddy-tenants && ! -L caddy-tenants ]] || stop 'requires the existing staging Demo' || return 1
  if [[ ${DOCKER_HOST+x}${DOCKER_CONTEXT+x}${DOCKER_CONFIG+x}${COMPOSE_ENV_FILES+x}${COMPOSE_DISABLE_ENV_FILE+x}${COMPOSE_PROJECT_NAME+x}${COMPOSE_PATH_SEPARATOR+x} ]]; then
    stop 'refusing Docker or Compose environment overrides'
    return 1
  fi
  local deploy_lock=/tmp/rumi-deploy.lock
  [[ -f "$deploy_lock" && ! -L "$deploy_lock" ]] || return 1
  (
    flock -w 30 8 && [[ "$deploy_lock" -ef /proc/self/fd/8 ]] || return 1
    lock_demo_writer || return "$?"
    with_caddy_lifecycle_lock handover_demo_locked "$@"
  ) 8< "$deploy_lock"
}

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
  main_handover "$@"
fi
