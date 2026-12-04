#!/usr/bin/env bash
set -euo pipefail

repo=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
fixture=$(mktemp -d)
trap 'rm -r -- "$fixture"' EXIT
cd "$fixture"
mkdir bin
cp "$repo/cron-fallback.sh" "$repo/cron-fallback-result.py" .
printf 'SOFRA_CRON_SECRET=fixture\n' > .env
export PATH="$fixture/bin:$PATH" SOFRA_BASE_URL=https://cron.example.invalid
export CRON_FALLBACK_LOG="$fixture/sweeps.log" CALL_LOG="$fixture/calls"
export SWEEP_MODE=healthy

cat > bin/curl <<'SH'
#!/usr/bin/env bash
set -euo pipefail

[[ "$*" == *' -H @- '* ]]
[[ "$*" != *'Authorization:'* ]]
IFS= read -r header
[[ "$header" == 'Authorization: Bearer fixture' ]]
while (( $# )); do
  case "$1" in
    -o) output=$2; shift ;;
    https://cron.example.invalid/api/cron/*) endpoint=${1##*/} ;;
  esac
  shift
done
printf '%s\n' "$endpoint" >> "$CALL_LOG"
emit() {
  printf '%s\n' "$1" > "$output"
  printf '%s' "$2"
}
case "$SWEEP_MODE:$endpoint" in
  faulty:go-live)
    emit '{"considered":1,"announced":0,"skipped":{"sendFailed":1},"body":"do-not-log"}' 200
    ;;
  faulty:backup-alerts)
    emit '{"level":"critical","concerns":1,"quietBoxes":0,"watched":1,"decision":"new","emailed":false,"skipped":"sendFailed"}' 200
    ;;
  faulty:retention)
    emit '{"enabled":false,"message":"do-not-log"}' 200
    ;;
  missing-recipient:go-live)
    emit '{"considered":1,"announced":0,"skipped":{"noRecipient":1},"body":"do-not-log"}' 200
    ;;
  missing-recipient:trial-warnings)
    emit '{"considered":1,"founderNotices":0,"payerWarnings":0,"skipped":{"noRecipient":1},"body":"do-not-log"}' 200
    ;;
  blocked:backup-alerts)
    emit '{"level":"unknown","concerns":0,"quietBoxes":1,"watched":0,"decision":"refused","emailed":false,"skipped":"registryUnavailable"}' 200
    ;;
  inconclusive:backup-alerts)
    emit '{"level":"warn","concerns":1,"quietBoxes":0,"watched":2,"decision":"changed","emailed":false}' 200
    ;;
  malformed:trial-warnings)
    emit 'do-not-log' 200
    ;;
  invalid:retention)
    emit '{"enabled":true,"deleted":{"inviteTokens":false,"auditLogs":0,"rejectedApplications":0}}' 200
    ;;
  http:retention)
    emit 'do-not-log' 503
    ;;
  transport:retention)
    emit '{"enabled":false,"message":"do-not-log"}' 200
    printf 'do-not-log\n' >&2
    exit 18
    ;;
  *:trial-warnings)
    emit '{"considered":0,"founderNotices":0,"payerWarnings":0,"skipped":{}}' 200
    ;;
  *:go-live)
    emit '{"considered":1,"announced":0,"skipped":{"notReady":1}}' 200
    ;;
  *:backup-alerts)
    emit '{"level":"none","concerns":0,"quietBoxes":0,"watched":2,"decision":"healthy","emailed":false}' 200
    ;;
  *:retention)
    emit '{"enabled":true,"deleted":{"inviteTokens":0,"auditLogs":0,"rejectedApplications":0}}' 200
    ;;
esac
SH
chmod +x bin/curl

run() {
  local expected=$1 status=0
  shift
  : > "$CALL_LOG"
  : > "$CRON_FALLBACK_LOG"
  bash ./cron-fallback.sh "$@" > stdout 2> stderr || status=$?
  [[ $status == "$expected" ]]
  cmp -s stdout "$CRON_FALLBACK_LOG"
  ! grep -Eq 'do-not-log|Authorization' stdout stderr
}

run 0 --dry-run backup-alerts
[[ ! -s "$CALL_LOG" ]]
grep -q 'DRY  backup-alerts ->' stdout

run 0
[[ $(grep -c ' OK   .* 200$' stdout) == 4 ]]
[[ $(cat "$CALL_LOG") == $'trial-warnings\ngo-live\nbackup-alerts\nretention' ]]

SWEEP_MODE=faulty run 1
grep -q 'FAIL go-live 200 mail-failures$' stdout
grep -q 'FAIL backup-alerts 200 alert-send-failed$' stdout
grep -q 'SKIP retention 200 disabled$' stdout
! grep -q 'OK.*\(backup-alerts\|retention\)' stdout
[[ $(cat "$CALL_LOG") == $'trial-warnings\ngo-live\nbackup-alerts\nretention' ]]

SWEEP_MODE=missing-recipient run 1
grep -q 'FAIL trial-warnings 200 mail-failures$' stdout
grep -q 'FAIL go-live 200 mail-failures$' stdout
grep -q 'OK   backup-alerts 200$' stdout
grep -q 'OK   retention 200$' stdout

SWEEP_MODE=blocked run 1 backup-alerts
grep -q 'FAIL backup-alerts 200 registry-unavailable$' stdout
SWEEP_MODE=inconclusive run 1 backup-alerts
grep -q 'FAIL backup-alerts 200 alert-unconfirmed$' stdout
SWEEP_MODE=malformed run 1 trial-warnings
grep -q 'FAIL trial-warnings 200 invalid-response$' stdout
SWEEP_MODE=invalid run 1 retention
grep -q 'FAIL retention 200 invalid-response$' stdout
SWEEP_MODE=http run 1 retention
grep -q 'FAIL retention 503 http$' stdout
SWEEP_MODE=transport run 1 retention
grep -q 'FAIL retention 000 transport$' stdout

if [[ -e /proc/self/fd/1 ]]; then
  # Match the Linux box crontab, including stderr and an already existing log.
  printf 'earlier outcome\n' > "$CRON_FALLBACK_LOG"
  : > "$CALL_LOG"
  bash ./cron-fallback.sh go-live >> "$CRON_FALLBACK_LOG" 2>&1
  status=0
  SWEEP_MODE=http bash ./cron-fallback.sh retention >> "$CRON_FALLBACK_LOG" 2>&1 || status=$?
  [[ $status == 1 ]]
  [[ $(cat "$CALL_LOG") == $'go-live\nretention' ]]
  [[ $(wc -l < "$CRON_FALLBACK_LOG") -eq 3 ]]
  [[ $(head -n 1 "$CRON_FALLBACK_LOG") == 'earlier outcome' ]]
  grep -q 'OK   go-live 200$' "$CRON_FALLBACK_LOG"
  grep -q 'FAIL retention 503 http$' "$CRON_FALLBACK_LOG"
fi

echo 'Cron fallback response tests passed'
