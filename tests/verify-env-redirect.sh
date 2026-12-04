#!/usr/bin/env bash
# Exercise the verifier's exact HTTP requests without calling a live service.
set -euo pipefail

root="$(cd "$(dirname "$0")/.." && pwd)"
fixtures="$(mktemp -d)"
trap 'rm -rf -- "$fixtures"' EXIT

cat > "$fixtures/curl" <<'STUB'
#!/usr/bin/env bash
set -euo pipefail
url="${@: -1}"
printf '%s\n' "$url" >> "$REQUEST_LOG"
case "$url" in
  */api/version) printf '{}\n' ;;
  */api/health) printf '%s ' "${HEALTH_STATUS:-200}" ;;
  */en) printf '%s ' "${LOCALE_STATUS:-200}" ;;
  https://staging.fooderist.com/|https://www.rumirestaurant.ch/)
    printf '%s %s' "${FRONT_STATUS:-307}" "${FRONT_REDIRECT:-https://staging.fooderist.com/en}"
    ;;
  *) exit 99 ;;
esac
STUB
cat > "$fixtures/openssl" <<'STUB'
#!/usr/bin/env bash
exit 1
STUB
chmod +x "$fixtures/curl" "$fixtures/openssl"
export PATH="$fixtures:$PATH"
export REQUEST_LOG="$fixtures/requests"

output="$("$root/verify-env.sh" staging)"
grep -Fq 'OK: https://staging.fooderist.com is healthy' <<<"$output"
grep -Fxq 'https://staging.fooderist.com/en' "$REQUEST_LOG"

: > "$REQUEST_LOG"
FRONT_STATUS=200 "$root/verify-env.sh" prod >/dev/null
[[ "$(wc -l < "$REQUEST_LOG")" -eq 3 ]]

for redirect in https://unrelated.example/en https://staging.fooderist.com.evil.example/en https://staging.fooderist.com/admin/dashboard; do
  : > "$REQUEST_LOG"
  if FRONT_REDIRECT="$redirect" "$root/verify-env.sh" staging; then
    echo "Accepted an unexpected redirect" >&2
    exit 1
  fi
  if grep -Fxq "$redirect" "$REQUEST_LOG"; then
    echo "Followed an unexpected redirect" >&2
    exit 1
  fi
done

for status in 307 500; do
  : > "$REQUEST_LOG"
  if LOCALE_STATUS="$status" "$root/verify-env.sh" staging; then
    echo "Accepted locale target HTTP $status" >&2
    exit 1
  fi
  [[ "$(grep -Fxc 'https://staging.fooderist.com/en' "$REQUEST_LOG")" -eq 1 ]]
done

if HEALTH_STATUS=503 "$root/verify-env.sh" staging; then
  echo "Accepted a failed health API" >&2
  exit 1
fi

echo 'Environment verifier accepts one local locale redirect and requires healthy frontend and backend responses'
