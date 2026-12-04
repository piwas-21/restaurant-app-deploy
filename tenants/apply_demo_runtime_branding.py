#!/usr/bin/env python3
"""Apply runtime branding and recreate only the pinned staging Demo backend under one lease."""

import argparse
from dataclasses import dataclass
import os
from pathlib import Path
import re
import stat
import subprocess
import sys
import tempfile

import yaml

from render_tenant_compose import (DEPLOY_DIR, DEPLOY_LOCK, TENANTS_DIR, PlanRefused,
                                   docker, hold_demo_writer, hold_deploy_lock, regular_file,
                                   resolved_compose, stage_file)

DEMO_DIR = TENANTS_DIR / "demo"
BACKEND = "backend-demo"
FRONTEND = "frontend-demo"
IMAGE_ID = re.compile(r"sha256:[a-f0-9]{64}")
CONFIG_FILES = ("docker-compose.yml", ".env")


@dataclass(frozen=True)
class BrandingFile:
    data: bytes
    identity: tuple[int, int, int, int, int]
    modified: int
    changed: int

    def same_contents_and_permissions(self, other):
        return self.data == other.data and self.identity[2:] == other.identity[2:]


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


def snapshot_branding(directory):
    return {name: read_branding_file(directory / name) for name in CONFIG_FILES}


def require_scope(deploy, directory):
    roles = re.findall(r"^BOX_ROLE=([^\r\n]*)$", (deploy / ".env").read_text(), re.MULTILINE)
    demo = yaml.safe_load((deploy / "tenants/registry.yml").read_text())["tenants"]["demo"]
    expected = {"box": "staging", "managed": "scripts", "status": "active", "compose_project": "tenant-demo"}
    if roles != ["staging"] or any(demo.get(key) != value for key, value in expected.items()):
        raise PlanRefused("Expected the active scripts-managed staging Demo.")
    if directory.resolve(strict=True) != directory:
        raise PlanRefused("Expected the canonical Demo directory.")
    regular_file(directory / ".provisioned")
    regular_file(directory / ".env")
    regular_file(directory / "docker-compose.yml")


def running_container(directory, service):
    identity = docker(directory, "compose", "ps", "--status", "running", "-q", service).decode().strip()
    if not re.fullmatch(r"[a-f0-9]{64}", identity):
        raise PlanRefused(f"Expected one running container for {service}.")
    return identity


def configured_backend_image(directory):
    model = resolved_compose(directory)
    reference = model["services"][BACKEND]["image"]
    if not isinstance(reference, str) or not re.fullmatch(r"[A-Za-z0-9][A-Za-z0-9./:_@-]+", reference):
        raise PlanRefused("The Demo backend image reference is invalid.")
    local_image = docker(directory, "image", "inspect", "--format", "{{.Id}}", reference).decode().strip()
    if not IMAGE_ID.fullmatch(local_image):
        raise PlanRefused("The local Demo backend image has no verified immutable ID.")
    return local_image


def backend_image(directory, container):
    return docker(directory, "inspect", "--format", "{{.Image}}", container).decode().strip()


def backend_identity(directory):
    local_image = configured_backend_image(directory)
    container = running_container(directory, BACKEND)
    running_image = backend_image(directory, container)
    if running_image != local_image:
        raise PlanRefused("The configured local Demo backend image differs from the running image.")
    return container, running_image


def render_branding(deploy, directory, runtime_url):
    args = [sys.executable, str(deploy / "tenants/render-runtime-branding.py"), "demo",
            "--deploy-dir", str(deploy), "--tenants-dir", str(directory.parent)]
    if runtime_url is not None:
        args += ["--runtime-url", runtime_url]
    result = subprocess.run(args, cwd=deploy, capture_output=True, text=True, timeout=30, check=False)
    if result.returncode:
        raise PlanRefused("Runtime branding render failed before the backend recreate. Inspect any renderer backups.")
    suffix = re.fullmatch(r"Configured runtime branding for demo; no services restarted\. Backup suffix: "
                          r"(\.bak\.runtime-branding-[a-f0-9]{32})", result.stdout.strip())
    if not suffix:
        raise PlanRefused("Branding render succeeded without a verified backup receipt. Inspect it before retrying.")
    print(f"Runtime branding rendered. Backup suffix: {suffix.group(1)}", flush=True)
    return suffix.group(1)


def recreate_backend(directory):
    command = ("docker", "compose", "up", "-d", "--no-deps", "--force-recreate", "--pull", "never",
               "--wait", "--wait-timeout", "180", BACKEND)
    subprocess.run(command, cwd=directory, capture_output=True, check=True, timeout=210)


