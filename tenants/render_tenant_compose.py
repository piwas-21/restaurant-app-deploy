#!/usr/bin/env python3
"""Render managed tenant Compose and allow guarded logging refreshes on staging."""

import argparse
from contextlib import contextmanager
import copy
import fcntl
import hashlib
import json
import os
from pathlib import Path
import re
import stat
import subprocess
import sys
import tempfile
from textwrap import indent

import yaml


DEPLOY_DIR = Path(__file__).resolve().parents[1]
TENANTS_DIR = Path("/opt/rumi/tenants")
DEPLOY_LOCK = Path("/tmp/rumi-deploy.lock")
TEMPLATE = "tenants/templates/docker-compose.tenant.yml.tpl"
COMPOSE = "docker-compose.yml"
BACKUP_DIR = ".compose-only-logging-backup"
KEBAB_SLUG = "kebabdilhan"
COMPOSE_ONLY_TENANTS = {"demo": "Demo", "pidegrill-preview": "Pide & Grill Preview", KEBAB_SLUG: "Kebab Dilhan"}
APP_ROLES = ("backend", "frontend")
KEBAB_ENV_OMISSIONS = ("TenantFeatures__EnforceSauceMinimum", "TenantFeatures__OptionSetMaterializationEnabled")
KEBAB_WORKSPACE_KEY = "TenantFeatures__ServerWorkspaceV2"
# Docker Official Image Redis index and the exact selected Linux/amd64 manifest reviewed for this migration.
KEBAB_REDIS_INDEX = "sha256:858f009f9709ce576febc734aa78b8f6d624b82571f9ddb6bda4377c833b3499"
KEBAB_REDIS_MANIFEST = "sha256:ca0acbb137c1dc3339c8b147a58fd6f42775d4599327b50e7b116c23de501af2"
KEBAB_REDIS_INSPECT = "[{{json .Image}},{{json .Config.Image}},{{json .ImageManifestDescriptor}}]"
OTHER_COMPOSE_FILES = ("compose.yml", "compose.yaml", "docker-compose.yaml", "compose.override.yml",
                       "compose.override.yaml", "docker-compose.override.yml", "docker-compose.override.yaml")
ENV_OVERRIDES = ("COMPOSE_FILE", "COMPOSE_ENV_FILES", "COMPOSE_DISABLE_ENV_FILE", "COMPOSE_PROFILES")


class PlanRefused(Exception):
    pass


class UniqueComposeLoader(yaml.SafeLoader):
    def construct_mapping(self, node, deep=False):
        mapping = super().construct_mapping(node, deep=deep)
        if len(node.value) != len(mapping):
            raise PlanRefused("The Kebab Compose file contains a duplicate key.")
        return mapping


def canonical_render(deploy_dir, slug):
    if not re.fullmatch(r"[a-z0-9][a-z0-9-]{1,30}", slug):
        raise PlanRefused("The tenant slug is invalid.")
    return (deploy_dir / TEMPLATE).read_bytes().replace(b"__SLUG__", slug.encode("ascii"))


def occupied(path):
    return path.exists() or path.is_symlink()


def regular_file(path):
    if path.is_symlink() or not path.is_file():
        raise PlanRefused("An expected tenant file is missing or indirect.")
    return path


def docker(directory, *args, data=None):
    return subprocess.run(("docker", *args), cwd=directory, input=data, capture_output=True,
                          check=True, timeout=30).stdout


def require_staging_scope(deploy_dir, directory):
    slug = directory.name
    roles = re.findall(r"^BOX_ROLE=([^\r\n]*)$", (deploy_dir / ".env").read_text(), re.MULTILINE)
    tenant = yaml.safe_load((deploy_dir / "tenants/registry.yml").read_bytes())["tenants"][slug]
    scope = {"box": "staging", "managed": "scripts", "status": "active", "compose_project": f"tenant-{slug}"}
    if roles != ["staging"] or any(tenant.get(key) != value for key, value in scope.items()):
        raise PlanRefused("Expected an active scripts-managed staging tenant.")
    if directory.resolve(strict=True) != directory:
        raise PlanRefused("Expected the canonical tenant directory.")
    regular_file(directory / ".provisioned")
    regular_file(directory / ".env")
    if any(occupied(directory / name) for name in OTHER_COMPOSE_FILES):
        raise PlanRefused("An alternate tenant Compose file is present.")
    environment = docker(directory, "compose", "config", "--environment").decode()
    if any(key in os.environ or re.search(rf"^{key}=", environment, re.MULTILINE) for key in ENV_OVERRIDES):
        raise PlanRefused("A Compose selection override is present.")


