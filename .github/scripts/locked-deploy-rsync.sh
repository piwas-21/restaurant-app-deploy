#!/usr/bin/env bash
# Run the real static/registry rsync receiver under the existing box locks.
set -euo pipefail

# openrsync splits --rsync-path before SSH rejoins its command arguments. Keep
# the receiver on one line without quoted argument boundaries. The bootstrapped
# box uses Bash and already has the Caddy lifecycle helper and directory.
receiver='test x${BASH_VERSION:+bash} = xbash && set -euo pipefail && cd /opt/rumi/deploy'
receiver+=' && { test -e /tmp/rumi-deploy.lock || : >>/tmp/rumi-deploy.lock; }'
receiver+=' && exec 8</tmp/rumi-deploy.lock && flock -w 300 -E 99 8'
receiver+=' && . ./caddy-lifecycle.sh'
receiver+=' && exec 9<caddy-tenants && flock -w 30 -E 99 9'
receiver+=' && require_clear_caddy_activation && rsync'
exec rsync --rsync-path="$receiver" "$@"