def failed_backend_container(directory, original_image, frontend):
    if (configured_backend_image(directory) != original_image
            or running_container(directory, FRONTEND) != frontend):
        raise PlanRefused("Demo image or frontend changed after failure. The renderer backups were preserved.")
    container = docker(directory, "compose", "ps", "--all", "-q", BACKEND).decode().strip()
    if container and (not re.fullmatch(r"[a-f0-9]{64}", container)
                      or backend_image(directory, container) != original_image):
        raise PlanRefused("The failed backend could not be tied to the original image. Inspect before restoring.")
    return container


def restore_failed_branding(directory, previous, rendered, suffix, original_image, frontend, check_leases):
    changed = [name for name in CONFIG_FILES if previous[name] != rendered[name]]
    if len(changed) != 1:
        raise PlanRefused("Backend recreation failed. Automatic recovery requires exactly one changed file. "
                          "The renderer backups were preserved.")
    filename = changed[0]
    backup_path = directory / (filename + suffix)
    try:
        backup = read_branding_file(backup_path)
    except OSError as error:
        raise PlanRefused("The exact renderer backup could not be opened safely. Automatic recovery refused.") from error
    if not backup.same_contents_and_permissions(previous[filename]):
        raise PlanRefused("The renderer backup differs from the pre-render file. Automatic recovery refused.")
    failed_container = failed_backend_container(directory, original_image, frontend)
    with tempfile.TemporaryDirectory(prefix=".branding-recovery.", dir=directory) as work:
        restored = Path(work) / filename
        stage_file(restored, backup.data, backup.identity)
        if failed_backend_container(directory, original_image, frontend) != failed_container:
            raise PlanRefused("The failed backend changed before file restoration. Automatic recovery refused.")
        check_leases()
        if (snapshot_branding(directory) != rendered or read_branding_file(backup_path) != backup):
            raise PlanRefused("Demo files or the renderer backup changed after rendering. Automatic recovery refused.")
        os.replace(restored, directory / filename)
    print(f"Restored the previous {filename} from the renderer backup.", flush=True)
    try:
        if failed_backend_container(directory, original_image, frontend) != failed_container:
            raise PlanRefused("The backend container changed during recovery.")
        restored_snapshot = snapshot_branding(directory)
        if (not restored_snapshot[filename].same_contents_and_permissions(previous[filename])
                or any(rendered[name] != restored_snapshot[name] for name in CONFIG_FILES if name != filename)):
            raise PlanRefused("The restored files did not match the previous configuration.")
        check_leases()
        recreate_backend(directory)
        current, current_image = backend_identity(directory)
        if (current == failed_container or current_image != original_image
                or running_container(directory, FRONTEND) != frontend
                or snapshot_branding(directory) != restored_snapshot):
            raise PlanRefused("The recovery readback did not match the original Demo identities.")
        check_leases()
    except (PlanRefused, OSError, KeyError, TypeError, ValueError, AttributeError, subprocess.SubprocessError) as error:
        raise PlanRefused("The previous file was restored. Exact backend recovery could not be verified. "
                          "Inspect before retrying.") from error


def apply(deploy, directory, lock_path, runtime_url):
    with (hold_deploy_lock(lock_path, directory.stat().st_uid) as require_deploy_lock,
          hold_demo_writer(deploy) as require_writer_lock):
        require_scope(deploy, directory)
        previous_backend = backend_identity(directory)
        previous_frontend = running_container(directory, FRONTEND)

        def check_leases():
            require_deploy_lock()
            require_writer_lock()

        previous = snapshot_branding(directory)
        check_leases()
        suffix = render_branding(deploy, directory, runtime_url)
        rendered = snapshot_branding(directory)
        if backend_identity(directory) != previous_backend or running_container(directory, FRONTEND) != previous_frontend:
            raise PlanRefused("Demo identity changed after rendering. Inspect the backups before retrying.")
        check_leases()
        if snapshot_branding(directory) != rendered:
            raise PlanRefused("Demo configuration changed after rendering. Backend recreation refused.")
        try:
            recreate_backend(directory)
        except subprocess.CalledProcessError as error:
            require_scope(deploy, directory)
            restore_failed_branding(directory, previous, rendered, suffix, previous_backend[1],
                                    previous_frontend, check_leases)
            raise PlanRefused("Branding deployment failed. The previous configuration and same-image backend "
                              "were restored.") from error
        except subprocess.TimeoutExpired as error:
            raise PlanRefused("Compose did not confirm termination. The renderer backups were preserved. "
                              "Inspect the Demo project before attempting recovery.") from error
        current_backend = backend_identity(directory)
        if (current_backend[0] == previous_backend[0] or current_backend[1] != previous_backend[1]
                or running_container(directory, FRONTEND) != previous_frontend):
            raise PlanRefused("Demo readback differs from the pinned backend or original frontend. Review before retrying.")
        check_leases()
        print(f"Demo backend recreated using {current_backend[1]}. Frontend container identity verified.")


def main():
    parser = argparse.ArgumentParser(description=__doc__, allow_abbrev=False)
    parser.add_argument("--runtime-url")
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
