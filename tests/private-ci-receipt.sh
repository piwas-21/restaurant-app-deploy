#!/usr/bin/env bash
set -euo pipefail

root=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
hook="$root/.github/scripts/private-ci-require-job.sh"
temp=$(mktemp -d)
trap 'rm -r -- "$temp"' EXIT

export GITHUB_REPOSITORY=piwas-21/restaurant-app-deploy
export GITHUB_WORKFLOW_REF="$GITHUB_REPOSITORY/.github/workflows/ci.yml@refs/pull/42/merge"
export GITHUB_RUN_ID=123
export GITHUB_RUN_ATTEMPT=2
export GITHUB_EVENT_NAME=pull_request
export GITHUB_SHA=1234567890123456789012345678901234567890

write_receipt() {
  printf '%s %s %s %s\n' "$GITHUB_RUN_ID" "$GITHUB_RUN_ATTEMPT" \
    "$GITHUB_EVENT_NAME" "$GITHUB_SHA" > "$temp/receipt"
}

expect_refusal() {
  local reason=$1
  shift
  if "$@" > "$temp/output" 2>&1; then
    printf 'Expected the runner hook to refuse %s\n' "$reason" >&2
    return 1
  fi
  # Match the entire output. No receipt or environment values should be logged.
  printf 'Private Deploy CI %s; stopping before checkout.\n' "$reason" > "$temp/expected"
  cmp "$temp/expected" "$temp/output"
}

write_receipt
"$hook" "$temp/receipt"
expect_refusal 'repository mismatch (GITHUB_REPOSITORY)' env GITHUB_REPOSITORY=example/other "$hook" "$temp/receipt"
expect_refusal 'workflow mismatch (GITHUB_WORKFLOW_REF)' env GITHUB_WORKFLOW_REF=example/other "$hook" "$temp/receipt"
expect_refusal 'workflow ref mismatch (GITHUB_WORKFLOW_REF)' \
  env GITHUB_WORKFLOW_REF="$GITHUB_REPOSITORY/.github/workflows/ci.yml@refs/heads/develop" "$hook" "$temp/receipt"
expect_refusal 'run mismatch (GITHUB_RUN_ID)' env GITHUB_RUN_ID=124 "$hook" "$temp/receipt"
expect_refusal 'attempt mismatch (GITHUB_RUN_ATTEMPT)' env GITHUB_RUN_ATTEMPT=1 "$hook" "$temp/receipt"
expect_refusal 'event mismatch (GITHUB_EVENT_NAME)' env GITHUB_EVENT_NAME=push "$hook" "$temp/receipt"
expect_refusal 'checkout mismatch (GITHUB_SHA)' \
  env GITHUB_SHA=1234567890123456789012345678901234567891 "$hook" "$temp/receipt"
expect_refusal 'receipt is missing' "$hook" "$temp/absent"
printf 'another receipt\n' >> "$temp/receipt"
expect_refusal 'receipt is malformed' "$hook" "$temp/receipt"

export GITHUB_EVENT_NAME=workflow_dispatch
export GITHUB_WORKFLOW_REF="$GITHUB_REPOSITORY/.github/workflows/ci.yml@refs/heads/develop"
write_receipt
"$hook" "$temp/receipt"

export GITHUB_EVENT_NAME=push
export GITHUB_WORKFLOW_REF="$GITHUB_REPOSITORY/.github/workflows/ci.yml@refs/heads/main"
write_receipt
"$hook" "$temp/receipt"
