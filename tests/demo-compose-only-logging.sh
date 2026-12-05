#!/usr/bin/env bash
set -euo pipefail

root=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
fixture=$(mktemp -d)
trap 'rm -r -- "$fixture"' EXIT
export DOCKER_HOST="unix://$fixture/absent.sock"
unset DOCKER_CONTEXT COMPOSE_FILE COMPOSE_ENV_FILES COMPOSE_DISABLE_ENV_FILE COMPOSE_PROFILES COMPOSE_PROJECT_NAME

for ineligible in other obresse; do
  if bash "$root/provision-tenant.sh" "$ineligible" --compose-only --plan > "$fixture/scope-refusal" 2>&1; then
    echo 'Compose-only mode must reject other tenants' >&2
    exit 1
  fi
  grep -Fq 'invalid choice' "$fixture/scope-refusal"
done

for slug in demo pidegrill-preview; do
  shared_fixture="$fixture/$slug"
  mkdir "$shared_fixture"
  python3 "$root/tenants/render_tenant_compose.py" render "$slug" > "$shared_fixture/canonical.yml"
  sed "s/__SLUG__/$slug/g" "$root/tenants/templates/docker-compose.tenant.yml.tpl" | cmp "$shared_fixture/canonical.yml" -
  python3 -B - "$root" "$shared_fixture" "$slug" <<'PY'
from contextlib import redirect_stdout
import copy
import fcntl
import importlib.util
import io
import json
import os
from pathlib import Path
import secrets
import shutil
import stat
import sys
from unittest.mock import patch

import yaml

root, fixture = map(Path, sys.argv[1:3])
fixture = fixture.resolve()
slug = sys.argv[3]
label = {'demo': 'Demo', 'pidegrill-preview': 'Pide & Grill Preview'}[slug]
app_services = (f"backend-{slug}", f"frontend-{slug}")
services = (*app_services, f"redis-{slug}")
sys.path.insert(0, str(root / "tenants"))
spec = importlib.util.spec_from_file_location("provision_compose", root / "tenants/render_tenant_compose.py")
mode = importlib.util.module_from_spec(spec)
spec.loader.exec_module(mode)
real_docker = mode.docker
deploy = fixture / "deploy"
project = fixture / slug
project.mkdir()
(deploy / "caddy-tenants").mkdir(parents=True)
(deploy / "tenants/templates").mkdir(parents=True)
if slug == "pidegrill-preview":
    (deploy / "tenants/writer-leases/pidegrill-preview").mkdir(parents=True)
