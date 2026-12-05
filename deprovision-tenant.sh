#!/usr/bin/env bash
# Tear down a tenant instance provisioned by provision-tenant.sh. Run ON THE
# BOX as the deploy user from /opt/rumi/deploy.
#
#   ./deprovision-tenant.sh <slug>            # stop traffic + containers; keep volumes, DB, files
#   ./deprovision-tenant.sh <slug> --drop-db  # + pg_dump backup, then DROP DATABASE + ROLE
#   ./deprovision-tenant.sh <slug> --purge    # + remove volumes and /opt/rumi/tenants/<slug>
#   The staging smoke controller is the only caller allowed to skip archiving.
#
# Order matters: the Caddy block goes first (traffic stops), then containers,
# then (optionally) data. Before ANY data is destroyed the tenant is archived by
# backup-archive-tenant.sh into /opt/rumi/backups/archive/<slug>/<ts>/ (database +
# uploads + manifest), kept for ARCHIVE_KEEP_MONTHS (24) so a lapsed trial that comes
# back a year later can be restored — see DEPLOYMENT.md §Backups & restore. This script
# never deletes a backup. (Pre-2026-08-21 teardowns left a bare dump in
# /opt/rumi/tenant-backups/; those files are still there and still valid.)
#
# Safety: refuses managed:legacy registry entries (RUMI/tenant 1 — ADR-006) and
# anything not on this box. The registry itself is not edited — flip the
# tenant's status in git (tenants/registry.yml) to keep the record honest.
set -euo pipefail
cd "$(dirname "$0")"

SLUG="${1:?usage: $0 <slug> [--drop-db] [--purge]}"
[[ "$SLUG" =~ ^[a-z0-9][a-z0-9-]{1,30}$ ]] || { echo "ERROR: slug must be lowercase [a-z0-9-], 2-31 chars" >&2; exit 2; }
shift || true
DROP_DB=false; PURGE=false; NO_ARCHIVE=false; SMOKE_LEASE=false
for a in "$@"; do
  case "$a" in
    --drop-db) DROP_DB=true ;;
    --purge)   PURGE=true ;;
    # For the `smoke` fixture only, which is torn down every week and whose data is
    # synthetic: without this, the weekly suite would file 104 archives of a robot over
    # the archive's two-year horizon and put them in front of the owner as if they were
    # a customer's. A real tenant must never be torn down with this flag.
    --no-archive) NO_ARCHIVE=true ;;
    --smoke-lease) SMOKE_LEASE=true ;;
    *) echo "ERROR: unknown flag '$a'" >&2; exit 2 ;;
  esac
done
if $NO_ARCHIVE || $SMOKE_LEASE; then
  if [[ "$SLUG" != smoke || ! "${SMOKE_REGISTRY_SHA:-}" =~ ^[a-f0-9]{64}$ ]] ||
    ! { $NO_ARCHIVE && $SMOKE_LEASE && $DROP_DB && $PURGE; }; then
    echo "ERROR: archive bypass requires the staging smoke lease" >&2
    exit 2
  fi
elif [[ "$SLUG" == smoke ]]; then
  echo "ERROR: smoke fixture teardown must use its staging lease controller" >&2
  exit 2
fi

REGISTRY="tenants/registry.yml"
TENANT_DIR="/opt/rumi/tenants/${SLUG}"
DEPLOY_COMPOSE="docker compose -f docker-compose.prod.yml"

echo "==> Preflight"
[[ -f .env ]] || { echo "ERROR: box .env missing" >&2; exit 1; }
[[ -f "$REGISTRY" ]] || { echo "ERROR: $REGISTRY missing" >&2; exit 1; }
BOX_ROLE="$(grep -E '^BOX_ROLE=' .env | cut -d= -f2- || true)"
[[ -n "$BOX_ROLE" ]] || { echo "ERROR: BOX_ROLE not set in the box .env" >&2; exit 1; }

REGISTRY_SETTINGS="$(python3 - "$SLUG" "$SMOKE_LEASE" <<'PY'
import sys, yaml, shlex, runpy
slug = sys.argv[1]
with open("tenants/registry.yml", "rb") as f:
    raw = f.read()
