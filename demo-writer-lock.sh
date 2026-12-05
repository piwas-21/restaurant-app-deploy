#!/usr/bin/env bash
# Source from the deploy checkout. Order: existing deploy lock, Demo writer, Caddy.
# The deploy checkout's tenants directory stays in place during static sync and teardown.
lock_demo_writer() {
  local status=0
  if [[ ! -d tenants || -L tenants ]]; then
    echo 'ERROR: Demo writer lock requires the deploy tenants directory' >&2
    return 1
  fi
  # Operator-supplied descriptors must stay open. Published deploy and Caddy locks use 8 and 9.
  if { : <&7; } 2>/dev/null; then
    echo 'ERROR: descriptor 7 is already in use before acquiring the Demo writer lock' >&2
    return 1
  fi
  exec 7< tenants || return 1
  flock -n -E 99 7 || status=$?
  if (( status != 0 )); then
    exec 7<&-
    echo 'ERROR: could not acquire the Demo writer lock; retry after the current writer finishes' >&2
    return "$status"
  fi
  if [[ ! -d tenants || -L tenants || ( -d /proc/self/fd && ! tenants -ef /proc/self/fd/7 ) ]]; then
    exec 7<&-
    echo 'ERROR: the Demo writer lock directory changed while acquiring it' >&2
    return 1
  fi
}

acquire_demo_writer_lock() {
  lock_demo_writer || return "$?"
  if [[ -e caddy-tenants/.demo-frontend-handover || -L caddy-tenants/.demo-frontend-handover ]]; then
    exec 7<&-
    echo 'ERROR: resolve the active Demo frontend handover before ordinary Demo writes' >&2
    return 1
  fi
}

# Route-changing operations cannot silently replace the installed stable route.
# Ordinary image and Compose refreshes use only acquire_demo_writer_lock.
require_demo_route_without_selector() {
  local current=caddy-tenants/demo.caddy
  if [[ -L "$current" || ( -e "$current" && ! -f "$current" ) ]]; then
    echo 'ERROR: unexpected Demo route file' >&2
    return 1
  fi
  if [[ -f "$current" ]]; then
    local status=0
    grep -Fq '@demoCandidate file {' "$current" || status=$?
    if (( status == 0 )); then
      echo 'ERROR: remove the reviewed Demo frontend selector before rewriting or retiring this route' >&2
      return 1
    fi
    [[ "$status" == 1 ]] || return 1
  fi
}
