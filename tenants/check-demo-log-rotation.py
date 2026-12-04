#!/usr/bin/env python3
"""Read the generated and running logging policy for staging Demo."""

import fcntl
import json
import os
from pathlib import Path
import re
import stat
import subprocess
import sys

import yaml


SERVICES = ("backend-demo", "frontend-demo")
DEPLOY_DIR = Path(__file__).resolve().parents[1]
DEMO_DIR = Path("/opt/rumi/tenants/demo")
DEPLOY_LOCK = Path("/tmp/rumi-deploy.lock")


def docker(directory, *arguments):
    result = subprocess.run(("docker", *arguments), cwd=directory, capture_output=True, check=True, timeout=30)
    return result.stdout.decode()


def policy_status(actual, expected):
    if not isinstance(actual, dict):
        return "missing"
    options = actual.get("options")
    if not isinstance(options, dict) or not expected["options"].keys() <= options.keys():
        return "missing"
    if actual.get("driver") != expected["driver"]:
        return "different"
    return "matches" if all(options[key] == value for key, value in expected["options"].items()) else "different"


def template_policies(deploy_dir):
    path = deploy_dir / "tenants/templates/docker-compose.tenant.yml.tpl"
    rendered = yaml.safe_load(path.read_text().replace("__SLUG__", "demo"))
    policies = {}
    for service in SERVICES:
        policy = rendered["services"][service]["logging"]
        if (policy["driver"] != "json-file" or set(policy["options"]) != {"max-size", "max-file"}
                or not re.fullmatch(r"[1-9][0-9]*[kmg]", policy["options"]["max-size"])
                or not re.fullmatch(r"[1-9][0-9]*", policy["options"]["max-file"])):
            raise ValueError("unexpected managed logging policy")
        policies[service] = policy
    return policies


def readback(deploy_dir, directory):
    roles = re.findall(r"^BOX_ROLE=([^\r\n]*)$", (deploy_dir / ".env").read_text(), re.MULTILINE)
    tenant = yaml.safe_load((deploy_dir / "tenants/registry.yml").read_text())["tenants"]["demo"]
    if roles != ["staging"] or any(tenant.get(key) != value for key, value in {
        "box": "staging", "managed": "scripts", "status": "active", "compose_project": "tenant-demo",
    }.items()):
        raise ValueError("expected the active script-managed staging Demo")
    if directory.resolve(strict=True) != directory:
        raise ValueError("expected the canonical Demo directory")

    expected = template_policies(deploy_dir)
    model = json.loads(docker(directory, "compose", "config", "--format", "json"))
    if model["name"] != "tenant-demo":
        raise ValueError("unexpected Compose project")
    results = {}
    for service in SERVICES:
        generated = policy_status(model["services"][service].get("logging"), expected[service])
        container = docker(directory, "compose", "ps", "-q", service).strip()
        running = "not-running"
        if container:
            if not re.fullmatch(r"[a-f0-9]{64}", container):
                raise ValueError("expected one tracked service container")
            config = json.loads(docker(directory, "inspect", "--format", "{{json .HostConfig.LogConfig}}", container))
            running = policy_status({"driver": config["Type"], "options": config["Config"]}, expected[service])
        results[service] = {"generated": generated, "running": running}
    return results


def main():
    try:
        descriptor = os.open(DEPLOY_LOCK, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK)
        with os.fdopen(descriptor, "rb") as lock:
            if not stat.S_ISREG(os.fstat(lock.fileno()).st_mode):
                raise ValueError("expected the existing regular deployment lock")
            fcntl.flock(lock.fileno(), fcntl.LOCK_SH | fcntl.LOCK_NB)
            results = readback(DEPLOY_DIR, DEMO_DIR)
    except BlockingIOError:
        print("Demo logging check stopped because the deployment lock is busy.", file=sys.stderr)
        return 1
    except (OSError, ValueError, KeyError, TypeError, AttributeError, yaml.YAMLError, subprocess.SubprocessError):
        # Compose diagnostics and environment values can contain protected data.
        print("Demo logging check could not verify the staging Demo project.", file=sys.stderr)
        return 1
    print(json.dumps(results))
    return 0 if all(value == "matches" for result in results.values() for value in result.values()) else 2


if __name__ == "__main__":
    sys.exit(main())