def verify_logging_only(previous, canonical, slug):
    allowed = copy.deepcopy(previous)
    for role in APP_ROLES:
        service = f"{role}-{slug}"
        policy = canonical["services"][service]["logging"]
        options = policy["options"]
        if (policy.get("driver") != "json-file" or set(options) != {"max-size", "max-file"}
                or not re.fullmatch(r"[1-9]\d*[kmg]", options["max-size"], re.ASCII)
                or not re.fullmatch(r"[1-9]\d*", options["max-file"], re.ASCII)):
            raise PlanRefused("The canonical template logging policy is invalid.")
        prior_policy = allowed["services"][service].get("logging")
        if prior_policy is not None and prior_policy != policy:
            raise PlanRefused("The previous file has an independent logging policy.")
        allowed["services"][service]["logging"] = policy
    if allowed != canonical or allowed == previous:
        raise PlanRefused("The only permitted change is adding the canonical app logging limits.")


def kebab_logging_candidate(previous, template):
    if any(isinstance(token, (yaml.AliasToken, yaml.AnchorToken)) for token in yaml.scan(previous)):
        raise PlanRefused("The Kebab Compose file contains YAML aliases or anchors.")
    installed = yaml.load(previous, Loader=UniqueComposeLoader)
    expected = yaml.load(template, Loader=UniqueComposeLoader)
    backend = f"backend-{KEBAB_SLUG}"
    environment = expected["services"][backend]["environment"]
    for key in KEBAB_ENV_OMISSIONS:
        del environment[key]
    environment[KEBAB_WORKSPACE_KEY] = installed["services"][backend]["environment"][KEBAB_WORKSPACE_KEY]

    candidate = previous
    for role in APP_ROLES:
        service = f"{role}-{KEBAB_SLUG}"
        logging = {"logging": expected["services"][service].pop("logging")}
        header = f"\n  {service}:\n".encode("ascii")
        if candidate.count(header) != 1:
            raise PlanRefused("The Kebab Compose service header is not in the reviewed form.")
        block = indent(yaml.safe_dump(logging, sort_keys=False), "    ").encode()
        candidate = candidate.replace(header, header + block, 1)
    if installed != expected:
        raise PlanRefused("The Kebab Compose file differs from the reviewed predecessor.")
    return candidate


def service_names(slug):
    return tuple(f"{role}-{slug}" for role in (*APP_ROLES, "redis"))


def resolved_compose(directory, contents=None):
    args = ("compose", "--project-directory", str(directory))
    if contents is not None:
        args += ("-f", "-")
    model = json.loads(docker(directory, *args, "config", "--format", "json", data=contents))
    slug = directory.name
    if model.get("name") != f"tenant-{slug}" or set(model.get("services", {})) != set(service_names(slug)):
        raise PlanRefused("The effective Compose project is outside the tenant scope.")
    return model


def verify_kebab_redis(directory, container, reference):
    image_id, original_reference, manifest = json.loads(
        docker(directory, "inspect", "--format", KEBAB_REDIS_INSPECT, container))
    if not isinstance(image_id, str) or not re.fullmatch(r"sha256:[a-f0-9]{64}", image_id):
        raise PlanRefused("The running Kebab Redis local image ID is invalid.")
    # Inspect the running image by its local ID. The image descriptor exposes the registry index.
    index = json.loads(docker(directory, "image", "inspect", "--format", "{{json .Descriptor}}", image_id))
    if (not isinstance(index, dict) or index.get("digest") != KEBAB_REDIS_INDEX
            or index.get("mediaType") != "application/vnd.oci.image.index.v1+json"
            or original_reference != reference or not isinstance(manifest, dict)
            or manifest.get("digest") != KEBAB_REDIS_MANIFEST
            or manifest.get("platform") != {"os": "linux", "architecture": "amd64"}):
        raise PlanRefused("The running Kebab Redis index, selected manifest or reference is unverified.")
    return container, image_id, index["digest"], manifest["digest"]


