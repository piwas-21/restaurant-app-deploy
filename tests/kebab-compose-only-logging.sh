#!/usr/bin/env bash
set -euo pipefail

root=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
fixture=$(mktemp -d)
trap 'rm -r -- "$fixture"' EXIT
export DOCKER_HOST="unix://$fixture/absent.sock"
unset DOCKER_CONTEXT COMPOSE_FILE COMPOSE_ENV_FILES COMPOSE_DISABLE_ENV_FILE COMPOSE_PROFILES COMPOSE_PROJECT_NAME

bash "$root/provision-tenant.sh" kebabdilhan --compose-only --help > "$fixture/help"
grep -Fq -- '--plan-rollback' "$fixture/help"

python3 -B - "$root" "$fixture" <<'PY'
from contextlib import redirect_stdout
from copy import deepcopy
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
sys.path.insert(0, str(root / "tenants"))
spec = importlib.util.spec_from_file_location("provision_compose", root / "tenants/render_tenant_compose.py")
mode = importlib.util.module_from_spec(spec)
spec.loader.exec_module(mode)
native_docker = mode.docker

slug = "kebabdilhan"
backend, frontend, redis = (f"{role}-{slug}" for role in ("backend", "frontend", "redis"))
index = "sha256:858f009f9709ce576febc734aa78b8f6d624b82571f9ddb6bda4377c833b3499"
leaf = "sha256:ca0acbb137c1dc3339c8b147a58fd6f42775d4599327b50e7b116c23de501af2"
deploy = fixture / "deploy"
project = fixture / slug
project.mkdir()
(deploy / "tenants/templates").mkdir(parents=True)
(deploy / "tenants/writer-leases/kebabdilhan").mkdir(parents=True)
(deploy / "caddy-tenants").mkdir()
shutil.copyfile(root / mode.TEMPLATE, deploy / mode.TEMPLATE)
box = deploy / ".env"
box.write_text("BOX_ROLE=staging\n")
(deploy / "tenants/registry.yml").write_text(
    "tenants:\n  kebabdilhan: {box: staging, managed: scripts, status: active, compose_project: tenant-kebabdilhan}\n"
)
environment = project / ".env"
marker = secrets.token_urlsafe(24)
fixture_env = {"FRONTEND_TAG": "fixture", "TENANT_DB": "fixture", "TENANT_DB_ROLE": "fixture",
               "TENANT_DB_PASSWORD": marker, "TENANT_CURRENCY": "EUR", "TENANT_LANGUAGES": "en",
               "TENANT_MODULES": "", "FIXTURE_WORKSPACE": "true"}
environment.write_text("".join(f"{key}={value}\n" for key, value in fixture_env.items()))
provisioned = project / ".provisioned"
secret_file = project / "app-secrets.json"
route = deploy / "caddy-tenants/kebabdilhan.caddy"
for path in (provisioned, secret_file, route):
    path.write_text("fixture-only\n")
protected = {path: path.read_bytes() for path in (environment, provisioned, secret_file, route)}
lock = fixture / "deploy.lock"
lock.touch()

canonical = mode.canonical_render(deploy, slug)
historical = yaml.safe_load(canonical)
for app in (backend, frontend):
    del historical["services"][app]["logging"]
backend_env = historical["services"][backend]["environment"]
del backend_env["TenantFeatures__EnforceSauceMinimum"]
del backend_env["TenantFeatures__OptionSetMaterializationEnabled"]
backend_env["TenantFeatures__ServerWorkspaceV2"] = "${FIXTURE_WORKSPACE:-true}"
original = b"# Existing operator text\n" + yaml.safe_dump(historical, sort_keys=False).encode()
compose = project / mode.COMPOSE
compose.write_bytes(original)
compose.chmod(0o664)
backup = project / mode.BACKUP_DIR / mode.COMPOSE

old_model = mode.resolved_compose(project)
refs = {role: old_model["services"][role]["image"] for role in (backend, frontend, redis)}
containers = {role: letter * 64 for role, letter in zip(refs, "abc")}
app_images = {containers[backend]: "sha256:" + "d" * 64, containers[frontend]: "sha256:" + "e" * 64}
local = {refs[backend]: app_images[containers[backend]], refs[frontend]: app_images[containers[frontend]]}
redis_id = "sha256:" + "f" * 64
approved_index = {"digest": index, "mediaType": "application/vnd.oci.image.index.v1+json"}
redis_index = approved_index
redis_record = [redis_id, refs[redis], {"digest": leaf, "platform": {"os": "linux", "architecture": "amd64"}}]
approved_record = deepcopy(redis_record)


