#!/usr/bin/env python3
"""Apply runtime branding and recreate only the pinned staging Demo backend under one lease."""

import argparse
from dataclasses import dataclass, fields
import json
import os
from pathlib import Path
import re
import stat
import subprocess
import sys
import tempfile

import yaml

from demo_branding_model import BACKEND, checked_model, intended_branding, verify_branding_delta
from render_tenant_compose import (DEPLOY_DIR, DEPLOY_LOCK, TENANTS_DIR, PlanRefused,
                                   docker, hold_demo_writer, hold_deploy_lock, stage_file)

DEMO_DIR = TENANTS_DIR / "demo"
FRONTEND = "frontend-demo"
IMAGE_ID = re.compile(r"sha256:[a-f0-9]{64}")
CONFIG_FILES = ("docker-compose.yml", ".env")
TIMEOUT_FILE = "tenants/demo-runtime-branding-timeouts.json"
# Bound each subprocess by the existing five-minute host deploy lock wait budget.
MAX_BRANDING_TIMEOUT_SECONDS = 300


@dataclass(frozen=True)
class BrandingTimeouts:
    renderer_seconds: int
    compose_wait_seconds: int
    compose_process_seconds: int


@dataclass(frozen=True)
class BrandingFile:
    data: bytes
    identity: tuple[int, int, int, int, int]
    modified: int
    changed: int

    def same_contents_and_permissions(self, other):
        return self.data == other.data and self.identity[2:] == other.identity[2:]


@dataclass(frozen=True)
class BrandingState:
    files: dict[str, BrandingFile]
    model: dict


def describe_file(info):
    if not stat.S_ISREG(info.st_mode) or info.st_nlink != 1:
        raise PlanRefused("A branding file or backup is not a regular single-link file.")
    identity = info.st_dev, info.st_ino, stat.S_IMODE(info.st_mode), info.st_uid, info.st_gid
    return identity, info.st_mtime_ns, info.st_ctime_ns


def read_branding_file(path):
    descriptor = os.open(path, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK)
    with os.fdopen(descriptor, "rb") as source:
        initial = describe_file(os.fstat(source.fileno()))
        contents = source.read()
        if (describe_file(os.fstat(source.fileno())) != initial
                or describe_file(path.stat(follow_symlinks=False)) != initial):
            raise PlanRefused("A branding file or backup changed during readback.")
    return BrandingFile(contents, *initial)


def unique_timeout_settings(entries):
    settings = dict(entries)
    if len(settings) != len(entries):
        raise ValueError("Duplicate timeout configuration key.")
    return settings


def load_branding_timeouts(deploy):
    try:
        settings = json.loads(read_branding_file(deploy / TIMEOUT_FILE).data, object_pairs_hook=unique_timeout_settings)
    except (OSError, ValueError, PlanRefused) as error:
        raise PlanRefused(f"Could not read the tracked Demo branding timeout file: {TIMEOUT_FILE}.") from error
    keys = {field.name for field in fields(BrandingTimeouts)}
    if (not isinstance(settings, dict) or settings.keys() != keys
            or any(type(value) is not int or not 0 < value <= MAX_BRANDING_TIMEOUT_SECONDS
                   for value in settings.values())):
        raise PlanRefused(f"Demo branding timeout settings must specify each timeout as a positive integer "
                          f"no greater than {MAX_BRANDING_TIMEOUT_SECONDS} seconds.")
    timeouts = BrandingTimeouts(**settings)
    if timeouts.compose_process_seconds <= timeouts.compose_wait_seconds:
        raise PlanRefused("The Compose process deadline must exceed the Compose health wait.")
    return timeouts


def snapshot_branding(directory):
    return {name: read_branding_file(directory / name) for name in CONFIG_FILES}


def require_reproducible_ownership(directory, files):
    parent = directory.stat()
    actor = os.geteuid()
    group = parent.st_gid
    if (parent.st_uid != actor or parent.st_mode & (stat.S_IWGRP | stat.S_IWOTH)
            or (not parent.st_mode & stat.S_ISGID and group != os.getegid())
            or any(file.identity[3:] != (actor, group) for file in files.values())):
        raise PlanRefused("The Demo renderer cannot preserve the current directory and file ownership. Run as the tenant owner with its group.")


def read_verified_backups(directory, previous, rendered, suffix):
    backups = {}
    for name in CONFIG_FILES:
        if previous[name].identity[2:] != rendered[name].identity[2:]:
            raise PlanRefused("A Demo file changed ownership or permissions during rendering.")
        if previous[name] == rendered[name]:
            continue
        try:
            backup = read_branding_file(directory / (name + suffix))
        except OSError as error:
            raise PlanRefused("An exact renderer backup could not be opened safely before recreation.") from error
        if not backup.same_contents_and_permissions(previous[name]):
            raise PlanRefused("A renderer backup differs from its pre-render file. Backend recreation refused.")
        backups[name] = backup
    return backups


