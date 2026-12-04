#!/usr/bin/env python3
"""Read the generated and running logging policy for staging Demo."""

import json
from pathlib import Path
import re
import subprocess
import sys

import yaml


SERVICES = ("backend-demo", "frontend-demo")
DEPLOY_DIR = Path(__file__).resolve().parents[1]
DEMO_DIR = Path("/opt/rumi/tenants/demo")


class ReadbackChanged(Exception):
    pass


def docker(directory, *arguments):
    result = subprocess.run(("docker", *arguments), cwd=directory, capture_output=True, check=True, timeout=30)
    return result.stdout.decode()


def policy_status(actual, expected):
    if not isinstance(actual, dict):
        return "missing"
    options = actual.get("options")
    if not isinstance(options, dict) or expected["options"].keys() - options.keys():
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
                or not re.fullmatch(r"[1-9]\d*[kmg]", policy["options"]["max-size"], re.ASCII)
                or not re.fullmatch(r"[1-9]\d*", policy["options"]["max-file"], re.ASCII)):
            raise ValueError("unexpected managed logging policy")
        policies[service] = policy
    return policies


def sample_services(directory):
    model = json.loads(docker(directory, "compose", "config", "--format", "json"))
    if model["name"] != "tenant-demo":
        raise ValueError("unexpected Compose project")
    samples = {}
    for service in SERVICES:
        generated = model["services"][service].get("logging")
        container = docker(directory, "compose", "ps", "-q", service).strip()
        running = None
        if container:
            if not re.fullmatch(r"[a-f0-9]{64}", container):
                raise ValueError("expected one tracked service container")
            config = json.loads(docker(directory, "inspect", "--format", "{{json .HostConfig.LogConfig}}", container))
            running = {"driver": config["Type"], "options": config["Config"]}
        samples[service] = (generated, container, running)
    return samples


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
    observed = sample_services(directory)
    if sample_services(directory) != observed or template_policies(deploy_dir) != expected:
        raise ReadbackChanged
    return {
        service: {
            "generated": policy_status(generated, expected[service]),
            "running": policy_status(running, expected[service]) if container else "not-running",
        }
        for service, (generated, container, running) in observed.items()
    }


def main():
    try:
        results = readback(DEPLOY_DIR, DEMO_DIR)
    except ReadbackChanged:
        print("Demo logging check stopped because the project changed during readback.", file=sys.stderr)
        return 1
    except (OSError, ValueError, KeyError, TypeError, AttributeError, yaml.YAMLError, subprocess.SubprocessError):
        # Compose diagnostics and environment values can contain protected data.
        print("Demo logging check could not verify the staging Demo project.", file=sys.stderr)
        return 1
    print(json.dumps(results))
    return 0 if all(value == "matches" for result in results.values() for value in result.values()) else 2


if __name__ == "__main__":
    sys.exit(main())
