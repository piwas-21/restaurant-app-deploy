#!/usr/bin/env python3
"""Staging Demo slot adapter. Call only from the locked handover entry point."""

from decimal import Decimal, InvalidOperation
import fcntl
import hashlib
from html.parser import HTMLParser
from ipaddress import IPv4Address
import json
import os
from pathlib import Path
import re
import shutil
import stat
import subprocess
import sys
import tempfile
import time
from urllib.parse import quote, urlsplit


ROOT = Path("/opt/rumi/tenants/demo")
STATE = Path("caddy-tenants/.demo-frontend-handover")
FRONTEND_REPO = "ghcr.io/piwas-21/restaurant-app-frontend"
PROJECT = "demo-frontend-handover"
SLOT = "frontend-demo-b"
NETWORK = "deploy_rumi"
INGRESS_NETWORK = "sofra_ingress_demo"
INGRESS_ALIAS = "sofra-ingress-demo-backend"
TRUSTED_INGRESS_SETTING = "ForwardedHeaders__TrustedIngressIp"
MENU_PATH = "/fr/menu"
BACKEND_VERSION = "/api/version"
SHA256_PREFIX = "sha256:"
DIGEST = re.compile(SHA256_PREFIX + r"[0-9a-f]{64}")
REVISION = re.compile(r"[0-9a-f]{40}")
CONTAINER_ID = re.compile(r"[0-9a-f]{64}")
DOMAIN = re.compile(r"[a-z0-9]+(?:[.-][a-z0-9]+)+")
TENANT_FEATURE_TIMEOUT = re.compile(r"[1-9]\d{0,5}", re.ASCII)
STATIC = "/app/.next/static/."
PROBES = Path("tenants/demo-frontend-handover-probes.json")
MAX_ASSET_READBACK_SECONDS = 120
SLOT_CPU_LIMIT = 1
SLOT_DEFINITION_FILE = "slot.json"
IDENTITIES_FILE = "identity.json"
CANDIDATE_RECEIPT_FILE = "candidate.json"
ASSET_MANIFEST_FILE = "assets.json"
ARCHIVE_WINDOW_SECONDS = 3600
ARCHIVE_BUCKET_SECONDS = 100
SELECTOR_FILE = STATE / "selected"
CADDYFILE = "/etc/caddy/Caddyfile"
STANDBY_ADDRESS = f"{SLOT}:3000"
DRAIN_TIMEOUT_SECONDS = 60
DRAIN_QUIET_SECONDS = 5


class MenuMetadata(HTMLParser):
    def __init__(self):
        super().__init__()
        self.canonicals = []

    def handle_starttag(self, tag, attrs):
        attributes = dict(attrs)
        if tag == "link" and attributes.get("rel") == "canonical":
            self.canonicals.append(attributes.get("href"))


def verify_demo_bake(host, menu, robots):
    metadata = MenuMetadata()
    metadata.feed(menu)
    require(metadata.canonicals == [f"https://{host}{MENU_PATH}"])
    require(re.search(r"^Disallow:\s*/\s*$", robots, re.MULTILINE))
    require(not re.search(r"^(Allow|Sitemap):", robots, re.MULTILINE))


def require(condition):
    if not condition:
        raise ValueError


def run(*args, cwd=None, timeout=15):
    return subprocess.run(args, cwd=cwd, timeout=timeout, capture_output=True, check=True).stdout


def docker(*args, **kwargs):
    return run("docker", *args, **kwargs)


def read_json(path):
    require(path.is_file() and not path.is_symlink())
    return json.loads(path.read_bytes())


def readback_settings():
    settings = read_json(PROBES)
    require(set(settings) == {"assetReadbackSeconds", "directFrontendBaseUrl"})
    seconds = settings["assetReadbackSeconds"]
    require(type(seconds) is int and 0 < seconds <= MAX_ASSET_READBACK_SECONDS)
    direct = settings["directFrontendBaseUrl"]
    address = urlsplit(direct)
    require(address.scheme == "http" and address.hostname == "127.0.0.1" and address.port
            and address.netloc == f"{address.hostname}:{address.port}"
            and not (address.path or address.query or address.fragment))
    return seconds, direct


