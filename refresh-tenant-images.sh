#!/usr/bin/env bash
# Re-pull + recreate the tenant containers on THIS box that ride a moving image
# tag which just moved — deploy #52.
#
#   ./refresh-tenant-images.sh backend <tag>     # e.g. backend staging
#   ./refresh-tenant-images.sh frontend <tag>
#
# Why: the RUMI stack has deploy-staging.yml to roll `:staging` after a develop
# build, and the demo tenant has deploy-demo-staging.yml to roll its own frontend
# build — but nothing rolled a TENANT's backend when only the backend moved. The
# demo tenant sat 44h behind develop with the fleet endpoints missing while its
# registry config was perfectly correct; the config was never the problem, the
# absent trigger was.
#
# Registry-driven on purpose (ADR-007): it refreshes every managed:scripts tenant
# on this box whose `backend_tag`/`frontend_tag` equals the tag that moved, so a
# second develop-tracking tenant is covered the day it is registered — no
# workflow edit, no hardcoded slug. Immutable tags (`sha-…`) and tenants pinned
# elsewhere are simply not matched.
#
# Safe to run when nothing matches (exit 0, prints why) — the callers are CI
# steps that must not turn a deploy red because a box has no tenants yet.
set -euo pipefail
cd "$(dirname "$0")"

SERVICE_KIND="${1:?usage: $0 <backend|frontend> <tag>}"
TAG="${2:?usage: $0 <backend|frontend> <tag>}"
case "$SERVICE_KIND" in
  backend|frontend) ;;
  *) echo "ERROR: first arg must be 'backend' or 'frontend' (got '$SERVICE_KIND')" >&2; exit 2 ;;
esac
# The tag reaches this script from a workflow input; keep it to the grammar the
# registry and GHCR both use before it is compared or printed.
[[ "$TAG" =~ ^[A-Za-z0-9][A-Za-z0-9._-]{0,127}$ ]] || { echo "ERROR: implausible tag '$TAG'" >&2; exit 2; }

# A manual release can require the digest published under its immutable tag.
if [[ "${EXPECTED_IMAGE_DIGEST+x}" == x && ! "${EXPECTED_IMAGE_DIGEST-}" =~ ^sha256:[0-9a-f]{64}$ ]]; then
  echo "ERROR: EXPECTED_IMAGE_DIGEST must be a full sha256 digest" >&2
  exit 2
fi
EXPECTED_IMAGE_DIGEST="${EXPECTED_IMAGE_DIGEST-}"

[[ -f .env ]] || { echo "ERROR: box .env missing" >&2; exit 1; }
[[ -f tenants/registry.yml ]] || { echo "ERROR: tenants/registry.yml missing (sync the deploy repo first)" >&2; exit 1; }
python3 -c 'import yaml' 2>/dev/null || { echo "ERROR: python3-yaml missing (apt-get install -y python3-yaml)" >&2; exit 1; }

BOX_ROLE="$(grep -E '^BOX_ROLE=' .env | cut -d= -f2- || true)"
[[ -n "$BOX_ROLE" ]] || { echo "ERROR: BOX_ROLE not set in the box .env (prod|staging) — refusing to guess" >&2; exit 1; }

# Slugs of managed:scripts tenants on THIS box pinned to this moving tag.
# managed:legacy (tenant 1) is excluded here as everywhere else — ADR-006.
SLUGS="$(python3 - "$BOX_ROLE" "$SERVICE_KIND" "$TAG" <<'PY'
import sys, yaml
box, kind, tag = sys.argv[1], sys.argv[2], sys.argv[3]
with open("tenants/registry.yml") as f:
    reg = yaml.safe_load(f) or {}
for slug, t in (reg.get("tenants") or {}).items():
    if not isinstance(t, dict):
        continue
    if t.get("managed") != "scripts" or str(t.get("box", "")) != box:
        continue
    if str(t.get(f"{kind}_tag", "")) != tag:
        continue
    if str(t.get("status", "")) == "retired":
        continue
    print(slug)
PY
)"

if [[ -n "$EXPECTED_IMAGE_DIGEST" && ( -z "$SLUGS" || "$SLUGS" == *$'\n'* ) ]]; then
  echo "ERROR: a digest-pinned refresh requires exactly one tenant for '$TAG' on '$BOX_ROLE'" >&2
  exit 1
fi

