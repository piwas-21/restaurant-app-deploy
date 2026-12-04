#!/usr/bin/env bash
set -euo pipefail

root=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
scratch=$(mktemp -d)
trap 'rm -rf -- "$scratch"' EXIT

cat > "$scratch/compose.env" <<'EOF'
FRONTEND_TAG=tenant-log-rotation-test
DEV_PORTAL_AUTH_HASH=
POSTGRES_DB=fixture
POSTGRES_USER=fixture
POSTGRES_PASSWORD=
TENANT_DB=fixture
TENANT_DB_ROLE=fixture
TENANT_DB_PASSWORD=
TENANT_CURRENCY=CHF
TENANT_LANGUAGES=en
TENANT_MODULES=
EOF

sed 's/__SLUG__/log-rotation-test/g' "$root/tenants/templates/docker-compose.tenant.yml.tpl" \
  > "$scratch/tenant.yml"
docker compose --env-file "$scratch/compose.env" -f "$root/docker-compose.prod.yml" \
  config --format json > "$scratch/primary.json"
docker compose --env-file "$scratch/compose.env" -f "$scratch/tenant.yml" \
  config --format json > "$scratch/tenant.json"

python3 - "$scratch" <<'PY'
import json
import sys
from pathlib import Path

scratch = Path(sys.argv[1])
expected = {"backend": ("128m", "24"), "frontend": ("10m", "3")}
for filename, suffix in (("primary.json", ""), ("tenant.json", "-log-rotation-test")):
    services = json.loads((scratch / filename).read_text())["services"]
    for role, (size, count) in expected.items():
        service = role + suffix
        logging = services[service].get("logging")
        wanted = {"driver": "json-file", "options": {"max-size": size, "max-file": count}}
        if logging != wanted:
            raise SystemExit(f"{filename}/{service}: expected {wanted}, got {logging}")
        print(f"{filename}/{service} uses json-file {size} {count}")
PY
