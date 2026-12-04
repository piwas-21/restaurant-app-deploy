#!/usr/bin/env bash
# Health-check a RUMI environment end-to-end from the outside. One command instead
# of hand-running curl/openssl each time.
#   ./verify-env.sh staging     # https://staging.fooderist.com
#   ./verify-env.sh prod        # https://www.rumirestaurant.ch
#   ./verify-env.sh https://any.host
#   ./verify-env.sh staging --dns-audit <origin-ipv4> <resolver-ipv4> <resolver-ipv4>
# Exit 0 iff the frontend and /api/health return 200, allowing one locale redirect.
# In DNS audit mode the local route and both resolver answers must also agree.
# Prints cert and build identity.
set -uo pipefail

case "${1:-}" in
  staging) HOST="https://staging.fooderist.com" ;;
  prod)    HOST="https://www.rumirestaurant.ch" ;;
  https://*) HOST="$1" ;;
  *) echo "usage: $0 <staging|prod|https://host>" >&2; exit 2 ;;
esac
DOMAIN="${HOST#https://}"
TLS_ADDRESS="$DOMAIN"
CURL_OPTIONS=(-sS)
DNS_OK=true

is_ipv4() {
  local address="$1" octet
  local -a octets
  [[ "$address" =~ ^[0-9]{1,3}(\.[0-9]{1,3}){3}$ ]] || return 1
  IFS=. read -r -a octets <<< "$address"
  for octet in "${octets[@]}"; do
    [[ "$octet" == 0 || "$octet" != 0* ]] && (( octet <= 255 )) || return 1
  done
}

audit_local_resolution() {
  local expected="$1" remote rc=0
  remote=$(curl -q -sS --noproxy '*' --ipv4 --max-time 12 \
    -o /dev/null -w '%{remote_ip}' "$HOST/api/health" 2>/dev/null) || rc=$?
  if [[ "$rc" == 6 ]]; then
    echo "   DNS local: lookup failed"
  elif [[ "$remote" == "$expected" ]]; then
    echo "   DNS local: connection used $expected"
    return 0
  elif is_ipv4 "$remote"; then
    echo "   DNS local: connection used $remote, expected $expected"
  else
    echo "   DNS local: connection address unavailable (curl exit $rc)"
  fi
  return 1
}

audit_dns_resolver() {
  local resolver="$1" expected="$2" reply status answers
  if ! reply=$(dig "@$resolver" "$DOMAIN." A +time=2 +tries=1 +noall +comments +answer 2>/dev/null); then
    echo "   DNS $resolver: query failed"
    return 1
  fi
  status=$(sed -nE 's/^;;.*status: ([A-Z]+),.*/\1/p' <<< "$reply")
  if [[ "$status" != NOERROR ]]; then
    echo "   DNS $resolver: no usable answer (${status:-missing status})"
    return 1
  fi
  answers=$(awk -v name="$DOMAIN." 'tolower($1) == name && $3 == "IN" && $4 == "A" {print $5}' <<< "$reply")
  if [[ "$answers" != "$expected" ]]; then
    echo "   DNS $resolver: expected a single A record for $expected"
    return 1
  fi
  echo "   DNS $resolver: A $expected"
}