if [[ -z "$SLUGS" ]]; then
  echo "==> No managed:scripts tenant on box '$BOX_ROLE' rides ${SERVICE_KIND}_tag='$TAG' — nothing to refresh"
  exit 0
fi

# --- BEGIN pull_service (extracted verbatim by tests/refresh-pull-retry.sh) ---
# A tenant roll dies on the BOX'S LINK TO GHCR more often than on anything we control. Measured
# 2026-09-02: 2 of 5 TLS handshakes from the staging box to ghcr.io hung past 25s while 3 finished
# in under a second, with DNS, load and disk all clean — and a frontend release reached prod while
# leaving a paying tenant on the previous image, twice, including on a re-run.
#
# So: retry, then fall back — but only onto an image we have JUST PROVED we can fetch. The trap to
# avoid is recreating from whatever happens to be in the local cache, which would report success
# while leaving the tenant stale, and staleness is the exact thing this script exists to end.
#
# Linear backoff BETWEEN attempts — 10s after the first failure, 20s after the second, and
# nothing after the third, because nothing follows it. Overridable so the unit test runs at zero
# and an operator can widen it from the shell during a bad spell, without editing a script that
# only reaches the box through a deploy release. Validated: a typo like `10s` would make the
# arithmetic fail and silently drop the backoff to three instant attempts.
PULL_BACKOFF_BASE="${PULL_BACKOFF_BASE:-10}"
[[ "$PULL_BACKOFF_BASE" =~ ^[0-9]+$ ]] || { echo "ERROR: PULL_BACKOFF_BASE must be an integer (got '$PULL_BACKOFF_BASE')" >&2; exit 2; }

service_image() { # <dir> <svc> -> configured image for the named service
  local dir="$1" svc="$2" config
  config="$(cd "$dir" && docker compose config --format json "$svc" 2>/dev/null)" || return 1
  python3 -c '
import json, sys

service = json.load(sys.stdin).get("services", {}).get(sys.argv[1], {})
image = service.get("image")
if not isinstance(image, str) or not image or image.startswith("-") or any(c.isspace() for c in image):
    sys.exit(1)
print(image)
' "$svc" <<< "$config"
}

pull_service() { # <dir> <svc> -> 0 when the service's image is present AND current
  local dir="$1" svc="$2" try image
  for try in 1 2 3; do
    (cd "$dir" && docker compose pull "$svc") && return 0
    echo "   pull attempt ${try}/3 for ${svc} failed" >&2
    (( try < 3 )) && sleep $(( try * PULL_BACKOFF_BASE ))
  done

  # `docker compose pull` re-resolves the manifest against the registry EVEN WHEN THE TAG IS
  # ALREADY LOCAL, so it can fail where a plain `docker pull` of the same image succeeds — that is
  # precisely what happened on 2026-09-02. A direct pull that succeeds proves local == remote,
  # which is the only condition under which carrying on is honest.
  if ! image="$(service_image "$dir" "$svc")"; then
    echo "   could not resolve an image for ${svc} — giving up" >&2
    return 1
  fi
  echo "   compose pull exhausted; trying a direct pull of ${image}" >&2
  if docker pull -q "$image" >/dev/null 2>&1; then
    echo "   direct pull succeeded — the local tag is the published one" >&2
    return 0
  fi
  echo "   direct pull of ${image} failed too" >&2
  return 1
}

# Recreate the container onto the image pull_service just secured, WITHOUT going back to the
# registry.
#
# `--pull never` is load-bearing, not caution. Both tenant services declare `pull_policy: always`
# (tenants/templates/docker-compose.tenant.yml.tpl), so a plain `up -d` re-enters the very registry
# path pull_service just fought its way past — and the 2026-09-02 incident reproduces in full, now
# with the retry's sleeps in front of it. The tag has already been updated, so compose still
# recreates on the image-id change; a roll that changes nothing stays a no-op, which is why
# `--force-recreate` is deliberately absent.
#
# `--no-deps` because a frontend roll otherwise starts `backend-<slug>` too, dragging ITS
# `pull_policy: always` through the registry — an image this call never guarded, so a flaky GHCR on
# the backend would fail a frontend-only roll.
roll_service() { # <dir> <svc> [<image-ref>]
  local dir="$1" svc="$2" image="${3:-}" digests
  if [[ -n "${EXPECTED_IMAGE_DIGEST:-}" ]]; then
    if [[ "$image" != *":$TAG" ]]; then
      echo "ERROR: configured image for '$svc' does not use '$TAG'" >&2
      return 1
    fi
    digests=$(docker image inspect --format '{{range .RepoDigests}}{{println .}}{{end}}' "$image") || return 1
    if ! grep -Fxq -- "${image%:*}@${EXPECTED_IMAGE_DIGEST}" <<< "$digests"; then
      echo "ERROR: pulled image for '$svc' does not match the expected digest" >&2
      return 1
    fi
  fi
  (cd "$dir" && docker compose up -d --no-deps --pull never "$svc")
}
# --- END pull_service ---

