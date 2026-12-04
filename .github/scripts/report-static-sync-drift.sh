#!/usr/bin/env bash
set -euo pipefail

echo 'Files present on the box but not in this repo (report only — nothing is deleted):'
if report=$(rsync -az --dry-run --delete --itemize-changes "$@"); then
  grep '^\*deleting' <<< "$report" || echo '  (no leftover static files reported)'
else
  status=$?
  if [[ -n "$report" ]]; then
    echo "::warning::Static drift report incomplete (rsync exit $status). Partial output was discarded."
  else
    echo "::warning::Static drift report unavailable (rsync exit $status)."
  fi
  exit "$status"
fi
