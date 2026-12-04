#!/usr/bin/env bash
set -euo pipefail

root=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
fixture=$(mktemp -d)
trap 'rm -r -- "$fixture"' EXIT
export DOCKER_HOST="unix://$fixture/absent.sock"
unset DOCKER_CONTEXT COMPOSE_FILE COMPOSE_ENV_FILES COMPOSE_DISABLE_ENV_FILE COMPOSE_PROFILES COMPOSE_PROJECT_NAME

python3 "$root/tenants/render_tenant_compose.py" render demo > "$fixture/canonical.yml"
sed 's/__SLUG__/demo/g' "$root/tenants/templates/docker-compose.tenant.yml.tpl" | cmp "$fixture/canonical.yml" -
if bash "$root/provision-tenant.sh" other --compose-only --plan > "$fixture/scope-refusal" 2>&1; then
  echo 'Compose-only mode must reject other tenants' >&2
  exit 1
fi
grep -Fq 'invalid choice' "$fixture/scope-refusal"

python3 -B - "$root" "$fixture" <<'PY'
from contextlib import redirect_stdout
import copy
import fcntl
import importlib.util
import io
import json
from pathlib import Path
import secrets
import shutil
import stat
import sys
from unittest.mock import patch

import yaml

root, fixture = map(Path, sys.argv[1:])
fixture = fixture.resolve()
spec = importlib.util.spec_from_file_location("provision_compose", root / "tenants/render_tenant_compose.py")
mode = importlib.util.module_from_spec(spec)
spec.loader.exec_module(mode)
real_docker = mode.docker
deploy = fixture / "deploy"
project = fixture / "demo"
project.mkdir()
(deploy / "caddy-tenants").mkdir(parents=True)
(deploy / "tenants/templates").mkdir(parents=True)
shutil.copyfile(root / mode.TEMPLATE, deploy / mode.TEMPLATE)
(deploy / ".env").write_text("BOX_ROLE=staging\n")
(deploy / "tenants/registry.yml").write_text(
    "tenants:\n  demo: {box: staging, managed: scripts, status: active, compose_project: tenant-demo}\n"
)
marker = secrets.token_urlsafe(24)
(project / ".env").write_text(
    "FRONTEND_TAG=fixture\nTENANT_DB=fixture\nTENANT_DB_ROLE=fixture\n"
    f"TENANT_DB_PASSWORD={marker}\nTENANT_CURRENCY=EUR\nTENANT_LANGUAGES=en\nTENANT_MODULES=\n"
)
(project / ".provisioned").write_text("fixture\n")
(project / "app-secrets.json").write_text("{}\n")
(project / "uploads").mkdir()
(project / "uploads/retained").write_text("fixture upload\n")
(deploy / "caddy-tenants/demo.caddy").write_text("fixture route\n")
lock = fixture / "rumi-deploy.lock"
lock.touch()
base = project / mode.COMPOSE
canonical = (fixture / "canonical.yml").read_bytes()
assert mode.canonical_render(deploy, "demo") == canonical
original_raw = yaml.safe_load(canonical)
for service in mode.APP_SERVICES:
    del original_raw["services"][service]["logging"]
original = yaml.safe_dump(original_raw).encode()
base.write_bytes(original)
base.chmod(0o664)
protected_paths = [project / ".env", project / "app-secrets.json", project / ".provisioned",
                   project / "uploads/retained", deploy / "caddy-tenants/demo.caddy"]
protected = {path: path.read_bytes() for path in protected_paths}
containers = {service: letter * 64 for service, letter in zip(mode.DEMO_SERVICES, "abc")}
images = {container: "sha256:" + letter * 64 for container, letter in zip(containers.values(), "def")}
original_model = mode.resolved_compose(project)
configured_images = {original_model["services"][service]["image"]: images[container]
                     for service, container in containers.items()}
backup = project / mode.BACKUP_DIR / mode.COMPOSE


