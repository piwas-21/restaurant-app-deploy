#!/usr/bin/env bash
# Verify both modes using the same Caddy adapter as production. Set CADDY_BIN to
# a local Caddy binary to run without Docker.
set -euo pipefail

root="$(cd "$(dirname "$0")/.." && pwd)"
scratch=$(mktemp -d)
trap 'rm -rf -- "$scratch"' EXIT

if [[ -z "${CADDY_BIN:-}" ]]; then
  CADDY_BIN=$(command -v caddy || true)
  if [[ -z "$CADDY_BIN" ]]; then
    # CI runs on Linux, so the existing image's Caddy binary can run locally.
    CADDY_BIN="$scratch/caddy"
    docker run --rm --network none --entrypoint /bin/cat caddy:2-alpine /usr/bin/caddy > "$CADDY_BIN"
    chmod 700 "$CADDY_BIN"
  fi
fi

legacy=staging.fooderist.com
alias_host=app-staging.sofrapiwas.com
grep -Fq "STAGING_APP_ALIAS: \"\${STAGING_APP_ALIAS:-}\"" "$root/docker-compose.prod.yml"

adapt() {
  local alias_address="$1"
  export STAGING_DOMAIN="$legacy"
  export STAGING_APP_ALIAS="$alias_address"
  export SOFRA_DOMAIN=sofrapiwas.com
  export SOFRA_WWW_DOMAIN=www.sofrapiwas.com
  export SOFRA_STAGING_DOMAIN=staging.sofrapiwas.com
  # Resolve the production import to the local, committed placeholder.
  sed "s@/etc/caddy/tenants/@$root/caddy-tenants/@" "$root/Caddyfile.staging" |
    "$CADDY_BIN" adapt --adapter caddyfile --config -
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
    def hsts_writers:
      [.. | objects | select(.handler? == "headers"
        and (.response.set // {} | has("Strict-Transport-Security")))];
    def hsts_default:
      hsts_writers | length == 1 and
        .[0].response.require.headers == {"Strict-Transport-Security": null} and
        .[0].response.set["Strict-Transport-Security"] ==
          ["max-age=63072000; includeSubDomains; preload"];
    ($disabled | https_site($legacy) | routes) as $old |
    ($enabled | https_site($legacy)) as $shared |
    ($shared | routes) as $current |
    ($current | map(has("group")) | index(true)) as $first_handler |
    ($disabled | sites(":443") | host($alias) | length == 0) and
    ($disabled | sites(":80") | length == 0) and
    ($enabled | https_site($alias)) == $shared and
    ($enabled | https_site("staging.sofrapiwas.com")) != $shared and
    ($current | length > 0) and
    (($old | normalize_groups) == ($current | normalize_groups)) and
    ($current | any(.[]; noindex_on_alias)) and
    ($current | hsts_default) and
    ($first_handler != null and ($current[:$first_handler] | hsts_default)) and
    ($enabled | https_site("staging.sofrapiwas.com") | hsts_writers | length == 0) and
    ($enabled | https_site("sofrapiwas.com") | hsts_writers | length == 0)
  ' >/dev/null

echo 'Classic staging shares the alias routes and defaults HSTS only when the response has no policy'
python3 "$root/tests/caddy-hsts-fixture.py" "$root" "$CADDY_BIN" "$scratch"
python3 -I -B "$root/tests/caddy-handover-readback-fixture.py" "$root" "$CADDY_BIN"