def require_verified_backups(directory, suffix, backups):
    for name, backup in backups.items():
        try:
            current = read_branding_file(directory / (name + suffix))
        except OSError as error:
            raise PlanRefused("A verified renderer backup could no longer be opened safely.") from error
        if current != backup:
            raise PlanRefused("A verified renderer backup changed. No further backend recreate was attempted.")


def running_container(directory, service):
    identity = docker(directory, "compose", "ps", "--status", "running", "-q", service).decode().strip()
    if not re.fullmatch(r"[a-f0-9]{64}", identity):
        raise PlanRefused(f"Expected one running container for {service}.")
    return identity


def configured_backend_image(directory, model):
    reference = model["services"][BACKEND]["image"]
    if not isinstance(reference, str) or not re.fullmatch(r"[A-Za-z0-9][A-Za-z0-9./:_@-]+", reference):
        raise PlanRefused("The Demo backend image reference is invalid.")
    local_image = docker(directory, "image", "inspect", "--format", "{{.Id}}", reference).decode().strip()
    if not IMAGE_ID.fullmatch(local_image):
        raise PlanRefused("The local Demo backend image has no verified immutable ID.")
    return local_image


def backend_image(directory, container):
    return docker(directory, "inspect", "--format", "{{.Image}}", container).decode().strip()


def backend_identity(directory, model):
    local_image = configured_backend_image(directory, model)
    container = running_container(directory, BACKEND)
    running_image = backend_image(directory, container)
    if running_image != local_image:
        raise PlanRefused("The configured local Demo backend image differs from the running image.")
    return container, running_image


def render_branding(deploy, directory, runtime_url, timeouts):
    args = [sys.executable, str(deploy / "tenants/render-runtime-branding.py"), "demo",
            "--deploy-dir", str(deploy), "--tenants-dir", str(directory.parent)]
    if runtime_url is not None:
        args += ["--runtime-url", runtime_url]
    result = subprocess.run(args, cwd=deploy, capture_output=True, text=True,
                            timeout=timeouts.renderer_seconds, check=False)
    if result.returncode:
        raise PlanRefused("Runtime branding render failed before the backend recreate. Inspect any renderer backups.")
    suffix = re.fullmatch(r"Configured runtime branding for demo; no services restarted\. Backup suffix: "
                          r"(\.bak\.runtime-branding-[a-f0-9]{32})", result.stdout.strip())
    if not suffix:
        raise PlanRefused("Branding render succeeded without a verified backup receipt. Inspect it before retrying.")
    print(f"Runtime branding rendered. Backup suffix: {suffix.group(1)}", flush=True)
    return suffix.group(1)


def recreate_backend(directory, timeouts):
    command = ("docker", "compose", "up", "-d", "--no-deps", "--force-recreate", "--pull", "never",
               "--wait", "--wait-timeout", str(timeouts.compose_wait_seconds), BACKEND)
    subprocess.run(command, cwd=directory, capture_output=True, check=True, timeout=timeouts.compose_process_seconds)


def failed_backend_container(directory, model, original_image, frontend):
    if (configured_backend_image(directory, model) != original_image
            or running_container(directory, FRONTEND) != frontend):
        raise PlanRefused("Demo image or frontend changed after failure. The renderer backups were preserved.")
    container = docker(directory, "compose", "ps", "--all", "-q", BACKEND).decode().strip()
    if container and (not re.fullmatch(r"[a-f0-9]{64}", container)
                      or backend_image(directory, container) != original_image):
        raise PlanRefused("The failed backend could not be tied to the original image. Inspect before restoring.")
    return container