shutil.copyfile(root / mode.TEMPLATE, deploy / mode.TEMPLATE)
(deploy / ".env").write_text("BOX_ROLE=staging\n")
registry = deploy / "tenants/registry.yml"
registry.write_text(
    f"tenants:\n  {slug}: {{box: staging, managed: scripts, status: active, compose_project: tenant-{slug}}}\n"
    "  obresse: {box: staging, managed: scripts, status: active, compose_project: tenant-obresse}\n"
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
route = deploy / "caddy-tenants" / f"{slug}.caddy"
route.write_text("fixture route\n")
lock = fixture / "rumi-deploy.lock"
lock.touch()
base = project / mode.COMPOSE
canonical = (fixture / "canonical.yml").read_bytes()
assert mode.canonical_render(deploy, slug) == canonical

normal_output = fixture / "normal-compose.yml"
normal_output.write_bytes(b"previous ordinary render\n")
normal_output.chmod(0o640)
normal_alias = fixture / "normal-alias.yml"
normal_alias.symlink_to(normal_output.name)
normal_identity = mode.file_identity(normal_output)[2:]
try:
    mode.write_canonical_compose(fixture / "missing-template", slug, normal_alias)
except FileNotFoundError:
    pass
else:
    raise AssertionError("the missing canonical template did not fail")
assert normal_alias.read_bytes() == b"previous ordinary render\n"


def fail_staged_write(path, content, identity):
    path.write_bytes(content[:16])
    raise OSError("synthetic short write")


with patch.object(mode, "stage_file", fail_staged_write):
    try:
        mode.write_canonical_compose(deploy, slug, normal_alias)
    except OSError:
        pass
    else:
        raise AssertionError("the injected renderer write failure did not fail")
assert normal_alias.read_bytes() == b"previous ordinary render\n"
with patch.object(os, "access", return_value=False):
    try:
        mode.write_canonical_compose(deploy, slug, normal_alias)
    except mode.PlanRefused:
        pass
    else:
        raise AssertionError("the writer ignored the existing file permissions")
assert normal_alias.read_bytes() == b"previous ordinary render\n"
mode.write_canonical_compose(deploy, slug, normal_alias)
assert normal_alias.is_symlink() and normal_output.read_bytes() == canonical
assert mode.file_identity(normal_output)[2:] == normal_identity
new_output = fixture / "new-normal-compose.yml"
umask_before = os.umask(0o027)
try:
    mode.write_canonical_compose(deploy, slug, new_output)
finally:
    os.umask(umask_before)
assert new_output.read_bytes() == canonical and stat.S_IMODE(new_output.stat().st_mode) == 0o640
original_raw = yaml.safe_load(canonical)
for service in app_services:
    del original_raw["services"][service]["logging"]
original = yaml.safe_dump(original_raw).encode()
base.write_bytes(original)
base.chmod(0o664)
protected_paths = [project / ".env", project / "app-secrets.json", project / ".provisioned",
                   project / "uploads/retained", route]
protected = {path: path.read_bytes() for path in protected_paths}
containers = {service: letter * 64 for service, letter in zip(services, "abc")}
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
    result = output.getvalue()
    assert marker not in result and result.startswith(f"{label} Compose ")
    return result.strip().split()[-1]


def refuses(action, phrase):
    try:
        action()
    except (mode.PlanRefused, BlockingIOError) as error:
        assert phrase in str(error)
        assert marker not in str(error)
    else:
        raise AssertionError("the Compose-only rollout should have failed")


def validate_lock(path):
    with mode.hold_deploy_lock(path, os.geteuid()) as require_current:
        require_current()


lock_dir = fixture / "shared-locks"
lock_dir.mkdir()
lock_dir.chmod(0o1777)
shared_lock = lock_dir / lock.name
shared_lock.touch()
shared_lock.chmod(0o664)
validate_lock(shared_lock)
lock_dir.chmod(0o777)
refuses(lambda: validate_lock(shared_lock), "directory is not trusted")
lock_dir.chmod(0o1777)
shared_lock.chmod(0o666)
refuses(lambda: validate_lock(shared_lock), "trusted regular file")
shared_lock.chmod(0o664)
real_stat = os.stat


def unexpected_owner(path, *args, **kwargs):
    result = real_stat(path, *args, **kwargs)
    if path == shared_lock.name and kwargs.get("dir_fd") is not None:
        fields = list(result)
        fields[stat.ST_UID] = os.geteuid() + 1
        return os.stat_result(fields)
    return result


with patch.object(os, "stat", unexpected_owner):
    refuses(lambda: validate_lock(shared_lock), "trusted regular file")
alias = lock_dir / "alias"
alias.symlink_to(shared_lock.name)
refuses(lambda: validate_lock(alias), "trusted regular file")
alias.unlink()
os.link(shared_lock, alias)
refuses(lambda: validate_lock(shared_lock), "trusted regular file")
alias.unlink()
os.mkfifo(alias)
refuses(lambda: validate_lock(alias), "trusted regular file")
alias.unlink()
with mode.hold_deploy_lock(shared_lock, os.geteuid()) as require_current:
    # Unrelated directory entries can change while a valid lock is held.
    alias.mkdir()
    require_current()
    alias.rmdir()
    shared_lock.rename(alias)
    shared_lock.touch()
    refuses(require_current, "identity changed")

digest = run()
assert len(digest) == 64 and not backup.exists()
refuses(lambda: mode.regenerate(deploy, fixture / "obresse", lock, False, None), "not allowlisted")
registry_source = registry.read_text()
try:
    registry.write_text(registry_source.replace(f"compose_project: tenant-{slug}", "compose_project: tenant-other"))
    refuses(run, "active scripts-managed staging tenant")
finally:
    registry.write_text(registry_source)
with lock.open("rb") as held:
    fcntl.flock(held, fcntl.LOCK_EX | fcntl.LOCK_NB)
    refuses(lambda: run(digest=digest), "temporarily unavailable")
# Hold the same directory inode as the Demo shell entry points.
writer_fd = os.open(deploy / "tenants", os.O_RDONLY | os.O_DIRECTORY)
try:
    fcntl.flock(writer_fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
    if slug == "demo":
        with patch.object(mode, "sample", side_effect=AssertionError("sampled under contention")):
            refuses(lambda: run(digest=digest), "acquire the Demo writer lock")
    else:
        with patch.object(mode, "hold_demo_writer", side_effect=AssertionError("Pide took the Demo writer lease")):
            assert run() == digest
finally:
    os.close(writer_fd)


def require_writer_order(deploy_dir):
    with lock.open("rb") as observer:
        refuses(lambda: fcntl.flock(observer, fcntl.LOCK_EX | fcntl.LOCK_NB), "temporarily unavailable")
    return real_hold_demo_writer(deploy_dir)


if slug == "demo":
    real_hold_demo_writer = mode.hold_demo_writer
    with patch.object(mode, "hold_demo_writer", require_writer_order):
        assert run() == digest
refuses(lambda: run(digest="0" * 64), "plan changed")
assert base.read_bytes() == original and not backup.exists()

conflict = project / "compose.override.yaml"
conflict.write_text("services: {}\n")
refuses(run, "alternate tenant Compose file")
conflict.unlink()
with (project / ".env").open("a") as values:
    values.write("COMPOSE_FILE=docker-compose.yml\n")
refuses(run, "selection override")
(project / ".env").write_bytes(protected[project / ".env"])
backend = app_services[0]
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
mode.verify_logging_only(original_model, rebuilt, slug)

rollback = run(rollback=True)
backup.chmod(0o600)
refuses(lambda: run(rollback=True, digest=rollback), "metadata differs")
backup.chmod(0o664)
run(rollback=True, digest=rollback)
assert base.read_bytes() == original
assert mode.resolved_compose(project) == original_model
assert {path: path.read_bytes() for path in protected_paths} == protected
print(f"{label} Compose regeneration and rollback preserve pins, data paths and non-logging configuration")
PY
done