def save(path, payload):
    with tempfile.NamedTemporaryFile(mode="w", encoding="utf-8", dir=path.parent) as file:
        json.dump(payload, file, sort_keys=True)
        file.flush()
        os.fsync(file.fileno())
        os.link(file.name, path)


def trusted_directory(path):
    info = path.lstat()
    require(stat.S_ISDIR(info.st_mode) and info.st_uid in (0, os.geteuid()) and not info.st_mode & 0o022)


def sync_directory(path):
    descriptor = os.open(path, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW)
    try:
        os.fsync(descriptor)
    finally:
        os.close(descriptor)


def inspect_image(ref):
    image, = json.loads(docker("image", "inspect", ref))
    require(DIGEST.fullmatch(image["Id"]))
    config = image["Config"]
    revision = config["Labels"]["org.opencontainers.image.revision"]
    require(REVISION.fullmatch(revision))
    health = (config.get("Healthcheck") or {}).get("Test") or []
    return {"image": image["Id"], "revision": revision, "repoDigests": sorted(image.get("RepoDigests") or []),
            "healthcheck": bool(health and health[0] in ("CMD", "CMD-SHELL"))}


def inspect_container(container_id):
    require(CONTAINER_ID.fullmatch(container_id))
    container, = json.loads(docker("inspect", container_id))
    require(container["Id"] == container_id)
    return container


def caddy_command(*args):
    return docker("compose", "-f", "docker-compose.prod.yml", "exec", "-T", "caddy", *args)


def caddy_admin(path):
    return json.loads(caddy_command("wget", "-qO-", f"http://127.0.0.1:2019{path}"))


def verify_loaded_route():
    expected = json.loads(caddy_command("caddy", "adapt", "--config", CADDYFILE, "--adapter", "caddyfile"))
    require(expected == caddy_admin("/config/"))


def verify_incumbent_routes(host, identities):
    request(host, BACKEND_VERSION, identities["backend"]["revision"])
    _, payload = fetch(host, "/api/frontend/version")
    versions = json.loads(payload)
    require(revision_matches(identities["frontend"]["revision"], versions["frontend"]["commit"]))
    require(revision_matches(identities["backend"]["revision"], versions["backend"]["commit"]))


def print_verified_incumbent(host):
    identities = demo_identities()
    verify_incumbent_routes(host, identities)
    require(demo_identities() == identities)
    print(hashlib.sha256(json.dumps(identities, sort_keys=True).encode()).hexdigest())


def select_slot(role):
    trusted_directory(STATE)
    checked_slots(role)
    verify_loaded_route()
    if SELECTOR_FILE.exists() or SELECTOR_FILE.is_symlink():
        require(SELECTOR_FILE.is_file() and not SELECTOR_FILE.is_symlink())
        require(SELECTOR_FILE.read_bytes() == b"candidate\n")
        if role == "prior":
            SELECTOR_FILE.unlink()
    elif role == "candidate":
        with tempfile.NamedTemporaryFile(dir=STATE) as staged:
            staged.write(b"candidate\n")
            staged.flush()
            os.fsync(staged.fileno())
            os.link(staged.name, SELECTOR_FILE)
    sync_directory(STATE)


def require_standby_idle(legacy=False):
    require(not SELECTOR_FILE.exists() and not SELECTOR_FILE.is_symlink())
    if not slot_compose("ps", "--status", "running", "-q", SLOT).strip():
        return
    verify_loaded_route()
    checked_slots("candidate")
    deadline = time.monotonic() + DRAIN_TIMEOUT_SECONDS
    quiet_since = None
    while time.monotonic() < deadline:
        entries = [item for item in caddy_admin("/reverse_proxy/upstreams") if item["address"] == STANDBY_ADDRESS]
        require(len(entries) == 1 or legacy and not entries)
        pending = entries[0]["num_requests"] if entries else 0
        require(type(pending) is int and pending >= 0)
        if pending:
            quiet_since = None
        elif quiet_since is None:
            quiet_since = time.monotonic()
        elif time.monotonic() - quiet_since >= DRAIN_QUIET_SECONDS:
            return
        time.sleep(1)
    raise ValueError("Standby drain was not observed")