# #157: a per-tenant tag's registry digest does not move until something REBUILDS
# it, so the bare "up to date" below is true and useless — it says nothing about
# which commit the tenant is riding while the repo's main moves on (the condition
# that left two tenants stale unnoticed). The org.opencontainers.image.revision
# label — the git sha the app repos bake into every image — is printed BEFORE and
# AFTER the pull so the claim becomes falsifiable: a refresh that pulled the same
# image says so in those words, and one that moved names both commits.
image_revision() { # <image-ref> -> revision label, empty when absent/unlabeled
  local image_ref="$1"
  docker inspect --format '{{ index .Config.Labels "org.opencontainers.image.revision" }}' "$image_ref" 2>/dev/null || true
}

FAILED=""
for SLUG in $SLUGS; do
  writer_locked=false
  if [[ "$SLUG" == demo ]]; then
    # shellcheck source=demo-writer-lock.sh
    source ./demo-writer-lock.sh
    if ! acquire_demo_writer_lock; then
      FAILED="${FAILED} ${SERVICE_KIND}-${SLUG}"
      continue
    fi
    writer_locked=true
  elif [[ "$SLUG" == kebabdilhan || "$SLUG" == pidegrill-preview ]]; then
    # shellcheck source=managed-tenant-writer-lock.sh
    source ./managed-tenant-writer-lock.sh
    if ! acquire_managed_tenant_writer_lock "$SLUG"; then
      FAILED="${FAILED} ${SERVICE_KIND}-${SLUG}"
      continue
    fi
    writer_locked=true
  fi
  DIR="/opt/rumi/tenants/${SLUG}"
  SVC="${SERVICE_KIND}-${SLUG}"
  if [[ ! -f "$DIR/docker-compose.yml" ]]; then
    if [[ -n "$EXPECTED_IMAGE_DIGEST" ]]; then
      echo "ERROR: digest-pinned refresh found no Compose project for '$SLUG'" >&2
      exit 1
    fi
    # Registered but never provisioned on this box (or torn down): not an error.
    echo "==> skip ${SLUG}: $DIR/docker-compose.yml not present"
    if "$writer_locked"; then exec 7<&-; fi
    continue
  fi
  echo "==> Refresh ${SVC} (${DIR})"
  # The revision is read from the configured image ref before and after the pull
  # (#157). An empty result is not fatal — the refresh below still proceeds; it
  # just has no revision to show.
  IMAGE="$(service_image "$DIR" "$SVC" || true)"
  REV_BEFORE=""
  if [[ -n "$IMAGE" ]]; then
    REV_BEFORE="$(image_revision "$IMAGE")"
    echo "   ${SVC} image revision before: ${REV_BEFORE:-<unknown>}"
  fi
  # Per-tenant failure must not abort the others, but must be reported: a silent
  # skip is the exact failure mode this script exists to end.
  if pull_service "$DIR" "$SVC" && roll_service "$DIR" "$SVC" "$IMAGE"; then
    REV_AFTER=""
    if [[ -n "$IMAGE" ]]; then
      REV_AFTER="$(image_revision "$IMAGE")"
    fi
    if [[ -n "$REV_BEFORE" && "$REV_BEFORE" == "$REV_AFTER" ]]; then
      echo "   ${SVC} up to date — image revision unchanged by the pull (${REV_BEFORE})"
    else
      echo "   ${SVC} rolled: image revision ${REV_BEFORE:-<unknown>} -> ${REV_AFTER:-<unknown>}"
    fi
  else
    echo "   ERROR: refreshing ${SVC} failed" >&2
    FAILED="${FAILED} ${SVC}"
  fi
  if "$writer_locked"; then exec 7<&-; fi
done

if [[ -n "$FAILED" ]]; then
  echo "ERROR: failed to refresh:${FAILED}" >&2
  exit 1
fi