def docker(directory, *args, data=None):
    assert directory == project
    if args[0] == "compose" and "config" in args:
        return native_docker(directory, *args, data=data)
    if args[:5] == ("compose", "ps", "--status", "running", "-q"):
        return containers[args[-1]].encode()
    if args[:3] == ("inspect", "--format", "{{.Image}}"):
        return app_images[args[-1]].encode()
    if args[:4] == ("image", "inspect", "--format", "{{.Id}}"):
        assert args[-1] != refs[redis], "mutable Redis was resolved"
        return local[args[-1]].encode()
    if args[:4] == ("image", "inspect", "--format", "{{json .Descriptor}}"):
        assert args[-1] == redis_id, "Redis descriptor was fetched by mutable tag or assumed index"
        return json.dumps(redis_index).encode()
    if args[:2] == ("inspect", "--format") and args[-1] == containers[redis]:
        assert all(field in args[2] for field in (".Image", ".Config.Image", ".ImageManifestDescriptor"))
        return json.dumps(redis_record).encode()
    raise AssertionError(f"unexpected Docker operation: {args}")


def run(rollback=False, digest=None):
    output = io.StringIO()
    with patch.object(mode, "docker", docker), redirect_stdout(output):
        mode.regenerate(deploy, project, lock, rollback, digest)
    assert marker not in output.getvalue()
    return output.getvalue().split()


def refuses(phrase, rollback=False, digest=None):
    try:
        run(rollback=rollback, digest=digest)
    except mode.PlanRefused as refusal:
        assert phrase in str(refusal) and marker not in str(refusal)
    else:
        raise AssertionError("the Kebab logging request should have been refused")


digest = run()[-1]
assert len(digest) == 64 and compose.read_bytes() == original and not backup.exists()
for wrong_index in (None, dict(approved_index, digest='sha256:' + '0' * 64),
                    dict(approved_index, mediaType='application/vnd.oci.image.manifest.v1+json')):
    redis_index = wrong_index
    refuses("Redis index, selected manifest or reference is unverified", digest=digest)
redis_index = approved_index
redis_record[0] = "redis:mutable"
refuses("Redis local image ID is invalid", digest=digest)
for wrong in ([redis_id, 'redis:unapproved', approved_record[2]],
              [redis_id, refs[redis], None],
              [redis_id, refs[redis], dict(approved_record[2], digest='sha256:' + '0' * 64)],
              [redis_id, refs[redis], dict(approved_record[2], platform={"os": "linux", "architecture": "arm64"})]):
    redis_record[:] = wrong
    refuses("Redis index, selected manifest or reference is unverified", digest=digest)
redis_record[:] = approved_record
for app in (backend, frontend):
    image = local[refs[app]]
    local[refs[app]] = 'sha256:' + '0' * 64
    refuses("does not match the running image", digest=digest)
    local[refs[app]] = image

environment.write_bytes(protected[environment].replace(b"FIXTURE_WORKSPACE=true", b"FIXTURE_WORKSPACE=false"))
refuses("workspace setting no longer resolves", digest=digest)
environment.write_bytes(protected[environment])
compose.write_bytes(original.replace(b"image: redis:7-alpine", b"image: redis:unapproved"))
assert compose.read_bytes() != original
refuses("differs from the reviewed predecessor", digest=digest)
try:
    mode.kebab_logging_candidate(original + b"\nservices: {}\n", canonical)
except mode.PlanRefused as refusal:
    assert "contains a duplicate key" in str(refusal)
else:
    raise AssertionError("a duplicate key was accepted by the byte-preserving renderer")
compose.write_bytes(original.replace(b"\n  backend-kebabdilhan:\n", b"\n  backend-kebabdilhan: # different\n"))
refuses("service header is not in the reviewed form", digest=digest)
compose.write_bytes(original)
assert not backup.exists()

run(digest=run()[-1])
applied = compose.read_bytes()
for block in (b"    logging:\n      driver: json-file\n      options:\n        max-size: 128m\n        max-file: '24'\n",
              b"    logging:\n      driver: json-file\n      options:\n        max-size: 10m\n        max-file: '3'\n"):
    assert applied.count(block) == 1
    applied = applied.replace(block, b"", 1)
assert applied == original and backup.read_bytes() == original
assert stat.S_IMODE(compose.stat().st_mode) == stat.S_IMODE(backup.stat().st_mode) == 0o664
new_model = mode.resolved_compose(project)
assert new_model["services"][redis] == old_model["services"][redis]
mode.verify_logging_only(old_model, new_model, slug)

rollback = run(rollback=True)[-1]
installed = compose.read_bytes()
compose.write_bytes(installed + b"# Changed since logging plan\n")
refuses("no longer matches the approved logging render", rollback=True, digest=rollback)
compose.write_bytes(installed)
run(rollback=True, digest=run(rollback=True)[-1])
assert compose.read_bytes() == original and mode.resolved_compose(project) == old_model
assert all(path.read_bytes() == value for path, value in protected.items())
print("Kebab logging changes only app logging bytes, attests Redis index and manifest, and restores exact backup")
PY