def demo_compose(*args):
    return docker("compose", *args, cwd=ROOT)


def slot_compose(*args):
    return docker("compose", "--project-name", PROJECT, "-f", str(STATE / SLOT_DEFINITION_FILE), *args)


def single_container(compose, service):
    return compose("ps", "--status", "running", "-q", service).decode().strip()


def running_identity(container_id, project, service, *, ingress=False):
    container = inspect_container(container_id)
    labels = container["Config"]["Labels"]
    networks = container["NetworkSettings"]["Networks"]
    require(container["State"]["Running"] and labels.get("com.docker.compose.project") == project)
    expected_networks = {NETWORK, INGRESS_NETWORK} if ingress else {NETWORK}
    require(labels.get("com.docker.compose.service") == service and set(networks) == expected_networks)
    require(service in (networks[NETWORK].get("Aliases") or []))
    image = inspect_image(container["Image"])
    return {"id": container_id, "image": image["image"], "revision": image["revision"],
            "started": container["State"]["StartedAt"]}


def demo_identities(*, ingress=False):
    return {
        role: running_identity(single_container(demo_compose, f"{role}-demo"), "tenant-demo", f"{role}-demo",
                               ingress=ingress and role == "backend")
        for role in ("frontend", "backend")
    }


def require_peer_only_selection():
    overlay = Path.cwd() / "tenants/ingress-canary-demo/backend-peer.yml"
    expected = f"COMPOSE_FILE=docker-compose.yml:{overlay}"
    environment = demo_compose("config", "--environment").decode().splitlines()
    require([entry for entry in environment if entry.startswith("COMPOSE_FILE=")] == [expected])
    model = json.loads(demo_compose("config", "--format", "json", "backend-demo"))
    service = model["services"]["backend-demo"]
    require(model["name"] == "tenant-demo" and not service.get("ports"))
    require(set(service["networks"]) == {"rumi", "demo_ingress"})
    require(INGRESS_ALIAS in service["networks"]["demo_ingress"]["aliases"])
    network = model["networks"]["demo_ingress"]
    require(network["name"] == INGRESS_NETWORK and network["external"] is True)
    require(TRUSTED_INGRESS_SETTING not in service["environment"])


def ingress_peer_attachment(backend_id, caddy_ip):
    edge_id = docker("compose", "-f", "docker-compose.prod.yml", "ps", "--status", "running", "-q", "caddy")
    edge = inspect_container(edge_id.decode().strip())
    backend = inspect_container(backend_id)
    network, = json.loads(docker("network", "inspect", INGRESS_NETWORK))
    require(network["Name"] == INGRESS_NETWORK and network["Driver"] == "bridge"
            and network["Internal"] is True and network["EnableIPv6"] is False)
    require(set(network["Containers"]) == {edge["Id"], backend_id})
    edge_networks = edge["NetworkSettings"]["Networks"]
    backend_networks = backend["NetworkSettings"]["Networks"]
    require(edge["State"]["Running"] and set(edge_networks) == {NETWORK, INGRESS_NETWORK})
    edge_peer, backend_peer = edge_networks[INGRESS_NETWORK], backend_networks[INGRESS_NETWORK]
    require(edge_peer["NetworkID"] == backend_peer["NetworkID"] == network["Id"])
    require(IPv4Address(edge_peer["IPAddress"]) == IPv4Address(caddy_ip))
    require(INGRESS_ALIAS in backend_peer["Aliases"] and not backend["HostConfig"]["PortBindings"])
    require(not any(entry.partition("=")[0] == TRUSTED_INGRESS_SETTING for entry in backend["Config"]["Env"]))
    return edge["Id"], network["Id"], edge_peer["IPAddress"], backend_peer["IPAddress"]