def running_images(directory, model):
    identities = {}
    for service in service_names(directory.name):
        container = docker(directory, "compose", "ps", "--status", "running", "-q", service).decode().strip()
        if not re.fullmatch(r"[a-f0-9]{64}", container):
            raise PlanRefused("The tenant services must each have one running container.")
        reference = model["services"][service]["image"]
        if not re.fullmatch(r"[A-Za-z0-9][A-Za-z0-9./:_@-]+", reference):
            raise PlanRefused("A tenant image reference is invalid.")
        if service == f"redis-{KEBAB_SLUG}":
            identities[service] = verify_kebab_redis(directory, container, reference)
            continue
        image = docker(directory, "inspect", "--format", "{{.Image}}", container).decode().strip()
        local = docker(directory, "image", "inspect", "--format", "{{.Id}}", reference).decode().strip()
        if not re.fullmatch(r"sha256:[a-f0-9]{64}", image) or image != local:
            raise PlanRefused("A configured tenant image does not match the running image.")
        identities[service] = (container, image)
    return identities


def digest_bytes(data):
    return hashlib.sha256(data).hexdigest()


def file_identity(path):
    info = path.stat()
    return info.st_dev, info.st_ino, stat.S_IMODE(info.st_mode), info.st_uid, info.st_gid


def backup_file(directory):
    folder = directory / BACKUP_DIR
    if folder.is_symlink() or not folder.is_dir() or stat.S_IMODE(folder.stat().st_mode) != 0o700:
        raise PlanRefused("The tenant Compose backup directory is not protected.")
    if folder.stat().st_uid != os.geteuid():
        raise PlanRefused("The tenant Compose backup directory belongs to another user.")
    return folder / COMPOSE


def verify_kebab_workspace(model, canonical):
    service = f"backend-{KEBAB_SLUG}"
    actual = model["services"][service]["environment"][KEBAB_WORKSPACE_KEY]
    expected = canonical["services"][service]["environment"][KEBAB_WORKSPACE_KEY]
    if actual != expected:
        raise PlanRefused("The historical Kebab workspace setting no longer resolves to the managed value.")


def sample(deploy_dir, directory, rollback):
    require_staging_scope(deploy_dir, directory)
    slug = directory.name
    path = regular_file(directory / COMPOSE)
    installed = path.read_bytes()
    identity = file_identity(path)
    canonical = canonical_render(deploy_dir, slug)
    previous = installed
    if rollback:
        backup = regular_file(backup_file(directory))
        if file_identity(backup)[2:] != identity[2:]:
            raise PlanRefused("The tenant Compose backup metadata differs from the installed file.")
        previous = backup.read_bytes()
    candidate = kebab_logging_candidate(previous, canonical) if slug == KEBAB_SLUG else canonical
    if rollback and installed != candidate:
        raise PlanRefused("The installed tenant file no longer matches the approved logging render.")
    verify_logging_only(yaml.safe_load(previous), yaml.safe_load(candidate), slug)
    old_model, new_model = (resolved_compose(directory, contents) for contents in (previous, candidate))
    verify_logging_only(old_model, new_model, slug)
    if slug == KEBAB_SLUG:
        verify_kebab_workspace(old_model, resolved_compose(directory, canonical))
    active = new_model if rollback else old_model
    if resolved_compose(directory) != active:
        raise PlanRefused("Default Compose discovery does not match the expected tenant file.")
    identities = running_images(directory, active)
    evidence = (rollback, digest_bytes(previous), digest_bytes(candidate), identity, active, identities)
    if slug == KEBAB_SLUG:
        evidence += (digest_bytes(canonical),)
    digest = digest_bytes(json.dumps(evidence, sort_keys=True).encode())
    return digest, installed, identity, previous if rollback else candidate, old_model if rollback else new_model


def stage_file(path, content, identity=None):
    with path.open("xb") as output:
        output.write(content)
        if identity is not None:
            mode, uid, gid = identity[2:]
            os.fchown(output.fileno(), uid, gid)
            os.fchmod(output.fileno(), mode)
        output.flush()
        os.fsync(output.fileno())


