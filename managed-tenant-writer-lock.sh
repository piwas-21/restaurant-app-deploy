#!/usr/bin/env bash
# Source from the deploy checkout. Order: existing host deploy lock, tenant lease, Caddy.
acquire_managed_tenant_writer_lock() {
  local slug=$1 expected status=0
  case "$slug" in
    kebabdilhan|pidegrill-preview) ;;
    *) echo 'ERROR: this tenant has no managed writer lease' >&2; return 1 ;;
  esac
  # Do not replace a descriptor owned by the caller. The standard outer lock uses 8.
  if { : <&7; } 2>/dev/null; then
    echo 'ERROR: descriptor 7 is in use before acquiring the managed writer lease' >&2
    return 1
  fi
  expected=$(python3 ./tenants/managed_writer_lease.py "$slug") || return 1
  exec 7< "tenants/writer-leases/$slug/." || return 1
  flock -n -E 75 7 || status=$?
  if (( status != 0 )); then
    exec 7<&-
    echo "ERROR: could not acquire the managed writer lease for '$slug'; retry after the current writer finishes" >&2
    return "$status"
  fi
  if ! python3 ./tenants/managed_writer_lease.py "$slug" --verify-fd 7 --expected "$expected"; then
    exec 7<&-
    return 1
  fi
}