smoke_db = None
if sys.argv[2] == "true":
    lease = runpy.run_path("provisioning-smoke-lease.py")["verify_child_registry"](raw, provisioning=False)
    smoke_db = lease["database"]
reg = yaml.safe_load(raw)
t = (reg.get("tenants") or {}).get(slug)
if not t:
    print(f"echo 'ERROR: tenant {slug} not found in tenants/registry.yml'; exit 1")
    sys.exit(0)
for k in ("managed", "box", "db", "db_role", "compose_project", "domain"):
    value = smoke_db if smoke_db and k in ("db", "db_role") else t.get(k, "")
    print(f"REG_{k.upper()}={shlex.quote(str(value))}")
PY
)" || exit 1
eval "$REGISTRY_SETTINGS"
[[ "$REG_MANAGED" == "scripts" ]] || { echo "ERROR: tenant '$SLUG' is managed:'$REG_MANAGED' — refusing (ADR-006 protects tenant 1)" >&2; exit 1; }
[[ "$REG_BOX" == "$BOX_ROLE" ]] || { echo "ERROR: tenant '$SLUG' belongs on box '$REG_BOX', this box is '$BOX_ROLE'" >&2; exit 1; }
tenant_compose=(docker compose)
if $SMOKE_LEASE; then
  tenant_compose+=(--project-name "$REG_COMPOSE_PROJECT" -f "$TENANT_DIR/docker-compose.yml" --env-file "$TENANT_DIR/.env")
elif [[ "$REG_DB" == rumi_ci_smoke_* || "$REG_DB_ROLE" == rumi_ci_smoke_* ]]; then
  echo "ERROR: the reserved CI smoke database namespace requires the smoke controller" >&2
  exit 1
fi

if [[ "$SLUG" == demo ]]; then
  # shellcheck source=demo-writer-lock.sh
  source ./demo-writer-lock.sh
  acquire_demo_writer_lock
  require_demo_route_without_selector
elif [[ "$SLUG" == kebabdilhan || "$SLUG" == pidegrill-preview ]]; then
  # shellcheck source=managed-tenant-writer-lock.sh
  source ./managed-tenant-writer-lock.sh
  acquire_managed_tenant_writer_lock "$SLUG"
fi

echo "==> Remove Caddy site block (stops public traffic)"
# shellcheck source=caddy-lifecycle.sh
source ./caddy-lifecycle.sh
with_caddy_lifecycle_lock update_tenant_caddy_route "$SLUG"

echo "==> Stop tenant containers"
if [[ -f "$TENANT_DIR/docker-compose.yml" ]]; then
  if $SMOKE_LEASE; then
    (cd "$TENANT_DIR" && "${tenant_compose[@]}" down --volumes)
    echo "   leased services and volumes removed"
  elif $PURGE; then
    (cd "$TENANT_DIR" && "${tenant_compose[@]}" down --volumes --remove-orphans)
    echo "   down + volumes removed"
  else
    (cd "$TENANT_DIR" && "${tenant_compose[@]}" down --remove-orphans)
    echo "   down (volumes kept — pass --purge to remove)"
  fi
else
  echo "   skip: no compose project at $TENANT_DIR"
fi

# The completion marker means "this tenant is up" (provision-tenant.sh writes it as its
# last act), so a teardown has to clear it whether or not the directory goes with it.
# Without this, a `--purge`-less teardown leaves a marker asserting a tenant that is now
# stopped, and the merge chain — which reads the marker as `done` — would decline to
# stand it back up. `.chain-provisioned` is the pre-2026-08-01 name, cleared too.
rm -f "$TENANT_DIR/.provisioned" "$TENANT_DIR/.chain-provisioned"

