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

caddy_config() {
  docker compose -f docker-compose.prod.yml exec -T caddy caddy "$1" --config /etc/caddy/Caddyfile
}

finish_caddy_route_update() {
  local status=$1 route=$2 pending=$3 restore=$4 reload_attempted=$5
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
    if "$reload_attempted" && ! caddy_config reload; then
      echo "ERROR: previous file restored for '$route', but Caddy did not confirm the rollback; inspect before retrying" >&2
      exit 1
    fi
    echo "ERROR: Caddy route update failed; restored previous file state for '$route'" >&2
  fi
  rm -r -- "$pending" || exit 1
  exit "$status"
}

# Run under with_caddy_lifecycle_lock. An optional renderer receives the output path.
# With no renderer, remove the route. Stop before taking down the tenant on failure.
update_tenant_caddy_route() (
  local slug=$1 renderer=${2:-} pending
  local route="caddy-tenants/$slug.caddy" restore=false reload_attempted=false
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
  trap 'finish_caddy_route_update "$?" "$route" "$pending" "$restore" "$reload_attempted"' EXIT
  trap 'exit 130' INT
  trap 'exit 143' TERM
  if [[ -f "$route" ]]; then
    cp -p -- "$route" "$pending/previous" || return 1
  fi

  if [[ -n "$renderer" ]]; then
    "$renderer" "$pending/replacement" || return 1
    restore=true
    mv -f -- "$pending/replacement" "$route" || return 1
  else
    restore=true
    rm -- "$route" || return 1
  fi

  caddy_config validate || return 1
  reload_attempted=true
  caddy_config reload || return 1
  restore=false
  echo "   applied Caddy route update for '$slug'"
)