def restore_failed_branding(deploy, directory, previous, rendered, suffix, backups, original_image, frontend,
                            check_leases, timeouts):
    if len(backups) != 1:
        raise PlanRefused("Backend recreation failed. Automatic recovery requires exactly one changed file. "
                          "The renderer backups were preserved.")
    filename, backup = next(iter(backups.items()))
    model = checked_model(deploy, directory, rendered.model)
    failed_container = failed_backend_container(directory, model, original_image, frontend)
    with tempfile.TemporaryDirectory(prefix=".branding-recovery.", dir=directory) as work:
        restored = Path(work) / filename
        stage_file(restored, backup.data, backup.identity)
        model = checked_model(deploy, directory, rendered.model)
        if failed_backend_container(directory, model, original_image, frontend) != failed_container:
            raise PlanRefused("The failed backend changed before file restoration. Automatic recovery refused.")
        check_leases()
        require_verified_backups(directory, suffix, backups)
        if snapshot_branding(directory) != rendered.files:
            raise PlanRefused("Demo files changed after rendering. Automatic recovery refused.")
        os.replace(restored, directory / filename)
    print(f"Restored the previous {filename} from the renderer backup.", flush=True)
    try:
        model = checked_model(deploy, directory, previous.model)
        if failed_backend_container(directory, model, original_image, frontend) != failed_container:
            raise PlanRefused("The backend container changed during recovery.")
        restored_snapshot = snapshot_branding(directory)
        if (not restored_snapshot[filename].same_contents_and_permissions(previous.files[filename])
                or any(rendered.files[name] != restored_snapshot[name] for name in CONFIG_FILES if name != filename)):
            raise PlanRefused("The restored files did not match the previous configuration.")
        check_leases()
        checked_model(deploy, directory, previous.model)
        if snapshot_branding(directory) != restored_snapshot:
            raise PlanRefused("The restored files changed before the recovery recreate.")
        recreate_backend(directory, timeouts)
        model = checked_model(deploy, directory, previous.model)
        current, current_image = backend_identity(directory, model)
        if (current == failed_container or current_image != original_image
                or running_container(directory, FRONTEND) != frontend
                or snapshot_branding(directory) != restored_snapshot):
            raise PlanRefused("The recovery readback did not match the original Demo identities.")
        check_leases()
    except (PlanRefused, OSError, KeyError, TypeError, ValueError, AttributeError, yaml.YAMLError,
            subprocess.SubprocessError) as error:
        raise PlanRefused("The previous file was restored. Exact backend recovery could not be verified. "
                          "Inspect before retrying.") from error


def apply(deploy, directory, lock_path, runtime_url):
    with (hold_deploy_lock(lock_path, directory.stat().st_uid) as require_deploy_lock,
          hold_demo_writer(deploy) as require_writer_lock):
        runtime_url, keys = intended_branding(deploy, runtime_url)
        timeouts = load_branding_timeouts(deploy)
        model = checked_model(deploy, directory)
        previous = BrandingState(snapshot_branding(directory), model)
        require_reproducible_ownership(directory, previous.files)
        previous_backend = backend_identity(directory, model)
        previous_frontend = running_container(directory, FRONTEND)

        def check_leases():
            require_deploy_lock()
            require_writer_lock()

        check_leases()
        if snapshot_branding(directory) != previous.files:
            raise PlanRefused("Demo configuration changed before rendering. Backend recreation refused.")
        suffix = render_branding(deploy, directory, runtime_url, timeouts)
        rendered = BrandingState(snapshot_branding(directory), checked_model(deploy, directory))
        verify_branding_delta(previous.model, rendered.model, runtime_url, keys)
        backups = read_verified_backups(directory, previous.files, rendered.files, suffix)
        if (backend_identity(directory, rendered.model) != previous_backend
                or running_container(directory, FRONTEND) != previous_frontend):
            raise PlanRefused("Demo identity changed after rendering. Inspect the backups before retrying.")
        check_leases()
        checked_model(deploy, directory, rendered.model)
        require_verified_backups(directory, suffix, backups)
        if snapshot_branding(directory) != rendered.files:
            raise PlanRefused("Demo configuration changed after rendering. Backend recreation refused.")
        try:
            recreate_backend(directory, timeouts)
        except subprocess.CalledProcessError as error:
            restore_failed_branding(deploy, directory, previous, rendered, suffix, backups, previous_backend[1],
                                    previous_frontend, check_leases, timeouts)
            raise PlanRefused("Branding deployment failed. The previous configuration and same-image backend "
                              "were restored.") from error
        except subprocess.TimeoutExpired as error:
            raise PlanRefused("Compose did not confirm termination. The renderer backups were preserved. "
                              "Inspect the Demo project before attempting recovery.") from error
        model = checked_model(deploy, directory, rendered.model)
        current_backend = backend_identity(directory, model)
        if (current_backend[0] == previous_backend[0] or current_backend[1] != previous_backend[1]
                or running_container(directory, FRONTEND) != previous_frontend
                or snapshot_branding(directory) != rendered.files):
            raise PlanRefused("Demo readback differs from the verified configuration, backend or original frontend. "
                              "Review before retrying.")
        check_leases()
        print(f"Demo backend recreated using {current_backend[1]}. Frontend container identity verified.")


def main():
    parser = argparse.ArgumentParser(description=__doc__, allow_abbrev=False)
    parser.add_argument("--runtime-url", required=True)
    args = parser.parse_args()
    try:
        apply(DEPLOY_DIR, DEMO_DIR, DEPLOY_LOCK, args.runtime_url)
    except BlockingIOError:
        print("The host deploy lock is held. Retry after the current operation finishes.", file=sys.stderr)
        return 1
    except PlanRefused as refusal:
        print(str(refusal), file=sys.stderr)
        return 1
    except (OSError, KeyError, TypeError, ValueError, AttributeError, yaml.YAMLError, subprocess.SubprocessError):
        print("Demo runtime branding was not verified. Check the stage and any renderer backups before retrying.",
              file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
