#!/usr/bin/env bash
# Verify both modes using the same Caddy adapter as production. Set CADDY_BIN to
# a local Caddy binary to run without Docker.
set -euo pipefail

root="$(cd "$(dirname "$0")/.." && pwd)"
legacy=staging.fooderist.com
alias_host=app-staging.sofrapiwas.com
grep -Fq 'STAGING_APP_ALIAS: "${STAGING_APP_ALIAS:-}"' "$root/docker-compose.prod.yml"

adapt() {
  local alias_address="$1"
  export STAGING_DOMAIN="$legacy"
  export STAGING_APP_ALIAS="$alias_address"
  export SOFRA_DOMAIN=sofrapiwas.com
  export SOFRA_WWW_DOMAIN=www.sofrapiwas.com
  export SOFRA_STAGING_DOMAIN=staging.sofrapiwas.com
  if [[ -n "${CADDY_BIN:-}" ]]; then
    # The tenant route directory is mounted at an absolute path on the box.
    # Preserve the committed empty-directory fixture when using a host binary.
    sed "s@/etc/caddy/tenants/@$root/caddy-tenants/@" "$root/Caddyfile.staging" |
      "$CADDY_BIN" adapt --adapter caddyfile --config -
  else
    docker run --rm --network none \
      -e STAGING_DOMAIN -e STAGING_APP_ALIAS -e SOFRA_DOMAIN \
      -e SOFRA_WWW_DOMAIN -e SOFRA_STAGING_DOMAIN \
      -v "$root/Caddyfile.staging:/etc/caddy/Caddyfile:ro" \
      -v "$root/caddy-tenants:/etc/caddy/tenants:ro" \
      caddy:2-alpine caddy adapt --adapter caddyfile --config /etc/caddy/Caddyfile
  fi
}

disabled="$(adapt "")"
enabled="$(adapt "$alias_host")"
jq -en --arg legacy "$legacy" --arg alias "$alias_host" \
  --argjson disabled "$disabled" --argjson enabled "$enabled" '
    def sites($address):
      [.apps.http.servers[] | select(.listen | index($address)) | .routes[]];
    def host($name):
      [ .[] | select(any(.match[]?; any(.host[]?; . == $name))) ];
    def https_site($name):
      sites(":443") | host($name) |
      if length == 1 then .[0] else error("Expected one HTTPS site for " + $name) end;
    def routes:
      .handle[0].routes;
    # Caddy numbers mutually exclusive handle groups across the complete file.
    # Their generated names can move as host sorting changes.
    def normalize_groups:
      map(if has("group") then .group = "classic" else . end);
    def noindex_on_alias:
      .match == [{"not": [{"host": [$legacy]}]}] and
        any(.handle[]?; .handler == "headers"
          and .response.set["X-Robots-Tag"] == ["noindex, nofollow, noarchive"]);
    ($disabled | https_site($legacy) | routes) as $old |
    ($enabled | https_site($legacy)) as $shared |
    ($shared | routes) as $current |
    ($disabled | sites(":443") | host($alias) | length == 0) and
    ($disabled | sites(":80") | length == 0) and
    ($enabled | https_site($alias)) == $shared and
    ($enabled | https_site("staging.sofrapiwas.com")) != $shared and
    ($current | length > 0) and
    (($old | normalize_groups) == ($current | normalize_groups)) and
    ($current | any(.[]; noindex_on_alias))
  ' >/dev/null

echo 'Classic staging alias is absent when unset and shares the legacy HTTPS routes when enabled'