def require_ingress_peer_route(caddy_ip, backend_ip):
    # Resolve in the edge's namespace. A second tenant on the same backend
    # revision can return the same version response from the shared bridge.
    address = str(IPv4Address(backend_ip))
    source = str(IPv4Address(caddy_ip))
    require(address != source)
    hosts = caddy_command("getent", "ahosts", INGRESS_ALIAS).decode().splitlines()
    require({line.split()[0] for line in hosts if line.split()} == {address})
    route = caddy_command("ip", "-4", "route", "get", address).decode().split()
    sources = [value for key, value in zip(route, route[1:]) if key == "src"]
    require(route[:1] == [address] and "via" not in route and sources == [source])


def print_verified_ingress_peer(host, caddy_ip):
    require(not STATE.exists() and not STATE.is_symlink())
    require_peer_only_selection()
    identities = demo_identities(ingress=True)
    attachment = ingress_peer_attachment(identities["backend"]["id"], caddy_ip)
    _, _, edge_address, backend_address = attachment
    require_ingress_peer_route(edge_address, backend_address)
    verify_loaded_route()
    peer_version = json.loads(caddy_command("wget", "-T", "5", "-qO-",
                                            f"http://{INGRESS_ALIAS}:8080{BACKEND_VERSION}"))
    require(revision_matches(identities["backend"]["revision"], peer_version["commit"]))
    verify_incumbent_routes(host, identities)
    _, health = fetch(host, "/api/health")
    _, menu = fetch(host, MENU_PATH)
    _, robots = fetch(host, "/robots.txt")
    require(json.loads(health)["status"] == "healthy")
    verify_demo_bake(host, menu.decode(), robots.decode())
    require(demo_identities(ingress=True) == identities)
    require(ingress_peer_attachment(identities["backend"]["id"], caddy_ip) == attachment)
    require_ingress_peer_route(edge_address, backend_address)
    print(hashlib.sha256(json.dumps([identities, attachment], sort_keys=True).encode()).hexdigest())


def slot_definition(pinned):
    model = json.loads(demo_compose("config", "--format", "json"), parse_float=Decimal)
    require(model["name"] == "tenant-demo")
    service = model["services"]["frontend-demo"]
    allowed = {"image", "pull_policy", "depends_on", "environment", "restart", "logging", "mem_limit",
               "cpus", "networks", "command", "entrypoint"}
    require(set(service) <= allowed and set(service["networks"]) == {"rumi"})
    require(service.get("command") is None and service.get("entrypoint") is None)
    require(not service["networks"]["rumi"] and set(service.get("depends_on", {})) == {"backend-demo"})
    require(service["image"].startswith(FRONTEND_REPO + ":"))
    require(set(service.get("environment", {})) == {"TENANT_FEATURES_REQUEST_TIMEOUT_MS"})
    require(TENANT_FEATURE_TIMEOUT.fullmatch(str(service["environment"]["TENANT_FEATURES_REQUEST_TIMEOUT_MS"])))
    options = service["logging"]
    require(options == {"driver": "json-file", "options": {"max-file": "3", "max-size": "10m"}})
    require(service["restart"] == "unless-stopped" and int(service["mem_limit"]) == 512 * 1024 * 1024)
    try:
        cpu_limit = Decimal(str(service["cpus"]))
    except InvalidOperation:
        raise ValueError from None
    require(cpu_limit.is_finite() and cpu_limit == SLOT_CPU_LIMIT and set(model["networks"]) == {"rumi"})
    network = dict(model["networks"]["rumi"])
    require(network.pop("ipam", {}) == {})
    require(network == {"name": NETWORK, "external": True})
    slot = {key: value for key, value in service.items() if key not in {"depends_on", "command", "entrypoint"}}
    slot.update(image=pinned, pull_policy="never", cpus=SLOT_CPU_LIMIT)
    return {"services": {SLOT: slot}, "networks": {"rumi": network}}


