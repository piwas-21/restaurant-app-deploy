#!/usr/bin/env bash
# Only for the existing staging Demo. Protect the rollback slot until reconciled.
set -euo pipefail

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
  cd -- "$(dirname -- "${BASH_SOURCE[0]}")"
fi
# shellcheck source=refresh-demo-caddy-route.sh
source ./refresh-demo-caddy-route.sh

state=caddy-tenants/.demo-frontend-handover
adapter=tenants/demo_frontend_handover.py

run_adapter() {
  python3 -I -B "$adapter" "$@"
}

write_candidate_route() {
  [[ -f "$state/assets.caddy" && ! -L "$state/assets.caddy" ]] || return 1
  awk -v asset_file="$state/assets.caddy" '
    $0 == "\thandle {" {
      while ((asset_status = getline asset < asset_file) > 0) print asset
      if (asset_status < 0) exit 1
      close(asset_file)
      found++
    }
    /^\t\treverse_proxy frontend-demo:3000$/ {
      sub("frontend-demo:3000", "frontend-demo-b:3000")
      changed++
    }
    { print }
    END { if (found != 1 || changed != 2) exit 1 }
  ' "$state/prior.caddy" > "$state/candidate.caddy"
  chmod --reference="$state/prior.caddy" "$state/candidate.caddy"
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
  canonical_demo_route /dev/stdout | cmp -s "$route" - ||
    stop 'expected the canonical Demo route on the original frontend' || return 1
  [[ ! -e "$state" && ! -L "$state" ]] ||
    stop 'an existing Demo frontend handover needs operator review or rollback' || return 1
  run_adapter arm "$digest" "$revision" "$demo_domain" || return 1
  run_adapter prepare || return 1
  write_candidate_route || return 1
  handover_route_transaction candidate prior || return 1
  printf 'Demo frontend handover verified at %s (%s)\n' "$revision" "$digest"
}

rollback_demo_frontend_handover() {
  [[ -d "$state" && ! -L "$state" && $(stat -c '%a:%u' "$state") == "700:$(id -u)" ]] &&
    [[ -f "$state/prior.caddy" && ! -L "$state/prior.caddy" ]] &&
    canonical_demo_route /dev/stdout | cmp -s "$state/prior.caddy" - || return 1
  if ! cmp -s "$state/prior.caddy" "$route"; then
    [[ -f "$state/candidate.caddy" && ! -L "$state/candidate.caddy" ]] &&
      cmp -s "$state/candidate.caddy" "$route" || return 1
    handover_route_transaction prior candidate || return 1
  fi
  run_adapter edge prior && run_adapter remove || return 1
  rm -r -- "$state" || return 1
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
  if [[ "$operation" == --apply ]]; then
    apply_demo_frontend_handover "$@"
  else
    rollback_demo_frontend_handover
  fi
}

main_handover() {
  local operation=${1:-} digest=${2:-} revision=${3:-}
  case "$operation:$#" in
    --apply:3)
      [[ "$digest" =~ ^sha256:[a-f0-9]{64}$ && "$revision" =~ ^[a-f0-9]{40}$ ]] || return 2 ;;
    --rollback:1) ;;
    *) stop 'usage ./handover-demo-frontend.sh --apply DIGEST REVISION | --rollback'; return 2 ;;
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
