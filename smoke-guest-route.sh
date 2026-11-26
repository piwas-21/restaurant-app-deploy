#!/usr/bin/env bash
set -euo pipefail

domain=${DOMAIN:?Set the smoke tenant domain}
locale=${GUEST_LOCALE:?Set the smoke guest locale}
path=${1:?Supply the guest route to verify}

if [[ ! "$domain" =~ ^smoke([.][a-z0-9-]+)+$ || ! "$locale" =~ ^[a-z]{2}$ ]]; then
  echo "Invalid smoke domain or guest locale." >&2
  exit 1
fi
case "$path" in
  /|/menu|/auth/login|/forgot-password) ;;
  *) echo "Unknown smoke guest route." >&2; exit 1 ;;
esac

origin="https://${domain}"
canonical="${origin}/${locale}${path%/}"
curl_args=(-q --silent --show-error --max-time 20 --output /dev/null --header "Accept-Language: $locale")

redirect=$(curl "${curl_args[@]}" --write-out '%{http_code} %{redirect_url}' "${origin}${path}")
if [[ "$redirect" != "307 $canonical" ]]; then
  printf '  %s -> %s; expected 307 to %s\n' "$path" "${redirect%% *}" "$canonical" >&2
  exit 1
fi

# Request the precomputed route directly. No server-provided URL is followed.
code=$(curl "${curl_args[@]}" --write-out '%{http_code}' "$canonical")
printf '  %s -> 307 -> %s -> %s\n' "$path" "$canonical" "$code"
[[ "$code" == 200 ]]
