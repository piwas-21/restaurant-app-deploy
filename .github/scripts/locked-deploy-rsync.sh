#!/usr/bin/env bash
# Run the real static/registry rsync receiver under the existing box locks.
set -euo pipefail

# The normal first-time bootstrap already puts caddy-lifecycle.sh and its
# directory under /opt/rumi/deploy. This wrapper stays in the Actions checkout.
receiver=$(cat <<'RECEIVER'
flock -w 300 -E 99 /tmp/rumi-deploy.lock bash -c '
  set -euo pipefail
  cd /opt/rumi/deploy
  source ./caddy-lifecycle.sh
  receive_locked() {
    require_clear_caddy_activation || return 1
    rsync "$@"
  }
  with_caddy_lifecycle_lock receive_locked "$@"
' deploy-rsync
RECEIVER
)
exec rsync --rsync-path="$receiver" "$@"
