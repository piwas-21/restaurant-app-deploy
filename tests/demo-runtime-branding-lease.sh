#!/usr/bin/env bash
set -euo pipefail

here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
PYTHONDONTWRITEBYTECODE=1 python3 - "$here/.." <<'PY'
import contextlib
import fcntl
import io
import json
import os
import shutil
from pathlib import Path
import subprocess
import sys
import tempfile
from unittest.mock import patch

source = Path(sys.argv[1]).resolve()
sys.path.insert(0, str(source / "tenants"))
import apply_demo_runtime_branding as command
import render_tenant_compose as compose

old_container = "a" * 64
new_container = "b" * 64
frontend = "c" * 64
image = "sha256:" + "d" * 64
other_image = "sha256:" + "f" * 64
run_process = subprocess.run
backend_ref = "backend:fixture"
default_timeouts = {"renderer_seconds": 30, "compose_wait_seconds": 180, "compose_process_seconds": 210}


def expected_up(wait):
    return ("docker", "compose", "up", "-d", "--no-deps", "--force-recreate", "--pull", "never",
            "--wait", "--wait-timeout", str(wait), "backend-demo")


def require_taken(path):
    descriptor = os.open(path, os.O_RDONLY)
    try:
        try:
            fcntl.flock(descriptor, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except BlockingIOError:
            return
        raise AssertionError(f"Operation escaped {path.name} lease")
    finally:
        os.close(descriptor)


def refuses(action, phrase):
    try:
        action()
    except (command.PlanRefused, BlockingIOError) as error:
        assert phrase in str(error), error
    else:
        raise AssertionError(f"Expected refusal containing {phrase}")


def check(root):
    deploy = root / "deploy"
    writer = deploy / "tenants"
    writer.mkdir(parents=True)
    shutil.copyfile(source / "tenants/render-runtime-branding.py", writer / "render-runtime-branding.py")
    shutil.copytree(source / "tenants/templates", writer / "templates")
    timeout_file = deploy / command.TIMEOUT_FILE
    shutil.copyfile(source / command.TIMEOUT_FILE, timeout_file)
    original_timeouts = timeout_file.read_text()
    assert json.loads(original_timeouts) == default_timeouts
    def set_staging(host):
        (deploy / ".env").write_text(f"BOX_ROLE=staging\nSOFRA_STAGING_DOMAIN={host}\n")

    set_staging("branding.fixture.invalid")
    (writer / "registry.yml").write_text(
        "tenants:\n  demo: {box: staging, managed: scripts, status: active, compose_project: tenant-demo}\n"
    )
    directory = root / "demo"
    directory.mkdir()
    initial_env = "BACKEND_TAG=fixture\n"
    initial_compose = """name: tenant-demo
services:
  backend-demo:
    image: backend:fixture
    environment:
      Partner__Name: old
      Partner__Url: ''
  frontend-demo:
    image: frontend:fixture
  redis-demo:
    image: redis:fixture
"""
    (directory / ".env").write_text(initial_env)
    (directory / "docker-compose.yml").write_text(initial_compose)
    (directory / ".provisioned").write_text("fixture\n")
    lock = root / "deploy.lock"
    lock.touch()
    events = []
    runtime = {command.BACKEND: old_container, command.FRONTEND: frontend}
    controls = {"image": image, "render": True, "disturb_frontend": False, "recreate_failure": None,
                "timeouts": default_timeouts}
    runtime_url = "https://branding.fixture.invalid/api/public/tenant-branding"
    os.environ["DOCKER_HOST"] = f"unix://{root}/absent.sock"
    for key in (*compose.ENV_OVERRIDES, "COMPOSE_PROJECT_NAME", "DOCKER_CONTEXT"):
        os.environ.pop(key, None)

    def assert_locks():
        require_taken(lock)
        require_taken(writer)

    real_docker = compose.docker

    def docker(project, *args, data=None):
        assert project == directory
        assert_locks()
        if args[0] == "compose" and "config" in args:
            output = real_docker(project, *args, data=data)
            if controls.get("effective_drift") and events == ["render"] and args[-1] == "json":
                model = json.loads(output)
                model["services"][command.BACKEND]["environment"]["UNRELATED_FIXTURE_SETTING"] = "unexpected"
                return json.dumps(model).encode()
            return output
        if args[:2] == ("compose", "ps") and args[-2] == "-q":
            return runtime[args[-1]].encode()
        if args[:3] == ("inspect", "--format", "{{.Image}}"):
            assert args[-1] == runtime[command.BACKEND]
            return image.encode()
        assert args == ("image", "inspect", "--format", "{{.Id}}", backend_ref), args
        return controls["image"].encode()

    def child(args, **kwargs):
        assert_locks()
        if args[0] == sys.executable:
            expected = [sys.executable, str(writer / "render-runtime-branding.py"), "demo",
                        "--deploy-dir", str(deploy), "--tenants-dir", str(root), "--runtime-url", runtime_url]
            assert args == expected and kwargs["timeout"] == controls["timeouts"]["renderer_seconds"]
            events.append("render")
            if not controls["render"]:
                return subprocess.CompletedProcess(args, 2, stdout="", stderr="synthetic refusal")
            result = run_process(args, **kwargs)
            if controls.get("tamper_backup"):
                (backup,) = directory.glob(".env.bak.runtime-branding-*")
                backup.chmod(backup.stat().st_mode ^ 0o040)
            return result
        if args[:2] == ("docker", "compose") and "config" in args:
            return run_process(args, **kwargs)
        assert args == expected_up(controls["timeouts"]["compose_wait_seconds"]) and kwargs["cwd"] == directory
        assert kwargs["timeout"] == controls["timeouts"]["compose_process_seconds"]
        events.append("recreate backend")
        runtime[command.BACKEND] = old_container if runtime[command.BACKEND] == new_container else new_container
        failure = controls.pop("recreate_failure", None)
        if failure == "selection":
            (directory / "docker-compose.override.yml").write_text("services: {}\n")
        if failure in ("selection", "exit"):
            raise subprocess.CalledProcessError(1, args)
        if failure == "timeout":
            raise subprocess.TimeoutExpired(args, kwargs["timeout"])
        if controls["disturb_frontend"]:
            runtime[command.FRONTEND] = "1" * 64
        return subprocess.CompletedProcess(args, 0)

    real_hold_demo_writer = command.hold_demo_writer

    def check_order(deploy_dir):
        require_taken(lock)
        return real_hold_demo_writer(deploy_dir)

    def apply():
        command.apply(deploy, directory, lock, runtime_url)

    def reset_files():
        (directory / ".env").write_text(initial_env)
        (directory / "docker-compose.yml").write_text(initial_compose)
        for backup in directory.glob("*.bak.runtime-branding-*"):
            backup.unlink()
        events.clear()

    with (patch.object(compose, "docker", docker), patch.object(command, "docker", docker),
          patch.object(command, "hold_demo_writer", check_order), patch.object(command.subprocess, "run", child)):
        with lock.open("rb") as held:
            fcntl.flock(held, fcntl.LOCK_EX | fcntl.LOCK_NB)
            with patch.object(command, "checked_model", side_effect=AssertionError("scope ran while contended")):
                refuses(apply, "temporarily unavailable")
        writer_fd = os.open(writer, os.O_RDONLY)
        try:
            fcntl.flock(writer_fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
            with patch.object(command, "checked_model", side_effect=AssertionError("scope ran while contended")):
                refuses(apply, "acquire the Demo writer lock")
        finally:
            os.close(writer_fd)
        assert events == []
        print("PASS competing host or Demo writer refuses before rendering or Docker calls")

        refuses(lambda: command.apply(deploy, directory, lock, None), "explicit staging runtime branding URL")
        production_url = "https://sofrapiwas.com/api/public/tenant-branding"
        refuses(lambda: command.apply(deploy, directory, lock, production_url), "configured staging Sofra domain")
        set_staging("sofrapiwas.com")
        refuses(lambda: command.apply(deploy, directory, lock, production_url), "configured staging Sofra domain")
        set_staging("branding.fixture.invalid")
        with patch.object(command.os, "getegid", return_value=directory.stat().st_gid + 1):
            refuses(apply, "cannot preserve the current directory and file ownership")
        assert events == []
        assert (directory / ".env").read_text() == initial_env
        assert (directory / "docker-compose.yml").read_text() == initial_compose
        print("PASS omitted or production URL and actor/group mismatch refuse before rendering")

        with patch.object(command, "checked_model", side_effect=AssertionError("Compose ran with invalid timeouts")):
            timeout_file.unlink()
            refuses(apply, "Could not read the tracked Demo branding timeout file")
            for invalid in ({**default_timeouts, "renderer_seconds": True},
                            {**default_timeouts, "renderer_seconds": 0},
                            {**default_timeouts, "compose_wait_seconds": 301},
                            {**default_timeouts, "unexpected": 5}, {"renderer_seconds": 30}):
                timeout_file.write_text(json.dumps(invalid))
                refuses(apply, "positive integer")
            for process_seconds in (180, 179):
                timeout_file.write_text(json.dumps({**default_timeouts, "compose_process_seconds": process_seconds}))
                refuses(apply, "process deadline must exceed")
            for malformed in ("invalid json", '{"renderer_seconds": 30, "renderer_seconds": 20}'):
                timeout_file.write_text(malformed)
                refuses(apply, "Could not read the tracked Demo branding timeout file")
        timeout_file.write_text(original_timeouts)
        assert events == []
        print("PASS missing, invalid, unbounded and misordered timeouts refuse before rendering or Compose work")

        overlay = directory / "docker-compose.override.yml"
        overlay.write_text("services:\n  backend-demo:\n    environment:\n      UNRELATED_FIXTURE_SETTING: shadowed\n")
        raw_model = json.loads(run_process(("docker", "compose", "config", "--format", "json"), cwd=directory,
                                           capture_output=True, check=True).stdout)
        assert set(raw_model["services"]) == {"backend-demo", "frontend-demo", "redis-demo"}
        assert raw_model["services"]["backend-demo"]["image"] == backend_ref
        assert raw_model["services"]["backend-demo"]["environment"]["UNRELATED_FIXTURE_SETTING"] == "shadowed"
        refuses(apply, "alternate tenant Compose file")
        overlay.unlink()
        with patch.dict(os.environ, {"COMPOSE_FILE": "docker-compose.yml"}):
            refuses(apply, "Compose selection override")
        assert events == []
        print("PASS same-service and same-image override files and COMPOSE_FILE selection refuse before rendering")

        with (patch.dict(os.environ, {"TENANT_PARTNER_RUNTIME_URL": production_url}),
              contextlib.redirect_stdout(io.StringIO())):
            refuses(apply, "effective Demo branding settings differ from the requested staging settings")
        assert events == ["render"]
        reset_files()
        print("PASS inherited production URL cannot override the verified effective staging branding model")

        controls["effective_drift"] = True
        with contextlib.redirect_stdout(io.StringIO()):
            refuses(apply, "outside the allowed branding keys")
        assert events == ["render"]
        controls["effective_drift"] = False
        reset_files()
        controls["tamper_backup"] = True
        with contextlib.redirect_stdout(io.StringIO()):
            refuses(apply, "backup differs from its pre-render file")
        assert events == ["render"] and len(list(directory.glob("*.bak.runtime-branding-*"))) == 2
        controls["tamper_backup"] = False
        reset_files()
        print("PASS unrelated effective model drift or a single bad backup refuses before recreate")

        controls["image"] = other_image
        refuses(apply, "differs from the running image")
        assert events == []
        controls["image"] = image
        controls["render"] = False
        refuses(apply, "render failed before the backend recreate")
        assert events == ["render"]
        events.clear()
        controls["render"] = True
        print("PASS moving-image drift rejects before rendering and renderer refusal precedes Compose")

        output = io.StringIO()
        with contextlib.redirect_stdout(output):
            apply()
        assert events == ["render", "recreate backend"]
        assert runtime == {command.BACKEND: new_container, command.FRONTEND: frontend}
        receipts = sorted(directory.glob("*.bak.runtime-branding-*"))
        assert len(receipts) == 2
        assert receipts[0].read_text() == initial_env and receipts[1].read_text() == initial_compose
        assert receipts[0].name.removeprefix(".env") in output.getvalue() and image in output.getvalue()
        assert f"TENANT_PARTNER_RUNTIME_URL={runtime_url}" in (directory / ".env").read_text()
        successful_model = json.loads(run_process(("docker", "compose", "config", "--format", "json"), cwd=directory,
                                                   capture_output=True, check=True).stdout)
        effective_branding = successful_model["services"][command.BACKEND]["environment"]
        assert effective_branding["Partner__RuntimeUrl"] == runtime_url
        assert effective_branding["Partner__TenantSlug"] == "demo"
        assert effective_branding["Partner__Name"] == "old"
        events.clear()
        print("PASS rendering and healthy backend-only recreation share both leases and preserve frontend identity")

        previous_config = (directory / ".env").read_bytes()
        controls["timeouts"] = {"renderer_seconds": 20, "compose_wait_seconds": 90, "compose_process_seconds": 110}
        timeout_file.write_text(json.dumps(controls["timeouts"]))
        set_staging("next-branding.fixture.invalid")
        runtime_url = "https://next-branding.fixture.invalid/api/public/tenant-branding"
        controls["recreate_failure"] = "exit"
        with contextlib.redirect_stdout(io.StringIO()):
            refuses(apply, "previous configuration and same-image backend were restored")
        assert (directory / ".env").read_bytes() == previous_config
        assert events == ["render", "recreate backend", "recreate backend"]
        events.clear()
        print("PASS configured timeouts are retained on verified recovery after confirmed Compose failure")

        controls["recreate_failure"] = "selection"
        with contextlib.redirect_stdout(io.StringIO()):
            refuses(apply, "alternate tenant Compose file")
        assert events == ["render", "recreate backend"]
        assert runtime_url in (directory / ".env").read_text()
        (directory / "docker-compose.override.yml").unlink()
        events.clear()
        print("PASS Compose selection drift after failed up refuses recovery without restoring or retrying")

        runtime[command.BACKEND] = old_container
        controls["disturb_frontend"] = True
        with contextlib.redirect_stdout(io.StringIO()):
            refuses(apply, "backend or original frontend")
        assert events == ["render", "recreate backend"]
        print("PASS a sibling identity change is reported after recreation")
        events.clear()
        runtime[command.FRONTEND] = frontend
        controls.update(disturb_frontend=False, recreate_failure="timeout")
        set_staging("timed-branding.fixture.invalid")
        runtime_url = "https://timed-branding.fixture.invalid/api/public/tenant-branding"
        with contextlib.redirect_stdout(io.StringIO()):
            refuses(apply, "Compose did not confirm termination")
        assert events == ["render", "recreate backend"]
        assert runtime_url in (directory / ".env").read_text()
        print("PASS uncertain Compose timeout preserves the rendered files and does not redo")


with tempfile.TemporaryDirectory() as name:
    check(Path(name).resolve())
PY