def verify_edge_mount():
    edge = docker("compose", "-f", "docker-compose.prod.yml", "ps", "--status", "running", "-q", "caddy")
    mounts = inspect_container(edge.decode().strip())["Mounts"]
    require(any(mount["Type"] == "bind" and mount["Destination"] == "/srv/tenants"
                and mount["Source"] == str(ROOT.parent) and mount["RW"] is False for mount in mounts))


def verify_slot_alias(candidate_id=None):
    network, = json.loads(docker("network", "inspect", NETWORK))
    require(network["Name"] == NETWORK and network["Driver"] == "bridge")
    members = tuple((network.get("Containers") or {}).keys())
    require(all(CONTAINER_ID.fullmatch(container_id) for container_id in members))
    attached = json.loads(docker("inspect", *members)) if members else []
    owners = {item["Id"] for item in attached
              if SLOT in (item["NetworkSettings"]["Networks"][NETWORK].get("Aliases") or [])}
    require(owners == ({candidate_id} if candidate_id else set()))


def preflight(digest, revision, host):
    require(DIGEST.fullmatch(digest) and REVISION.fullmatch(revision) and DOMAIN.fullmatch(host))
    readback_settings()
    trusted_directory(ROOT)
    require(ROOT.resolve() == ROOT)
    verify_edge_mount()
    verify_slot_alias()
    prior = demo_identities()
    pinned = f"{FRONTEND_REPO}@{digest}"
    candidate = inspect_image(pinned)
    require(pinned in candidate["repoDigests"] and candidate["revision"] == revision)
    require(candidate["healthcheck"])
    require(candidate["image"] != prior["frontend"]["image"])
    require(candidate["revision"][:7] != prior["frontend"]["revision"][:7])
    old_image = inspect_image(prior["frontend"]["image"])
    previous, = [item.split("@", 1)[1] for item in old_image["repoDigests"] if item.startswith(FRONTEND_REPO + "@")]
    require(DIGEST.fullmatch(previous) and previous != digest)
    require(not docker("ps", "-aq", "--filter", f"label=com.docker.compose.project={PROJECT}").strip())
    have = ROOT / "frontend-assets"
    if have.exists() or have.is_symlink():
        trusted_directory(have)
        archive = have / previous.removeprefix(SHA256_PREFIX)
        require(not archive.exists() and not archive.is_symlink())
        unavailable = (have / "selector", archive.with_suffix(".retired"))
        require(not any(path.exists() or path.is_symlink() for path in unavailable))
    identities = {"prior": prior, "candidate": candidate, "host": host,
                  "previousDigest": previous, "candidateDigest": digest}
    return identities, slot_definition(pinned)


def arm_candidate(digest, revision, host):
    identities, definition = preflight(digest, revision, host)
    route = STATE.parent / "demo.caddy"
    require(route.is_file() and not route.is_symlink())
    with tempfile.TemporaryDirectory(prefix=".demo-frontend-unarmed-", dir=STATE.parent) as scratch:
        staged = Path(scratch)
        save(staged / IDENTITIES_FILE, identities)
        save(staged / SLOT_DEFINITION_FILE, definition)
        prior = staged / "prior.caddy"
        shutil.copy2(route, prior)
        with prior.open("rb") as file:
            os.fsync(file.fileno())
        sync_directory(staged)
        require(not STATE.exists() and not STATE.is_symlink())
        # Publish one complete rollback record before any attempt to start a slot.
        staged.rename(STATE)
        sync_directory(STATE.parent)


def prepare_candidate():
    trusted_directory(STATE)
    identities = read_json(STATE / IDENTITIES_FILE)
    digest, host = identities["candidateDigest"], identities["host"]
    current, definition = preflight(digest, identities["candidate"]["revision"], host)
    require(identities == current and read_json(STATE / SLOT_DEFINITION_FILE) == definition)
    slot_compose("up", "-d", "--no-deps", "--pull", "never", SLOT)
    active = checked_slots("candidate")
    save(STATE / CANDIDATE_RECEIPT_FILE, active)
    direct_ready("candidate")
    request(host, BACKEND_VERSION, identities["prior"]["backend"]["revision"])
    publish_assets(identities["previousDigest"], digest, host, identities["prior"]["frontend"]["id"], active["id"])


