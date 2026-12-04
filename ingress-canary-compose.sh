#!/usr/bin/env bash
# Resolve the existing Demo canary overlays. Source from the deploy checkout.

compose_file_is_set() {
  local env_file=$1
  [[ ${COMPOSE_FILE+x} == x ]] ||
    { [[ -f "$env_file" ]] && grep -Eq '^[[:space:]]*(export[[:space:]]+)?COMPOSE_FILE[[:space:]]*=' "$env_file"; }
}

demo_ingress_route_uses_peer() {
  local route=$1
  [[ -f "$route" ]] &&
    grep -Eq '^[[:space:]]*reverse_proxy[[:space:]]+sofra-ingress-demo-backend:8080[[:space:]]*\{' "$route"
}

require_no_routed_demo_peer() {
  if demo_ingress_route_uses_peer caddy-tenants/demo.caddy; then
    echo 'ERROR: the existing Demo ingress route requires its staging edge overlay' >&2
    return 1
  fi
}

select_edge_compose() {
  EDGE_COMPOSE=(docker compose -f docker-compose.prod.yml)
  DEMO_INGRESS_EDGE_IP=
  local overlay=tenants/ingress-canary-demo/edge.yml configuration

  if ! compose_file_is_set .env; then
    require_no_routed_demo_peer
    return
  fi

  # Let Compose parse dotenv syntax. Retain only the non-secret phase settings.
  configuration=$(docker compose -f docker-compose.prod.yml config --environment 2>/dev/null |
    grep -E '^(BOX_ROLE|COMPOSE_FILE|SOFRA_DEMO_INGRESS_CADDY_IP)=') || {
    echo 'ERROR: could not read the edge Compose phase' >&2
    return 1
  }
  if ! grep -Eq '^COMPOSE_FILE=.*ingress-canary-demo/' <<< "$configuration"; then
    require_no_routed_demo_peer
    return
  fi
  if ! grep -Fxq "COMPOSE_FILE=docker-compose.prod.yml:$overlay" <<< "$configuration" ||
      ! grep -Fxq 'BOX_ROLE=staging' <<< "$configuration"; then
    echo 'ERROR: select the exact Demo edge overlay on the staging box' >&2
    return 1
  fi
  DEMO_INGRESS_EDGE_IP=$(sed -n 's/^SOFRA_DEMO_INGRESS_CADDY_IP=//p' <<< "$configuration")
  if [[ -z "$DEMO_INGRESS_EDGE_IP" ]]; then
    echo 'ERROR: the Demo edge overlay requires its reserved Caddy address' >&2
    return 1
  fi
  EDGE_COMPOSE+=(-f "$overlay")
}

demo_ingress_api_upstream() {
  local slug=$1 tenant_dir=$2 previous_route=$3
  local peer=sofra-ingress-demo-backend selection='' strict=false routed=false
  if [[ "$slug" != demo ]]; then
    printf 'backend-%s\n' "$slug"
    return 0
  fi

  demo_ingress_route_uses_peer "$previous_route" && routed=true
  if compose_file_is_set "$tenant_dir/.env"; then
    selection=$(cd "$tenant_dir" && docker compose config --environment 2>/dev/null |
      sed -n 's/^COMPOSE_FILE=//p') || {
      echo 'ERROR: could not read Demo Compose. Verify the exact Demo managed peer phase and manifests.' >&2
      return 1
    }
  fi
  local prefix="docker-compose.yml:$PWD/tenants/ingress-canary-demo/backend-peer.yml"
  case "$selection" in
    "$prefix") ;;
    "$prefix:$PWD/tenants/ingress-canary-demo/backend-strict.yml")
      if ! "$routed"; then
        echo 'ERROR: Demo must use its dedicated Caddy upstream before enabling strict ingress' >&2
        return 1
      fi
      strict=true
      ;;
    *)
      if "$routed" || [[ "$selection" == *ingress-canary-demo/* ]]; then
        echo 'ERROR: select the exact Demo managed peer phase' >&2
        return 1
      fi
      ;;
  esac

  if ! "$routed"; then
    printf 'backend-%s\n' "$slug"
    return 0
  fi
  if ! select_edge_compose || [[ -z "$DEMO_INGRESS_EDGE_IP" ]]; then
    echo 'ERROR: the existing Demo ingress route requires its staging edge overlay' >&2
    return 1
  fi

  # Render through the same Compose entry point as pull, up, and down.
  if ! (cd "$tenant_dir" && docker compose config --format json backend-demo 2>/dev/null) |
      python3 -c '
import json, sys

project = json.load(sys.stdin)
network = project.get("networks", {}).get("demo_ingress", {})
backend = project.get("services", {}).get("backend-demo", {})
attachments = backend.get("networks", {})
aliases = (attachments.get("demo_ingress") or {}).get("aliases", [])
trusted = backend.get("environment", {}).get("ForwardedHeaders__TrustedIngressIp")
expected = sys.argv[1] if sys.argv[2] == "true" else None
sys.exit(not (
    network.get("external") is True
    and network.get("name") == "sofra_ingress_demo"
    and "rumi" in attachments
    and sys.argv[3] in aliases
    and not backend.get("ports")
    and trusted == expected
))
' "$DEMO_INGRESS_EDGE_IP" "$strict" "$peer" 2>/dev/null; then
    echo 'ERROR: Demo Compose does not retain the approved ingress peer and trust phase' >&2
    return 1
  fi
  printf '%s\n' "$peer"
}
