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

python3 -B - "$root" "$scratch" <<'PY'
from contextlib import redirect_stdout
import importlib.util
import io
import json
from pathlib import Path
import shutil
import sys
from unittest.mock import patch

root, scratch = map(Path, sys.argv[1:])
spec = importlib.util.spec_from_file_location("check_demo", root / "tenants/check-demo-log-rotation.py")
check_demo = importlib.util.module_from_spec(spec)
spec.loader.exec_module(check_demo)
deploy = scratch.resolve() / "release"
demo = scratch.resolve() / "demo"
demo.mkdir()
templates = deploy / "tenants/templates"
templates.mkdir(parents=True)
filename = "docker-compose.tenant.yml.tpl"
shutil.copyfile(root / "tenants/templates" / filename, templates / filename)
(deploy / "tenants/registry.yml").write_text(
    "tenants:\n  demo: {box: staging, managed: scripts, status: active, compose_project: tenant-demo}\n"
)
(deploy / ".env").write_text("BOX_ROLE=staging\n")
lock = scratch.resolve() / "deploy.lock"
lock.touch()
policies = check_demo.template_policies(deploy)
backend, frontend = check_demo.SERVICES
containers = {backend: "a" * 64, frontend: "b" * 64}
marker = "fixture-value-for-data-redaction"
model = {"name": "tenant-demo", "services": {
    backend: {"environment": {"FIXTURE": marker}},
    frontend: {"logging": policies[frontend]},
}}
live = {
    containers[backend]: {"Type": "json-file", "Config": {}},
    containers[frontend]: {"Type": "json-file", "Config": {"max-size": "20m", "max-file": "3"}},
}


def docker(directory, *arguments):
    assert directory == demo
    if arguments == ("compose", "config", "--format", "json"):
        return json.dumps(model)
    if arguments[:3] == ("compose", "ps", "-q"):
        return containers[arguments[-1]]
    assert arguments[:3] == ("inspect", "--format", "{{json .HostConfig.LogConfig}}")
    return json.dumps(live[arguments[-1]])


def check():
    output = io.StringIO()
    with patch.object(check_demo, "DEPLOY_DIR", deploy), patch.object(check_demo, "DEMO_DIR", demo), \
         patch.object(check_demo, "DEPLOY_LOCK", lock), patch.object(check_demo, "docker", docker), \
         redirect_stdout(output):
        status = check_demo.main()
    assert marker not in output.getvalue()
    return status, json.loads(output.getvalue())


assert check() == (2, {backend: {"generated": "missing", "running": "missing"},
                       frontend: {"generated": "matches", "running": "different"}})
for service in (backend, frontend):
    model["services"][service]["logging"] = policies[service]
    live[containers[service]] = {"Type": "json-file", "Config": policies[service]["options"]}
assert check() == (0, {service: {"generated": "matches", "running": "matches"} for service in (backend, frontend)})
print("Demo logging readback distinguishes the generated render from running container limits")
PY