def write_canonical_compose(deploy_dir, slug, path):
    content = canonical_render(deploy_dir, slug)
    # Normal provisioning has always followed existing symlinks. Stage next to
    # the resolved destination so atomic publication keeps that path behavior.
    destination = path.resolve()
    identity = file_identity(regular_file(destination)) if occupied(destination) else None
    if identity is not None and not os.access(destination, os.W_OK):
        raise PlanRefused("The existing Compose file is not writable.")
    with tempfile.TemporaryDirectory(prefix=".provision-compose.", dir=destination.parent) as work:
        replacement = Path(work) / COMPOSE
        stage_file(replacement, content, identity)
        if path.resolve() != destination:
            raise PlanRefused("The Compose destination moved while rendering.")
        if identity is None:
            os.link(replacement, destination)
        elif file_identity(regular_file(destination)) == identity:
            os.replace(replacement, destination)
        else:
            raise PlanRefused("The existing Compose file changed while rendering.")


def preserve_previous(directory, previous, installed, identity):
    folder = directory / BACKUP_DIR
    if not occupied(folder):
        folder.mkdir(mode=0o700)
    backup = backup_file(directory)
    if not occupied(backup):
        os.link(previous, backup)
    if regular_file(backup).read_bytes() != installed or file_identity(backup)[2:] != identity[2:]:
        raise PlanRefused("The existing tenant Compose backup is different.")


def publish(directory, installed, identity, candidate, expected_model, rollback):
    path = regular_file(directory / COMPOSE)
    with tempfile.TemporaryDirectory(prefix=".compose-only.", dir=directory) as work:
        previous, replacement = Path(work) / "previous", Path(work) / "replacement"
        stage_file(previous, installed, identity)
        stage_file(replacement, candidate, identity)
        if not rollback:
            preserve_previous(directory, previous, installed, identity)
        if file_identity(path) != identity or path.read_bytes() != installed:
            raise PlanRefused("The tenant Compose file changed before publication.")
        replacement_identity = file_identity(replacement)
        os.replace(replacement, path)
        try:
            if resolved_compose(directory) != expected_model:
                raise PlanRefused("Default Compose discovery did not select the regenerated file.")
        except (PlanRefused, OSError, ValueError, KeyError, TypeError, subprocess.SubprocessError):
            if not path.is_symlink() and path.is_file() and file_identity(path) == replacement_identity:
                os.replace(previous, path)
            raise


def lock_identity(entry):
    return entry.st_dev, entry.st_ino, entry.st_mode, entry.st_uid, entry.st_gid


@contextmanager
def hold_deploy_lock(path, tenant_uid):
    actor_uid = os.geteuid()
    parent = os.open(path.parent, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW)
    try:
        parent_info = os.fstat(parent)
        # A sticky shared directory protects the entry owned by a trusted writer.
        writable = parent_info.st_mode & (stat.S_IWGRP | stat.S_IWOTH)
        sticky = parent_info.st_mode & stat.S_ISVTX
        if parent_info.st_uid not in (0, actor_uid) or (writable and not sticky):
            raise PlanRefused("The deployment lock directory is not trusted.")
        named = os.stat(path.name, dir_fd=parent, follow_symlinks=False)
        if (not stat.S_ISREG(named.st_mode) or named.st_nlink != 1 or named.st_mode & stat.S_IWOTH
                or named.st_uid not in (0, actor_uid, tenant_uid)):
            raise PlanRefused("The deployment lock must be a trusted regular file with one link.")
        lock = os.open(path.name, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK, dir_fd=parent)
        try:
            def require_current():
                current_parent = os.stat(path.parent, follow_symlinks=False)
                current = os.stat(path.name, dir_fd=parent, follow_symlinks=False)
                opened = os.fstat(lock)
                if (lock_identity(current_parent) != lock_identity(parent_info)
                        or lock_identity(current) != lock_identity(named)
                        or lock_identity(opened) != lock_identity(named)
                        or current.st_nlink != 1 or opened.st_nlink != 1):
                    raise PlanRefused("The deployment lock identity changed.")

            require_current()
            fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
            require_current()
            yield require_current
        finally:
            os.close(lock)
    finally:
        os.close(parent)


