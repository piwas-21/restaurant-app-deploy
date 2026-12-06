#!/usr/bin/env bash
# Install from a trusted source in the disposable runner before registering it.
set -euo pipefail

refuse() {
  printf 'Private Deploy CI %s; stopping before checkout.\n' "$1" >&2
  exit 1
}

receipt_path=${1:-/etc/deploy-ci/job-receipt}
[[ -f "$receipt_path" ]] || refuse 'receipt is missing'
receipt=$(< "$receipt_path")
receipt_format='^([1-9][0-9]*) ([1-9][0-9]*) (pull_request|workflow_dispatch|push) ([0-9a-f]{40})$'
[[ "$receipt" =~ $receipt_format ]] || refuse 'receipt is malformed'
run_id=${BASH_REMATCH[1]}
attempt=${BASH_REMATCH[2]}
event=${BASH_REMATCH[3]}
checkout_sha=${BASH_REMATCH[4]}

repository=piwas-21/restaurant-app-deploy
[[ ${GITHUB_REPOSITORY:-} == "$repository" ]] || refuse 'repository mismatch (GITHUB_REPOSITORY)'
[[ ${GITHUB_RUN_ID:-} == "$run_id" ]] || refuse 'run mismatch (GITHUB_RUN_ID)'
[[ ${GITHUB_RUN_ATTEMPT:-} == "$attempt" ]] || refuse 'attempt mismatch (GITHUB_RUN_ATTEMPT)'
[[ ${GITHUB_EVENT_NAME:-} == "$event" ]] || refuse 'event mismatch (GITHUB_EVENT_NAME)'

workflow_prefix="$repository/.github/workflows/ci.yml@"
workflow_ref=${GITHUB_WORKFLOW_REF:-}
[[ "$workflow_ref" == "$workflow_prefix"* ]] || refuse 'workflow mismatch (GITHUB_WORKFLOW_REF)'
case "$event" in
  pull_request) allowed_ref='^refs/pull/[1-9][0-9]*/merge$' ;;
  workflow_dispatch) allowed_ref='^refs/heads/develop$' ;;
  push) allowed_ref='^refs/heads/main$' ;;
  *) refuse 'receipt event is unsupported' ;;
esac
[[ ${workflow_ref#"$workflow_prefix"} =~ $allowed_ref ]] || refuse 'workflow ref mismatch (GITHUB_WORKFLOW_REF)'
[[ ${GITHUB_SHA:-} == "$checkout_sha" ]] || refuse 'checkout mismatch (GITHUB_SHA)'