def raise_walk_error(error):
    raise error


def publish_assets(previous, candidate, host, old_id, candidate_id):
    have = ROOT / "frontend-assets"
    have.mkdir(mode=0o755, exist_ok=True)
    trusted_directory(have)
    sync_directory(ROOT)
    archive = have / previous.removeprefix(SHA256_PREFIX)
    require(not archive.exists() and not archive.is_symlink())
    for subdir, container in (("prior-static", old_id), ("candidate-static", candidate_id)):
        target = STATE / subdir
        target.mkdir(mode=0o700)
        docker("cp", f"{container}:{STATIC}", str(target), timeout=45)
    expires = (int(time.time()) + ARCHIVE_WINDOW_SECONDS) // ARCHIVE_BUCKET_SECONDS * ARCHIVE_BUCKET_SECONDS
    bundle = Path(run(sys.executable, "-I", "-B", "prepare-frontend-handover-assets.py",
                      "--previous-static", str(STATE / "prior-static"), "--candidate-static", str(STATE / "candidate-static"),
                      "--output-parent", str(STATE), "--slug", "demo", "--host", host, "--slot", "b",
                      "--previous-digest", previous, "--candidate-digest", candidate,
                      "--archive-parent", "/srv/tenants", "--expires", str(expires),
                      timeout=45).decode().strip())
    require(bundle.parent.resolve() == STATE.resolve())
    (bundle / "files").mkdir(exist_ok=True)
    (bundle / "route.caddy.fragment").unlink()
    (bundle / "manifest.json").rename(STATE / ASSET_MANIFEST_FILE)
    with (STATE / ASSET_MANIFEST_FILE).open("rb") as manifest:
        os.fsync(manifest.fileno())
    sync_directory(STATE)
    (bundle / "files").rename(archive)
    for folder, _, _ in os.walk(archive, topdown=False, onerror=raise_walk_error):
        sync_directory(Path(folder))
    sync_directory(have)
    bundle.rmdir()
    with tempfile.TemporaryDirectory(prefix=".selector-", dir=have) as scratch:
        staged = Path(scratch) / "selector"
        staged.mkdir()
        for bucket in range(int(time.time()) // ARCHIVE_BUCKET_SECONDS, expires // ARCHIVE_BUCKET_SECONDS):
            (staged / f"b-{bucket}").symlink_to(f"../{archive.name}")
        require(any(staged.iterdir()))
        sync_directory(staged)
        staged.rename(have / "selector")
    sync_directory(have)
    for subdir in ("prior-static", "candidate-static"):
        shutil.rmtree(STATE / subdir)


def checked_slots(role):
    state = read_json(STATE / IDENTITIES_FILE)
    require(demo_identities() == state["prior"])
    if role == "prior":
        return state["prior"]["frontend"]
    active = running_identity(single_container(slot_compose, SLOT), PROJECT, SLOT)
    require(all(active[key] == state["candidate"][key] for key in ("image", "revision")))
    receipt = STATE / CANDIDATE_RECEIPT_FILE
    if receipt.exists() or receipt.is_symlink():
        require(active == read_json(receipt))
    verify_slot_alias(active["id"])
    return active


def direct_ready(role):
    active = checked_slots(role)
    state = read_json(STATE / IDENTITIES_FILE)
    backend = state["prior"]["backend"]["revision"]
    _, base_url = readback_settings()
    probe = """
      const read = async (path, type) => {
        const reply = await fetch(new URL(path, process.argv[3]), {
          headers: { Host: process.argv[1] }, redirect: 'error'
        });
        if (!reply.ok) throw Error();
        return reply[type]();
      };
      Promise.all([read('/api/health', 'json'), read('/api/frontend/version', 'json'),
                   read(process.argv[2], 'text'), read('/robots.txt', 'text')])
        .then(rows => console.log(JSON.stringify(rows)), () => process.exit(1));
    """
    for attempt in range(10):
        try:
            results = docker("exec", active["id"], "node", "-e", probe, state["host"], MENU_PATH, base_url, timeout=7)
            health, versions, menu, robots = json.loads(results)
            require(health["status"] == "healthy")
            require(revision_matches(active["revision"], versions["frontend"]["commit"]))
            require(revision_matches(backend, versions["backend"].get("commit")))
            verify_demo_bake(state["host"], menu, robots)
            return
        except (KeyError, TypeError, ValueError, subprocess.CalledProcessError, subprocess.TimeoutExpired):
            if attempt == 9:
                raise
            time.sleep(1)


def curl(host, path):
    require(DOMAIN.fullmatch(host))
    return run("curl", "--silent", "--show-error", "--fail", "--noproxy", "*", "--proto", "=https",
               "--resolve", f"{host}:443:127.0.0.1", "--max-time", "5", "--max-filesize", str(32 * 1024**2),
               "--include", f"https://{host}{path}", timeout=7)


def fetch(host, path):
    head, sep, body = curl(host, path).partition(b"\r\n\r\n")
    require(sep and re.match(br"^HTTP/[0-9.]+ 200(?: |\r|$)", head))
    return head.lower(), body


def revision_matches(expected, actual):
    return actual in (expected, expected[:7])


def request(host, path, revision):
    _, body = fetch(host, path)
    require(revision_matches(revision, json.loads(body)["commit"]))


def edge_ready(role):
    state = read_json(STATE / IDENTITIES_FILE)
    active = checked_slots(role)
    host = state["host"]
    backend = state["prior"]["backend"]["revision"]
    _, body = fetch(host, "/api/frontend/version")
    version = json.loads(body)
    require(revision_matches(active["revision"], version["frontend"]["commit"]))
    require(revision_matches(backend, version["backend"].get("commit")))
    request(host, BACKEND_VERSION, backend)
    _, menu = fetch(host, MENU_PATH)
    _, robots = fetch(host, "/robots.txt")
    verify_demo_bake(host, menu.decode(), robots.decode())
    if role == "candidate":
        manifest = read_json(STATE / ASSET_MANIFEST_FILE)
        require(manifest["expiresAtUnix"] > time.time())
        readback_seconds, _ = readback_settings()
        deadline = time.monotonic() + readback_seconds
        for entry in manifest["files"]:
            require(time.monotonic() < deadline)
            head, contents = fetch(host, quote(entry["path"], safe="/"))
            require(len(contents) == entry["bytes"] and hashlib.sha256(contents).hexdigest() == entry["sha256"])
            policies = [row.partition(b":")[2].strip() for row in head.splitlines() if row.startswith(b"cache-control:")]
            require(policies == [b"private, no-store"])


def remove_candidate(mode="selector"):
    require(mode in ("selector", "legacy"))
    checked_slots("prior")
    require_standby_idle(legacy=mode == "legacy")
    candidate = slot_compose("ps", "-a", "-q", SLOT).decode().strip()
    if candidate:
        details = inspect_container(candidate)
        state = read_json(STATE / IDENTITIES_FILE)
        labels = details["Config"]["Labels"]
        require(details["Image"] == state["candidate"]["image"] and labels["com.docker.compose.project"] == PROJECT)
        require(labels["com.docker.compose.service"] == SLOT)
        receipt = STATE / CANDIDATE_RECEIPT_FILE
        if receipt.exists() or receipt.is_symlink():
            require(candidate == read_json(receipt)["id"])
        docker("rm", "-f", candidate)
    remove_archive()


def verify_archive_files(directory, expected, partial):
    require(directory.resolve() == directory)
    trusted_directory(directory)
    files = set()
    for path in directory.rglob("*"):
        require(not path.is_symlink())
        if path.is_file():
            relative = path.relative_to(directory).as_posix()
            entry = expected[relative]
            require(path.stat().st_size == entry["bytes"])
            require(hashlib.sha256(path.read_bytes()).hexdigest() == entry["sha256"])
            files.add(relative)
        else:
            require(path.is_dir())
    require(files == expected.keys() or partial)


def remove_archive():
    state = read_json(STATE / IDENTITIES_FILE)
    previous = state["previousDigest"]
    require(DIGEST.fullmatch(previous))
    archive = ROOT / "frontend-assets" / previous.removeprefix(SHA256_PREFIX)
    selector = archive.parent / "selector"
    retired = archive.with_suffix(".retired")
    if not any(path.exists() or path.is_symlink() for path in (archive, selector, retired)):
        return
    manifest = read_json(STATE / ASSET_MANIFEST_FILE)
    require(manifest["previousDigest"] == previous)
    expected = {entry["path"].lstrip("/"): entry for entry in manifest["files"]}
    if retired.exists() or retired.is_symlink():
        # A detached archive can be partially collected after an interrupted rollback.
        require(not any(path.exists() or path.is_symlink() for path in (archive, selector)))
        verify_archive_files(retired, expected, partial=True)
    else:
        verify_archive_files(archive, expected, partial=False)
        if selector.exists() or selector.is_symlink():
            trusted_directory(selector)
            entries = list(selector.iterdir())
            require(all(re.fullmatch(r"b-\d+", entry.name, re.ASCII) and entry.is_symlink()
                        and os.readlink(entry) == f"../{archive.name}" for entry in entries))
            shutil.rmtree(selector)
            sync_directory(archive.parent)
        archive.rename(retired)
        sync_directory(archive.parent)
    shutil.rmtree(retired)
    sync_directory(archive.parent)


def finish_handover():
    trusted_directory(STATE)
    checked_slots("prior")
    require(not SELECTOR_FILE.exists() and not SELECTOR_FILE.is_symlink())
    require(not slot_compose("ps", "-a", "-q", SLOT).strip())
    finished = Path(tempfile.mkdtemp(prefix=".demo-frontend-finished-", dir=STATE.parent))
    STATE.rename(finished / "state")
    sync_directory(finished)
    sync_directory(STATE.parent)
    shutil.rmtree(finished)
    sync_directory(STATE.parent)


def require_staging_locks():
    require(Path.cwd() == Path("/opt/rumi/deploy"))
    env = Path(".env")
    require(env.is_file() and not env.is_symlink())
    require(re.findall(r"^BOX_ROLE=([^\r\n]*)$", env.read_text(), re.MULTILINE) == ["staging"])
    lock = Path("/tmp/rumi-deploy.lock")
    parent = lock.parent.stat()
    require(parent.st_uid in (0, os.geteuid()) and (not parent.st_mode & 0o022 or parent.st_mode & stat.S_ISVTX))
    for descriptor, path, check_type in ((8, lock, stat.S_ISREG), (7, Path("tenants"), stat.S_ISDIR),
                                         (9, Path("caddy-tenants"), stat.S_ISDIR)):
        opened, named = os.fstat(descriptor), path.lstat()
        require(check_type(opened.st_mode) and check_type(named.st_mode) and os.path.samestat(opened, named))
        require(opened.st_uid in (0, os.geteuid()) and not opened.st_mode & 0o002)
        if descriptor == 8:
            require(opened.st_nlink == 1)
        fcntl.flock(descriptor, fcntl.LOCK_EX | fcntl.LOCK_NB)


def main(args):
    require_staging_locks()
    command, *values = args
    {"preflight": preflight, "arm": arm_candidate, "prepare": prepare_candidate, "direct": direct_ready,
     "edge": edge_ready, "remove": remove_candidate, "select": select_slot,
     "loaded": verify_loaded_route, "incumbent": print_verified_incumbent, "ingress-peer": print_verified_ingress_peer,
     "finish": finish_handover}[command](*values)


if __name__ == "__main__":
    try:
        main(sys.argv[1:])
    except (OSError, KeyError, TypeError, ValueError, subprocess.SubprocessError):
        print("ERROR: Demo frontend handover adapter could not verify the requested step.", file=sys.stderr)
        sys.exit(1)
