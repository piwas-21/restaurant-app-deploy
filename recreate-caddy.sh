#!/usr/bin/env bash
set -euo pipefail

cd "$(dirname "$0")"
# shellcheck source=ingress-canary-compose.sh
source ./ingress-canary-compose.sh
# shellcheck source=caddy-lifecycle.sh
source ./caddy-lifecycle.sh

recreate_edge_caddy() {
  require_clear_caddy_activation || return 1
  require_no_demo_frontend_handover || return 1
  select_edge_compose || return 1
  # Apply the mounted configuration without pulling or recreating application services.
  "${EDGE_COMPOSE[@]}" up -d --no-deps --pull never --force-recreate caddy
}

with_caddy_lifecycle_lock recreate_edge_caddy
