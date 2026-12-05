#!/usr/bin/env bash
# Source from /opt/rumi/deploy. Lock the directory mounted at /etc/caddy/tenants.
# Commands holding /tmp/rumi-deploy.lock can enter this gate in that order.

with_caddy_lifecycle_lock() (
  if ! flock -w 30 9; then
    echo 'ERROR: could not acquire the Caddy lifecycle lock within 30 seconds; retry after the current operation' >&2
    return 1
  fi
  "$@"
) 9< caddy-tenants

# Check under the lifecycle lock before publishing a route or starting Caddy.
require_clear_caddy_activation() {
  local marker
  for marker in caddy-tenants/.*.*/activating; do
    [[ -f "$marker" ]] || continue
    echo "ERROR: an interrupted Caddy activation needs review at '$marker'" >&2
    return 1
  done
  return 0
}

require_no_demo_frontend_handover() {
  if [[ -e caddy-tenants/.demo-frontend-handover || -L caddy-tenants/.demo-frontend-handover ]]; then
    echo 'ERROR: resolve the active Demo frontend handover before recreating Caddy' >&2
    return 1
  fi
}

caddy_exec() {
  docker compose -f docker-compose.prod.yml exec -T caddy "$@"
}

validate_tenant_caddy_candidate() {
  local route=$1 pending=$2 fragment
  mkdir -- "$pending/routes" || return 1
  for fragment in caddy-tenants/*.caddy; do
    [[ "$fragment" != "$route" && ( -e "$fragment" || -L "$fragment" ) ]] || continue
    [[ -f "$fragment" && ! -L "$fragment" ]] || {
      echo "ERROR: refusing to copy unexpected Caddy route file '$fragment'" >&2
      return 1
    }
    cp -p -- "$fragment" "$pending/routes/" || return 1
  done
  if [[ -f "$pending/replacement" ]]; then
    cp -p -- "$pending/replacement" "$pending/routes/${route##*/}" || return 1
  fi

  # Adapt the mounted base file in the running container. The shadow directory is
  # visible through the existing bind mount but excluded from the live import.
  caddy_exec sh -eu -c '
    candidate=$(awk -v candidate_import="$1" '\''
      /^[[:space:]]*import[[:space:]]+\/etc\/caddy\/tenants\/\*\.caddy[[:space:]]*$/ {
        print "import " candidate_import
        matched++
        next
      }
      { print }
      END { if (matched != 1) exit 1 }
    '\'' /etc/caddy/Caddyfile) || {
      echo "ERROR: expected one managed-tenant import in the running Caddyfile" >&2
      exit 1
    }
    printf "%s\n" "$candidate" | caddy validate --config - --adapter caddyfile
  ' sh "/etc/caddy/tenants/${pending##*/}/routes/*.caddy"
}

reload_tenant_caddy_routes() {
  caddy_exec caddy reload --config /etc/caddy/Caddyfile
}

finish_caddy_route_update() {
  local status=$1 route=$2 pending=$3 restore=$4 reload_attempted=$5
  local check_restored=$6
  trap - EXIT INT TERM
  if "$restore"; then
    if [[ -f "$pending/previous" ]]; then
      if ! cp -p -- "$pending/previous" "$pending/restore" || ! mv -f -- "$pending/restore" "$route"; then
        echo "ERROR: could not restore '$route'; previous file remains at '$pending/previous'" >&2
        exit 1
      fi
    elif ! rm -f -- "$route"; then
      echo "ERROR: could not remove unpublished route '$route'" >&2
      exit 1
    fi

    # A failed exec can lose the reload acknowledgement after Caddy applies it.
    if "$reload_attempted" && ! reload_tenant_caddy_routes; then
      echo "ERROR: previous file restored for '$route', but Caddy did not confirm the rollback; inspect before retrying" >&2
      exit 1
    fi
    if [[ -n "$check_restored" ]] && ! "$check_restored" "$pending"; then
      echo "ERROR: previous file restored for '$route', but serving readback did not confirm the rollback" >&2
      exit 1
    fi
    echo "ERROR: Caddy route update failed; restored previous file state for '$route'" >&2
  fi
  rm -r -- "$pending" || exit 1
  exit "$status"
}

# Run under with_caddy_lifecycle_lock. An optional renderer receives the output path.
# An optional additional check receives the prepared transaction directory.
# For a verified handover, provide both serving readback functions. Each receives
# the transaction directory under the same lock, with the activation marker present.
# Readbacks must be bounded and read-only.
# With no renderer, remove the route. Stop before taking down the tenant on failure.
update_tenant_caddy_route() (
  local slug=$1 renderer=${2:-} check_candidate=${3:-} pending
  local check_live=${4:-} check_restored=${5:-}
  local route="caddy-tenants/$slug.caddy" restore=false reload_attempted=false
  [[ "$slug" =~ ^[a-z0-9][a-z0-9-]{1,30}$ ]] || { echo 'ERROR: invalid Caddy tenant slug' >&2; return 1; }
  if [[ -n "$check_live" || -n "$check_restored" ]] &&
     { [[ -z "$check_live" || -z "$check_restored" ]] || ! declare -F "$check_live" "$check_restored" >/dev/null; }; then
    echo 'ERROR: a verified Caddy handover requires both candidate and rollback readback functions' >&2
    return 1
  fi
  require_clear_caddy_activation || return 1
  if [[ -L "$route" || ( -e "$route" && ! -f "$route" ) ]]; then
    echo "ERROR: refusing to replace unexpected Caddy route file '$route'" >&2
    return 1
  fi
  if [[ -z "$renderer" && ! -f "$route" ]]; then
    echo '   skip: no caddy block present'
    return 0
  fi

  # The import glob excludes this directory. Keep both versions on the same filesystem.
  pending=$(mktemp -d "caddy-tenants/.$slug.XXXXXXXX") || return 1
  trap 'finish_caddy_route_update "$?" "$route" "$pending" "$restore" "$reload_attempted" "$check_restored"' EXIT
  trap 'exit 130' INT
  trap 'exit 143' TERM
  if [[ -f "$route" ]]; then
    cp -p -- "$route" "$pending/previous" || return 1
  fi

  if [[ -n "$renderer" ]]; then
    "$renderer" "$pending/replacement" || return 1
    [[ -f "$pending/replacement" && ! -L "$pending/replacement" ]] || return 1
  fi

  # With the same mounted base, either fragment is restartable if the updater
  # is interrupted during publication.
  validate_tenant_caddy_candidate "$route" "$pending" || return 1
  if [[ -n "$check_candidate" ]]; then
    "$check_candidate" "$pending" || return 1
  fi
  printf '%s\n' "$route" > "$pending/activating" || return 1
  restore=true
  if [[ -n "$renderer" ]]; then
    mv -f -- "$pending/replacement" "$route" || return 1
  else
    rm -- "$route" || return 1
  fi

  reload_attempted=true
  reload_tenant_caddy_routes || return 1
  if [[ -n "$check_live" ]] && ! "$check_live" "$pending"; then
    echo "ERROR: serving readback did not confirm the updated route for '$slug'" >&2
    return 1
  fi
  restore=false
  echo "   applied Caddy route update for '$slug'"
)
