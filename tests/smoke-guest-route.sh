#!/usr/bin/env bash
set -euo pipefail

root=$(cd "$(dirname "$0")/.." && pwd)
scratch=$(mktemp -d)
trap 'rm -rf "$scratch"' EXIT
export PATH="$scratch:$PATH"
export DOMAIN=smoke.fixture.test GUEST_LOCALE=en
export CALLS="$scratch/calls"
origin="https://${DOMAIN}"

cat > "$scratch/curl" <<'MOCK'
#!/usr/bin/env bash
set -euo pipefail
printf '%s\n' "${@: -1}" >> "$CALLS"
case " $* " in
  *' --location '*|*' --location-trusted '*|*' -L '*) exit 90 ;;
esac
[[ "$1" == -q && " $* " == *' Accept-Language: en '* ]] || exit 91
case "${@: -2:1}" in
  '%{http_code} %{redirect_url}') printf '%s' "$REDIRECT" ;;
  '%{http_code}') printf '%s' "$FINAL_CODE" ;;
  *) exit 92 ;;
esac
MOCK
chmod +x "$scratch/curl"

check() {
  local expected=$1 path=$2 redirect=$3 final=$4 expected_calls=$5 output
  : > "$CALLS"
  if output=$(REDIRECT="$redirect" FINAL_CODE="$final" bash "$root/smoke-guest-route.sh" "$path" 2>&1); then
    [[ "$expected" == pass ]] || { printf 'Unexpected success: %s\n' "$output" >&2; exit 1; }
  elif [[ "$expected" == pass ]]; then
    printf 'Unexpected failure: %s\n' "$output" >&2
    exit 1
  fi
  [[ $(cat "$CALLS") == "$expected_calls" ]]
}

check pass / "307 $origin/en" 200 "$origin/"$'\n'"$origin/en"
check pass /menu "307 $origin/en/menu" 200 "$origin/menu"$'\n'"$origin/en/menu"
check pass /auth/login "307 $origin/en/auth/login" 200 "$origin/auth/login"$'\n'"$origin/en/auth/login"
check pass /forgot-password "307 $origin/en/forgot-password" 200 "$origin/forgot-password"$'\n'"$origin/en/forgot-password"

check fail /menu '200 ' 200 "$origin/menu"
check fail /menu '307 ' 200 "$origin/menu"
check fail /menu "308 $origin/en/menu" 200 "$origin/menu"
check fail /menu "307 ${origin/smoke./other.}/en/menu" 200 "$origin/menu"
check fail /menu "307 ${origin/https:/http:}/en/menu" 200 "$origin/menu"
check fail /menu "307 $origin/fr/menu" 200 "$origin/menu"
check fail /menu "307 $origin/en/auth/login" 200 "$origin/menu"
check fail /menu "307 $origin/en/menu?redirect=other" 200 "$origin/menu"
check fail /menu "307 $origin/en/menu" 307 "$origin/menu"$'\n'"$origin/en/menu"
check fail /menu "307 $origin/en/menu" 404 "$origin/menu"$'\n'"$origin/en/menu"
check fail /api/health "307 $origin/en/api/health" 200 ''

echo 'Smoke guest routes enforce one same-origin locale redirect and a direct 200.'
