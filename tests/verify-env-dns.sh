#!/usr/bin/env bash
# Verify local DNS, public DNS and pinned HTTPS independently with isolated replies.
set -euo pipefail

root="$(cd "$(dirname "$0")/.." && pwd)"
fixtures="$(mktemp -d)"
trap 'rm -rf -- "$fixtures"' EXIT
export PATH="$fixtures:$PATH"
export PROBE_LOG="$fixtures/probes"
export DOMAIN=staging.fooderist.com ORIGIN=192.0.2.10

cat > "$fixtures/curl" <<'STUB'
#!/usr/bin/env bash
set -euo pipefail
url="${@: -1}"
if [[ "$*" == *'%{remote_ip}'* ]]; then
  [[ "$*" != *--resolve* && "$url" == "https://$DOMAIN/api/health" ]] || exit 99
  [[ "${LOCAL_DNS:-correct}" != fail ]] || exit 6
  printf '%s' "${LOCAL_ADDRESS:-$ORIGIN}"
  exit 0
fi
printf '%s\n' "$url" >> "$PROBE_LOG"
[[ "$1" == -q && "$*" == *"--resolve $DOMAIN:443:$ORIGIN "* &&
   "$*" == *"--noproxy * "* && "$*" != *--insecure* && "$*" != *" -k "* ]] || exit 99
case "$url" in
  "https://$DOMAIN/") printf '307 https://%s/en' "$DOMAIN" ;;
  "https://$DOMAIN/en") printf '200 ' ;;
  "https://$DOMAIN/api/health") printf '%s ' "${HEALTH_STATUS:-200}"; exit "${HEALTH_EXIT:-0}" ;;
  "https://$DOMAIN/api/version") printf '{}\n' ;;
  *) exit 99 ;;
esac
STUB
cat > "$fixtures/dig" <<'STUB'
#!/usr/bin/env bash
set -euo pipefail
[[ "$2" == "$DOMAIN." && "$3" == A ]] || exit 99
reply="$ORIGIN"
case "$1" in
  @192.0.2.53) ;;
  @198.51.100.53)
    case "${DNS_SECOND:-correct}" in
      wrong) reply=192.0.2.20 ;;
      unavailable) exit 9 ;;
      refused) printf ';; ->>HEADER<<- opcode: QUERY, status: SERVFAIL, id: 1\n'; exit 0 ;;
    esac
    ;;
  *) exit 99 ;;
esac
printf ';; ->>HEADER<<- opcode: QUERY, status: NOERROR, id: 1\n'
printf '%s. 7200 IN A %s\n' "$DOMAIN" "$reply"
STUB
cat > "$fixtures/openssl" <<'STUB'
#!/usr/bin/env bash
if [[ "$1" == s_client ]]; then
  read -r _
  [[ "$*" == "s_client -connect $ORIGIN:443 -servername $DOMAIN" ]] || exit 99
  printf '%s' certificate
else
  input="$(cat)"
  [[ "$input" == certificate ]]
  echo 'subject=fixture'
fi
STUB
chmod +x "$fixtures/curl" "$fixtures/dig" "$fixtures/openssl"

audit() {
  "$root/verify-env.sh" "https://$DOMAIN" --dns-audit "$ORIGIN" 192.0.2.53 198.51.100.53
}

for DOMAIN in staging.fooderist.com app-staging.sofrapiwas.com; do
  : > "$PROBE_LOG"
  output="$(audit)"
  grep -Fq "Checking HTTPS at $ORIGIN using $DOMAIN for TLS and Host" <<< "$output"
  grep -Fq 'subject=fixture' <<< "$output"
  grep -Fxq "https://$DOMAIN/en" "$PROBE_LOG"
  grep -Fxq "https://$DOMAIN/api/version" "$PROBE_LOG"
  grep -Fq "OK: https://$DOMAIN is healthy" <<< "$output"
done

for failure in LOCAL_DNS=fail LOCAL_ADDRESS=192.0.2.20 DNS_SECOND=wrong DNS_SECOND=unavailable DNS_SECOND=refused; do
  if output="$(env "$failure" "$root/verify-env.sh" "https://$DOMAIN" --dns-audit "$ORIGIN" 192.0.2.53 198.51.100.53 2>&1)"; then
    echo "Unexpected success with $failure" >&2
    exit 1
  fi
  grep -Fq 'HTTPS origin is healthy; DNS audit did not agree' <<< "$output"
done

if output="$(HEALTH_STATUS=000 HEALTH_EXIT=60 audit 2>&1)"; then
  echo 'Accepted a certificate failure' >&2
  exit 1
fi
grep -Fq 'TLS — handshake/certificate failure' <<< "$output"
if HEALTH_STATUS=503 audit; then
  echo 'Accepted an unhealthy origin' >&2
  exit 1
fi

for bad_ip in 192.0.2.999 019.0.2.10 '192.0.2.10,192.0.2.20'; do
  if "$root/verify-env.sh" staging --dns-audit "$bad_ip" 192.0.2.53 198.51.100.53; then
    echo "Accepted invalid origin address $bad_ip" >&2
    exit 1
  fi
done

echo 'DNS audit distinguishes resolver and verified HTTPS failures'