# The dump this script has always taken before dropping a database is now the SEED of the
# long-retention archive rather than a lone file in /opt/rumi/tenant-backups: same single
# pg_dump, written into archive/<slug>/<ts>/ next to the tenant's uploads and a manifest,
# on a multi-year clock (backup-archive-tenant.sh). That is what makes "a trial tenant
# comes back eight months later" answerable — the rolling backups top out at ~6 months.
#
# It runs for --purge too, not just --drop-db: --purge deletes /opt/rumi/tenants/<slug>,
# and uploads deleted without a copy are gone in exactly the same way a dropped database
# is. Archiving is BEFORE both, so a failure here stops the teardown with the data intact.
ARCHIVE_REF=""
if $NO_ARCHIVE; then
  echo "==> Archive SKIPPED (--no-archive) — data will be destroyed with no long-term copy"
elif $DROP_DB || $PURGE; then
  echo "==> Archive tenant data (pre-teardown, long retention)"
  ARCHIVE_OUT="$(./backup-archive-tenant.sh "$SLUG" --reason deprovision --allow-missing-db)"
  printf '%s\n' "$ARCHIVE_OUT" | sed 's/^/   /'
  ARCHIVE_REF="$(printf '%s\n' "$ARCHIVE_OUT" | grep '^ref=' | tail -1 | cut -d= -f2-)"
fi

if $SMOKE_LEASE; then
  python3 ./provisioning-smoke-lease.py drop-db "$SMOKE_LEASE_RUN" "$REG_DOMAIN"
elif $DROP_DB; then
  echo "==> Drop database ${REG_DB} (role ${REG_DB_ROLE})"
  PGUSER="$(grep '^POSTGRES_USER=' .env | cut -d= -f2- || true)"
  [[ -n "$PGUSER" ]] || { echo "ERROR: POSTGRES_USER not set in .env" >&2; exit 1; }
  # Fail loudly if postgres itself is unreachable — otherwise a down container
  # would be indistinguishable from "database does not exist" below and the
  # drop would be silently skipped while reporting success.
  $DEPLOY_COMPOSE exec -T postgres psql -U "$PGUSER" -d postgres -c 'SELECT 1' >/dev/null
  db_exists="$($DEPLOY_COMPOSE exec -T postgres psql -X -v ON_ERROR_STOP=1 -v "database=$REG_DB" \
    -U "$PGUSER" -d postgres -tA <<'SQL'
SELECT EXISTS (SELECT 1 FROM pg_database WHERE datname = :'database');
SQL
)"
  if [[ "$db_exists" == t ]]; then
    # Refuse to drop a database we did not just archive. The archive step above already
    # failed loudly if it could not dump, so reaching here without a ref means something
    # subtler went wrong — and "we dropped it, but the backup is missing" is the one
    # outcome this script must never produce.
    $NO_ARCHIVE || [[ -n "$ARCHIVE_REF" ]] || { echo "ERROR: no archive was recorded — refusing to drop ${REG_DB}" >&2; exit 1; }
    $DEPLOY_COMPOSE exec -T postgres psql -X -v ON_ERROR_STOP=1 \
      -v "database=$REG_DB" -v "role=$REG_DB_ROLE" -U "$PGUSER" -d postgres <<'SQL'
DROP DATABASE :"database";
DROP ROLE IF EXISTS :"role";
SQL
    echo "   dropped database + role"
  elif [[ "$db_exists" != f ]]; then
    echo "ERROR: could not determine whether the tenant database exists" >&2
    exit 1
  else
    echo "   skip: database ${REG_DB} does not exist"
  fi
else
  echo "==> DB kept (pass --drop-db to archive + drop)"
fi

if $PURGE; then
  echo "==> Purge tenant dir"
  # Backups live in $BACKUP_DIR, outside the tenant dir — safe to remove.
  # Files are root/backend-uid owned (bind mounts), so purge via a container.
  docker run --rm -v /opt/rumi/tenants:/tenants alpine:3 rm -rf "/tenants/${SLUG}"
  echo "   removed $TENANT_DIR"
fi

cat <<EOF

==> Deprovisioned tenant '${SLUG}'.${ARCHIVE_REF:+
    Archived: ${ARCHIVE_REF} (under /opt/rumi/backups) — rehearse it with
      ./restore-tenant.sh ${SLUG} --from ${ARCHIVE_REF}}
    Completion marker cleared, so the merge chain can stand this tenant up again.
    Remember: flip its status in tenants/registry.yml (git) to keep the registry honest.
EOF
