#!/usr/bin/env python3
"""Apply runtime branding and recreate only the pinned staging Demo backend under one lease."""

import argparse
import re
import subprocess
import sys

import yaml

from render_tenant_compose import (DEPLOY_DIR, DEPLOY_LOCK, TENANTS_DIR, PlanRefused,
                                   docker, hold_demo_writer, hold_deploy_lock, regular_file,
                                   resolved_compose)

DEMO_DIR = TENANTS_DIR / "demo"
BACKEND = "backend-demo"
FRONTEND = "frontend-demo"
IMAGE_ID = re.compile(r"sha256:[a-f0-9]{64}")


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


def backend_identity(directory):
    model = resolved_compose(directory)
    reference = model["services"][BACKEND]["image"]
    if not isinstance(reference, str) or not re.fullmatch(r"[A-Za-z0-9][A-Za-z0-9./:_@-]+", reference):
        raise PlanRefused("The Demo backend image reference is invalid.")
    container = running_container(directory, BACKEND)
    running_image = docker(directory, "inspect", "--format", "{{.Image}}", container).decode().strip()
    local_image = docker(directory, "image", "inspect", "--format", "{{.Id}}", reference).decode().strip()
    if not IMAGE_ID.fullmatch(running_image) or running_image != local_image:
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


def recreate_backend(directory):
    command = ("docker", "compose", "up", "-d", "--no-deps", "--force-recreate", "--pull", "never",
               "--wait", "--wait-timeout", "180", BACKEND)
    subprocess.run(command, cwd=directory, capture_output=True, check=True, timeout=210)


def apply(deploy, directory, lock_path, runtime_url):
    with (hold_deploy_lock(lock_path, directory.stat().st_uid) as require_deploy_lock,
          hold_demo_writer(deploy) as require_writer_lock):
        require_scope(deploy, directory)
        previous_backend = backend_identity(directory)
        previous_frontend = running_container(directory, FRONTEND)
        require_deploy_lock()
        require_writer_lock()
        render_branding(deploy, directory, runtime_url)
        if backend_identity(directory) != previous_backend or running_container(directory, FRONTEND) != previous_frontend:
            raise PlanRefused("Demo identity changed after rendering. Inspect the backups before retrying.")
        require_deploy_lock()
        require_writer_lock()
        recreate_backend(directory)
        current_backend = backend_identity(directory)
        if (current_backend[0] == previous_backend[0] or current_backend[1] != previous_backend[1]
                or running_container(directory, FRONTEND) != previous_frontend):
            raise PlanRefused("Demo readback differs from the pinned backend or original frontend. Review before retrying.")
        require_deploy_lock()
        require_writer_lock()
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
