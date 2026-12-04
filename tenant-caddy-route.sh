#!/usr/bin/env bash
# Source from the deploy checkout after selecting and validating the tenant route inputs.

require_tenant_preview_caddy_template() {
  [[ -s tenants/templates/preview-guard.caddy.tpl ]] &&
    grep -q '^[[:space:]]*# __PREVIEW_GUARD__$' tenants/templates/site.caddy.tpl || {
    echo 'ERROR: missing preview Caddy guard or template marker' >&2
    return 1
  }
}

render_tenant_caddy_route() {
  local output=$1 slug=$2 domain=$3 status=$4 upstream=$5 alias
  local preview_caddy=()
  shift 5
  if [[ "$status" == preview ]]; then
    require_tenant_preview_caddy_template || return 1
    preview_caddy=(-e '/^[[:space:]]*# __PREVIEW_GUARD__$/r tenants/templates/preview-guard.caddy.tpl')
  fi
  sed -e "s|reverse_proxy backend-__SLUG__:8080 {|reverse_proxy ${upstream}:8080 {|" \
      -e "s|__SLUG__|${slug}|g" \
      -e "s|__DOMAIN__|${domain}|g" \
      ${preview_caddy[@]+"${preview_caddy[@]}"} \
      tenants/templates/site.caddy.tpl > "$output" || return 1
  for alias in "$@"; do
    cat >> "$output" <<CADDY || return 1

# Alias -> canonical. A redirect, not a proxy: the frontend bundle bakes
# NEXT_PUBLIC_* for one origin (see the alias note in provision-tenant.sh).
${alias} {
	# Preserve POST bodies for printer registration, acknowledgements and telemetry.
	redir https://${domain}{uri} 308
}
CADDY
    echo "   alias: ${alias} -> https://${domain}"
  done
}