def docker(directory, *arguments, data=None):
    assert directory == project
    if arguments[0] == "compose" and "config" in arguments:
        return real_docker(directory, *arguments, data=data)
    if arguments[:5] == ("compose", "ps", "--status", "running", "-q"):
        return containers[arguments[-1]].encode()
    if arguments[:3] == ("inspect", "--format", "{{.Image}}"):
        return images[arguments[-1]].encode()
    if arguments[:4] == ("image", "inspect", "--format", "{{.Id}}"):
        return configured_images[arguments[-1]].encode()
    raise AssertionError(f"unexpected Docker operation: {arguments}")


def run(rollback=False, digest=None, docker_command=docker):
    output = io.StringIO()
    with patch.object(mode, "docker", docker_command), redirect_stdout(output):
        mode.regenerate(deploy, project, lock, rollback, digest)
    assert marker not in output.getvalue()
    return output.getvalue().strip().split()[-1]


def refuses(action, phrase):
    try:
        action()
    except (mode.PlanRefused, BlockingIOError) as error:
        assert phrase in str(error)
        assert marker not in str(error)
    else:
        raise AssertionError("the Demo rollout should have failed")


digest = run()
assert len(digest) == 64 and not backup.exists()
with lock.open("rb") as held:
    fcntl.flock(held, fcntl.LOCK_EX | fcntl.LOCK_NB)
    refuses(lambda: run(digest=digest), "temporarily unavailable")
refuses(lambda: run(digest="0" * 64), "plan changed")
assert base.read_bytes() == original and not backup.exists()

conflict = project / "compose.override.yaml"
conflict.write_text("services: {}\n")
refuses(run, "alternate Demo Compose file")
conflict.unlink()
with (project / ".env").open("a") as values:
    values.write("COMPOSE_FILE=docker-compose.yml\n")
refuses(run, "selection override")
(project / ".env").write_bytes(protected[project / ".env"])
backend = mode.APP_SERVICES[0]
backend_image = original_model["services"][backend]["image"]
configured_images[backend_image] = "sha256:" + "0" * 64
refuses(lambda: run(digest=digest), "does not match the running image")
configured_images[backend_image] = images[containers[backend]]

# An interpolation change is rejected even when current .env values hide it.
latent_drift = copy.deepcopy(original_raw)
latent_drift["services"][backend]["environment"]["TENANT_CURRENCY"] = "${TENANT_CURRENCY:-CHF}"
base.write_text(yaml.safe_dump(latent_drift))
assert mode.resolved_compose(project) == original_model
refuses(run, "only permitted change")
base.write_bytes(original)


def wrong_default_after_publication(directory, *arguments, data=None):
    if arguments[-3:] == ("config", "--format", "json") and data is None and base.read_bytes() == canonical:
        return json.dumps(original_model).encode()
    return docker(directory, *arguments, data=data)


refuses(lambda: run(digest=run(), docker_command=wrong_default_after_publication), "did not select")
assert base.read_bytes() == original
assert backup.read_bytes() == original
run(digest=run())
assert base.read_bytes() == canonical
assert stat.S_IMODE(base.stat().st_mode) == stat.S_IMODE(backup.stat().st_mode) == 0o664
assert stat.S_IMODE(backup.parent.stat().st_mode) == 0o700
assert {path: path.read_bytes() for path in protected_paths} == protected
rebuilt = mode.resolved_compose(project)
mode.verify_logging_only(original_model, rebuilt)

rollback = run(rollback=True)
backup.chmod(0o600)
refuses(lambda: run(rollback=True, digest=rollback), "metadata differs")
backup.chmod(0o664)
run(rollback=True, digest=rollback)
assert base.read_bytes() == original
assert mode.resolved_compose(project) == original_model
assert {path: path.read_bytes() for path in protected_paths} == protected
print("Canonical Compose regeneration and rollback preserve pins, data paths and all non-logging configuration")
PY
