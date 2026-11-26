#!/usr/bin/env bash
# Dispatch one frontend workflow and write only the correlated run's trigger SHA to stdout.
set -euo pipefail

readonly api_version=2022-11-28
readonly request_timeout=15
readonly poll_interval=5

fail() { printf 'ERROR: %s\n' "$*" >&2; exit 1; }

workflow="${1:-}"
wait_seconds="${2:-}"
[[ "$wait_seconds" =~ ^[1-9][0-9]{0,3}$ ]] || fail "Expected a bounded wait in seconds."
case "$workflow" in
  token-probe.yml|build-tenant-image.yml) ;;
  *) fail "Unsupported frontend workflow." ;;
esac
shift 2
if [[ "$workflow" == token-probe.yml && $# -ne 0 ]]; then
  fail "The frontend token probe accepts no inputs."
fi
[[ -n "${FRONTEND_DISPATCH_TOKEN:-}" ]] || fail "FRONTEND_DISPATCH_TOKEN is missing."
[[ "${FRONTEND_REPO:-}" =~ ^[A-Za-z0-9_-]+/[A-Za-z0-9_-]+$ ]] || fail "Frontend repository is invalid."
[[ "${FRONTEND_REF:-}" == main ]] || fail "Frontend workflow must be dispatched from main."
[[ -n "${GITHUB_API_URL:-}" && -n "${GITHUB_SERVER_URL:-}" ]] || fail "GitHub runner URLs are missing."
github_host="${GITHUB_SERVER_URL#*://}"
workflow_path=".github/workflows/$workflow"
workflow_route="repos/$FRONTEND_REPO/actions/workflows/$workflow"
dispatch_fields=(--field "return_run_details=true" --raw-field "ref=refs/heads/$FRONTEND_REF")
for input in "$@"; do
  key="${input%%=*}"
  [[ "$input" == *=* && "$key" =~ ^[a-z_]+$ ]] || fail "Invalid frontend workflow input."
  dispatch_fields+=(--raw-field "inputs[$key]=${input#*=}")
done

github_actions_api() {
  GH_TOKEN="$FRONTEND_DISPATCH_TOKEN" timeout "${request_timeout}s" gh api --hostname "$github_host" \
    --header "X-GitHub-Api-Version: $api_version" "$@" 2>/dev/null
}

metadata="$(github_actions_api "$workflow_route")" ||
  fail "Cannot read the frontend workflow. Verify the token has frontend Actions read/write."
workflow_id="$(jq -er --arg path "$workflow_path" '
  select(.path == $path and .state == "active")
  | .id | select(type == "number" and . > 0 and . == floor)
' <<< "$metadata")" || fail "GitHub did not identify the expected active frontend workflow."

# gh api --field encodes true as a JSON boolean. With REST 2022-11-28, the
# opt-in returns HTTP 200 with workflow_run_id, run_url and html_url. The
# HTTP 204 response without run details cannot identify a run.
dispatch="$(github_actions_api --method POST "$workflow_route/dispatches" \
  "${dispatch_fields[@]}")" ||
  fail "Cannot dispatch the frontend workflow. Verify the token has frontend Actions read/write."
[[ -n "$dispatch" ]] || fail "GitHub returned no workflow run details for return_run_details=true."
run_id="$(jq -er '.workflow_run_id | select(type == "number" and . > 0 and . == floor)' <<< "$dispatch")" ||
  fail "The frontend workflow dispatch did not return a valid run ID."
run_route="repos/$FRONTEND_REPO/actions/runs/$run_id"
jq -e --arg api "${GITHUB_API_URL%/}/$run_route" \
  --arg web "${GITHUB_SERVER_URL%/}/$FRONTEND_REPO/actions/runs/$run_id" \
  '.run_url == $api and .html_url == $web' <<< "$dispatch" >/dev/null ||
  fail "The frontend workflow dispatch returned mismatched run URLs."

# Construct the API route ourselves. Only retry reads of this one run while
# GitHub publishes it or it is still running.
deadline=$((SECONDS + wait_seconds))
while ((SECONDS < deadline)); do
  if run="$(github_actions_api "$run_route")"; then
    identity="$(jq -er \
      --argjson id "$run_id" --argjson workflow "$workflow_id" \
      --arg repo "$FRONTEND_REPO" --arg ref "$FRONTEND_REF" --arg path "$workflow_path" '
      select(.id == $id and .workflow_id == $workflow and .event == "workflow_dispatch"
        and .repository.full_name == $repo and .head_repository.full_name == $repo
        and .head_branch == $ref
        and (.path == $path or .path == ($path + "@" + $ref)
          or .path == ($path + "@refs/heads/" + $ref))
        and (.head_sha | type == "string" and test("^[a-f0-9]{40}$")))
      | [.status, (.conclusion // "-"), .head_sha] | @tsv
    ' <<< "$run")" || fail "Frontend workflow run $run_id does not match the dispatched workflow and branch."
    IFS=$'\t' read -r status conclusion sha <<< "$identity"
    case "$status" in
      completed)
        [[ "$conclusion" == success ]] || fail "Frontend workflow run $run_id completed without success."
        printf 'Frontend workflow %s run %s completed with trigger SHA %s.\n' "$workflow" "$run_id" "$sha" >&2
        printf '%s\n' "$sha"
        exit 0
        ;;
      queued|in_progress|requested|waiting|pending) ;;
      *) fail "Frontend workflow run $run_id returned an unexpected status." ;;
    esac
  fi
  sleep "$poll_interval"
done
fail "Timed out waiting for frontend workflow run $run_id."
