#!/usr/bin/env bash
set -euo pipefail

here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
PYTHONDONTWRITEBYTECODE=1 python3 - "$here/.." <<'PY'
import contextlib
import io
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile
from unittest.mock import patch

source = Path(sys.argv[1]).resolve()
sys.path.insert(0, str(source / "tenants"))
import apply_demo_runtime_branding as command
import demo_branding_model as scope

first_id = "a" * 64
second_id = "b" * 64
frontend = "c" * 64
pinned = "sha256:" + "d" * 64
other_image = "sha256:" + "f" * 64
suffix = ".bak.runtime-branding-" + "e" * 32
old_env = b"BRANDING=old\n"
new_env = b"BRANDING=new\n"
old_compose = b"compose version: untouched\n"


def refuse(call, message):
    try:
        call()
    except command.PlanRefused as refusal:
        assert message in str(refusal), refusal
    else:
        raise AssertionError(f"Expected refusal containing {message}")


def exercise(directory, case):
    directory.mkdir()
    demo = directory / "demo"
    demo.mkdir()
    directory = demo
    env = directory / ".env"
    compose = directory / "docker-compose.yml"
    env.write_bytes(old_env)
    env.chmod(0o600)
    compose.write_bytes(old_compose)
    before = command.BrandingState(command.snapshot_branding(directory), {"fixture": "old effective model"})
    backup = directory / (env.name + suffix)
    shutil.copy2(env, backup)
    env.write_bytes(new_env)
    if case == "two files":
        shutil.copy2(compose, directory / (compose.name + suffix))
        compose.write_bytes(b"compose version: changed too\n")
    applied = command.BrandingState(command.snapshot_branding(directory), {"fixture": "new effective model"})
    backups = command.read_verified_backups(directory, before.files, applied.files, suffix)
    if case == "live drift":
        compose.write_bytes(b"compose version: unrelated writer\n")
    if case == "tampered backup":
        backup.write_bytes(b"BRANDING=unexpected\n")
    if case == "indirect backup":
        backup.unlink()
        backup.symlink_to(compose)
    original_backup = backup.read_bytes()
    old_container = second_id if case == "missing backend" else first_id
    attempted = []

    def check_leases():
        assert directory.is_dir()

    def docker(_directory, *args):
        assert _directory == directory
        if args == ("compose", "ps", "--all", "-q", command.BACKEND):
            return b"" if case == "missing backend" and not attempted else old_container.encode()
        raise AssertionError(f"Unexpected Docker argument set: {args}")

    def effective_model(_directory):
        assert _directory == directory
        if case == "effective drift" or (case == "restored model drift" and env.read_bytes() == old_env):
            return {"fixture": "unrelated effective drift"}
        return before.model if env.read_bytes() == old_env else applied.model

    def redo(_directory, timeouts):
        assert _directory == directory and timeouts == verified_timeouts
        assert env.read_bytes() == old_env and compose.read_bytes() == old_compose
        attempted.append("backend redo")
        if case == "redo failed":
            raise subprocess.CalledProcessError(1, "mock compose")

    expected_refusal = {
        "two files": "requires exactly one changed file",
        "live drift": "changed after rendering",
        "tampered backup": "verified renderer backup changed",
        "indirect backup": "could no longer be opened safely",
        "effective drift": "effective Demo Compose model changed",
        "restored model drift": "previous file was restored. Exact backend recovery could not be verified",
        "moving tag": "image or frontend changed after failure",
        "foreign backend": "could not be tied to the original image",
        "redo failed": "previous file was restored. Exact backend recovery could not be verified",
    }

    verified_timeouts = command.load_branding_timeouts(source)

    def restore():
        command.restore_failed_branding(directory.parent, directory, before, applied, suffix, backups, pinned,
                                        frontend, check_leases, verified_timeouts)

    with (patch.object(command, "configured_backend_image", return_value=other_image if case == "moving tag" else pinned),
          patch.object(command, "backend_image", return_value=other_image if case == "foreign backend" else pinned),
          patch.object(command, "running_container", return_value=frontend), patch.object(command, "docker", docker),
          patch.object(command, "backend_identity", return_value=(second_id, pinned)),
          patch.object(command, "recreate_backend", redo), patch.object(scope, "require_staging_scope"),
          patch.object(scope, "resolved_compose", effective_model), contextlib.redirect_stdout(io.StringIO())):
        if case in expected_refusal:
            refuse(restore, expected_refusal[case])
        else:
            restore()
    assert backup.read_bytes() == original_backup
    assert env.stat().st_mode & 0o777 == 0o600
    assert not list(directory.glob(".branding-recovery.*"))
    if case in ("success", "redo failed", "missing backend"):
        assert env.read_bytes() == old_env and compose.read_bytes() == old_compose
        assert attempted == ["backend redo"]
    elif case == "restored model drift":
        assert env.read_bytes() == old_env and not attempted
    else:
        assert env.read_bytes() == new_env and not attempted
        if case == "live drift":
            assert compose.read_bytes() == b"compose version: unrelated writer\n"
        if case == "two files":
            assert compose.read_bytes() == b"compose version: changed too\n"
    print(f"PASS recovery control: {case}")


with tempfile.TemporaryDirectory() as name:
    for number, case in enumerate(("success", "missing backend", "two files", "live drift", "tampered backup",
                                   "indirect backup", "moving tag", "foreign backend", "effective drift",
                                   "restored model drift", "redo failed")):
        exercise(Path(name) / str(number), case)
PY