if [[ $# != 1 ]]; then
  if [[ $# != 5 || "$2" != --dns-audit || "$4" == "$5" ]] ||
     [[ "$DOMAIN" != staging.fooderist.com && "$DOMAIN" != app-staging.sofrapiwas.com ]] ||
     ! is_ipv4 "$3" || ! is_ipv4 "$4" || ! is_ipv4 "$5"; then
    echo "usage: $0 <staging|https://app-staging.sofrapiwas.com> --dns-audit <origin-ipv4> <resolver-ipv4> <distinct-resolver-ipv4>" >&2
    exit 2
  fi
  TLS_ADDRESS="$3"
  CURL_OPTIONS=(-q -sS --noproxy '*' --resolve "$DOMAIN:443:$TLS_ADDRESS")
  echo "==> DNS audit for $DOMAIN"
  audit_local_resolution "$TLS_ADDRESS" || DNS_OK=false
  audit_dns_resolver "$4" "$TLS_ADDRESS" || DNS_OK=false
  audit_dns_resolver "$5" "$TLS_ADDRESS" || DNS_OK=false
  echo "==> Checking HTTPS at $TLS_ADDRESS using $DOMAIN for TLS and Host"
fi

# A bare "HTTP 000" is what got reported in deploy #146 and it says nothing: DNS,
# TCP and TLS failures all look identical from the outside. curl already knows
# which one it was, so probe() hands the exit code back with the status code.
# (It is returned through stdout, not a global — the caller runs this in a command
# substitution, i.e. a subshell, so a global assigned in here would be lost.)
probe() {
  local url="$1" out="" rc=0
  out=$(curl "${CURL_OPTIONS[@]}" -o /dev/null -w '%{http_code} %{redirect_url}' --max-time 12 "$url" 2>/dev/null) || rc=$?
  [[ -z "$out" ]] && out="000 "
  printf '%s %s %s' "${out%% *}" "$rc" "${out#* }"
  return 0
}

# Sets REASON rather than printing it: the caller needs the text inline in its own
# report line, so writing it here would be output this function does not own.
REASON=""
why() {
  local rc="$1"
  case "$rc" in
    6)  REASON="DNS — '$DOMAIN' does not resolve from here (wrong name, missing A record, or a local resolver cache)" ;;
    7)  REASON="TCP — nothing accepted a connection on :443" ;;
    28) REASON="timed out" ;;
    35|58|59|60|77|91)
        REASON="TLS — handshake/certificate failure. Caddy aborts an unknown SNI with 'tlsv1 alert internal error': is this host really a site address in the box's Caddyfile, and is its DNS zone one we control (ACME cannot issue for a *.megasrv.de box hostname)?" ;;
    *)  REASON="curl exit $rc" ;;
  esac
  return 0
}

echo "==> $HOST"
read -r FE FE_ERR FE_REDIRECT <<<"$(probe "$HOST/")"
read -r HE HE_ERR _ <<<"$(probe "$HOST/api/health")"
echo "   frontend /        : $FE"
if [[ "$FE" == "307" && "$FE_ERR" == "0" ]]; then
  # curl resolves relative Location values for %{redirect_url} without following.
  locale_path="${FE_REDIRECT#"$HOST"}"
  if [[ "$FE_REDIRECT" == "$HOST/"* && "$locale_path" =~ ^/[a-z]{2,3}(-[a-zA-Z0-9]{2,8})*/?$ ]]; then
    read -r FE FE_ERR _ <<<"$(probe "$FE_REDIRECT")"
    echo "            $locale_path : $FE"
  else
    echo "     why: expected one same-origin locale redirect"
  fi
fi
if [[ "$FE" == "000" ]]; then why "$FE_ERR"; echo "     why: $REASON"; fi
echo "   backend  /api/health: $HE"
if [[ "$HE" == "000" ]]; then why "$HE_ERR"; echo "     why: $REASON"; fi

echo "==> TLS cert"
echo | openssl s_client -connect "${TLS_ADDRESS}:443" -servername "$DOMAIN" 2>/dev/null \
  | openssl x509 -noout -issuer -subject -enddate 2>/dev/null | sed 's/^/   /' \
  || echo "   (no cert / handshake failed)"

echo "==> build identity (/api/version)"
curl "${CURL_OPTIONS[@]}" --max-time 12 "$HOST/api/version" 2>/dev/null | sed 's/^/   /'; echo

if [[ "$FE" == "200" && "$FE_ERR" == "0" && "$HE" == "200" && "$HE_ERR" == "0" ]]; then
  if [[ "$DNS_OK" != true ]]; then
    echo "==> FAIL: HTTPS origin is healthy; DNS audit did not agree" >&2
    exit 1
  fi
  echo "==> OK: $HOST is healthy"; exit 0
else
  echo "==> FAIL: frontend=$FE api/health=$HE" >&2; exit 1
fi