@contextmanager
def hold_demo_writer(deploy_dir):
    path = deploy_dir / "tenants"
    writer = os.open(path, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW)
    try:
        try:
            fcntl.flock(writer, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except BlockingIOError as error:
            raise PlanRefused("Could not acquire the Demo writer lock; retry after the current writer finishes.") from error

        def require_current():
            if lock_identity(os.stat(path, follow_symlinks=False)) != lock_identity(os.fstat(writer)):
                raise PlanRefused("The Demo writer lock directory changed.")

        require_current()
        if occupied(deploy_dir / "caddy-tenants" / ".demo-frontend-handover"):
            raise PlanRefused("Resolve the active Demo frontend handover before ordinary Demo writes.")
        yield require_current
    finally:
        os.close(writer)


@contextmanager
def hold_compose_writer(deploy_dir, slug):
    if slug == "demo":
        with hold_demo_writer(deploy_dir) as require_current:
            yield require_current
        return
    if slug not in (KEBAB_SLUG, "pidegrill-preview"):
        yield None
        return
    from managed_writer_lease import WriterLeaseRefused, hold_managed_writer

    try:
        with hold_managed_writer(deploy_dir, slug) as require_current:
            yield require_current
    except WriterLeaseRefused as refused:
        raise PlanRefused(str(refused)) from refused


def regenerate(deploy_dir, directory, lock_path, rollback, digest):
    slug = directory.name
    tenant_name = COMPOSE_ONLY_TENANTS.get(slug)
    if tenant_name is None:
        raise PlanRefused("The Compose-only tenant is not allowlisted.")
    with (hold_deploy_lock(lock_path, directory.stat().st_uid) as require_current,
          hold_compose_writer(deploy_dir, slug) as require_writer):
        snapshot = sample(deploy_dir, directory, rollback)
        if snapshot != sample(deploy_dir, directory, rollback):
            raise PlanRefused("The tenant changed during the Compose-only plan.")
        require_current()
        if require_writer is not None:
            require_writer()
        expected, installed, identity, candidate, expected_model = snapshot
        if digest is None:
            print(f"{tenant_name} Compose {'rollback' if rollback else 'apply'} plan digest {expected}")
        elif digest != expected:
            raise PlanRefused("The tenant Compose plan changed. Generate a new plan.")
        else:
            publish(directory, installed, identity, candidate, expected_model, rollback)
            print(f"{tenant_name} Compose {'rolled back' if rollback else 'regenerated'} for normal application refresh.")


def main():
    parser = argparse.ArgumentParser(description=__doc__, allow_abbrev=False)
    modes = parser.add_subparsers(dest="mode", required=True)
    render = modes.add_parser("render", allow_abbrev=False)
    render.add_argument("slug")
    render.add_argument("--output", type=Path)
    guarded = modes.add_parser("regenerate", allow_abbrev=False)
    guarded.add_argument("slug", choices=COMPOSE_ONLY_TENANTS)
    operation = guarded.add_mutually_exclusive_group(required=True)
    operation.add_argument("--plan", action="store_true")
    operation.add_argument("--apply", metavar="DIGEST")
    operation.add_argument("--plan-rollback", action="store_true")
    operation.add_argument("--rollback", metavar="DIGEST")
    args = parser.parse_args()
    try:
        if args.mode == "render":
            if args.output is None:
                sys.stdout.buffer.write(canonical_render(DEPLOY_DIR, args.slug))
            else:
                write_canonical_compose(DEPLOY_DIR, args.slug, args.output)
        else:
            digest = args.apply if args.apply is not None else args.rollback
            if digest is not None and not re.fullmatch(r"[a-f0-9]{64}", digest):
                raise PlanRefused("Enter the complete SHA-256 plan digest.")
            regenerate(DEPLOY_DIR, TENANTS_DIR / args.slug, DEPLOY_LOCK,
                       args.plan_rollback or args.rollback is not None, digest)
    except PlanRefused as refusal:
        print(str(refusal), file=sys.stderr)
        return 1
    except (OSError, ValueError, KeyError, TypeError, AttributeError, yaml.YAMLError, subprocess.SubprocessError):
        print("Could not verify or render tenant Compose. Check the deploy lock and plan.", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
