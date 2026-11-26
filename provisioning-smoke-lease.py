#!/usr/bin/env python3
"""Own one disposable smoke run on the staging box."""

import fcntl
import fnmatch
import hashlib
import json
import os
from pathlib import Path
import re
import secrets
import stat
import subprocess
import sys
from tempfile import NamedTemporaryFile

import yaml

SLUG = "smoke"
PROJECT = "tenant-smoke"
DB = "tenant_smoke"
ROLE = DB
CI_DB_PREFIX = "rumi_ci_smoke_"
TENANTS = Path("/opt/rumi/tenants")
LEASE_DIRECTORY = ".provisioning-smoke"
COMPOSE = ("docker", "compose", "-f", "docker-compose.prod.yml", "exec", "-T")
IPV4_LOOPBACK = "127.0.0.1"
CADDY_ROUTES_PATH = "/config/apps/http/servers"
POSTGRES_OID = re.compile(r"[1-9]\d*", re.ASCII)
WORKFLOW_ATTEMPT = re.compile(r"[1-9]\d*-[1-9]\d*", re.ASCII)

DATABASE_INVENTORY = """
WITH fixture_db AS (SELECT oid, datdba FROM pg_database WHERE datname = :'database'),
     fixture_role AS (SELECT * FROM pg_roles WHERE rolname = :'role')
SELECT json_build_object(
  'cluster', (pg_control_system()).system_identifier::text,
  'database', (SELECT oid::text FROM fixture_db),
  'owner', (SELECT datdba::text FROM fixture_db),
  'role', (SELECT oid::text FROM fixture_role),
  'foreign_role_use', EXISTS (
    SELECT 1 FROM fixture_role WHERE rolsuper OR rolcreatedb OR rolcreaterole OR rolreplication OR rolbypassrls
    UNION ALL
    SELECT 1 FROM pg_auth_members m JOIN fixture_role r ON r.oid IN (m.roleid, m.member, m.grantor)
    UNION ALL
    SELECT 1 FROM pg_shdepend s JOIN fixture_role r ON s.refobjid = r.oid
    WHERE s.refclassid = 'pg_authid'::regclass
      AND NOT EXISTS (
        SELECT 1 FROM fixture_db d WHERE s.dbid = d.oid
          OR (s.dbid = 0 AND s.classid = 'pg_database'::regclass AND s.objid = d.oid)
      )
  )
);
"""

DROP_OWNED_DATABASE = """
BEGIN;
ALTER DATABASE :"database" RENAME TO :"quarantine";
SELECT 1 / (EXISTS (SELECT FROM pg_database WHERE datname = :'quarantine'
    AND oid = :'database_oid'::oid AND datdba = :'role_oid'::oid))::int;
COMMIT;
DROP DATABASE :"quarantine";
"""

DROP_OWNED_ROLE = """
BEGIN;
ALTER ROLE :"role" RENAME TO :"quarantine";
SELECT 1 / (EXISTS (SELECT FROM pg_roles WHERE rolname = :'quarantine'
    AND oid = :'role_oid'::oid))::int;
DROP ROLE :"quarantine";
COMMIT;
"""


class Refusal(Exception):
    """An operator-safe custody failure."""


def digest(value):
    return hashlib.sha256(value).hexdigest()


def admin_port(address):
    if not isinstance(address, str):
        raise Refusal("Caddy admin configuration must name a loopback TCP listener.")
    match = re.fullmatch(r"(?:localhost|127\.0\.0\.1):([1-9]\d{0,4})", address, re.ASCII)
    if match is None or int(match[1]) > 65535:
        raise Refusal("Caddy admin configuration must name a loopback TCP listener.")
    return match[1]


def verify_child_registry(raw, provisioning, private=TENANTS / LEASE_DIRECTORY):
    """Prove shell lifecycle code is using the controller's locked registry snapshot."""
    try:
        with (private / "lock").open("rb") as lock:
            try:
                fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
            except BlockingIOError:
                pass
            else:
                raise Refusal("Smoke controller does not hold the lease lock.")
        lease = json.loads((private / "lease.json").read_text())
        if (lease["run"] != os.environ["SMOKE_LEASE_RUN"]
                or lease["registry"] != os.environ["SMOKE_REGISTRY_SHA"]
                or lease["registry"] != digest(raw)
                or not re.fullmatch(CI_DB_PREFIX + r"[a-f0-9]{24}", lease["database"])
                or (lease["state"] is None) != provisioning):
            raise Refusal("Smoke registry or lease identity changed before the operation.")
        return lease
    except (Refusal, OSError, ValueError, TypeError, KeyError):
        raise SystemExit("ERROR: no matching locked smoke lease for this registry and operation.") from None


def inspect_path(path, kind):
    try:
        identity = path.lstat()
    except FileNotFoundError:
        return None
    if not kind(identity.st_mode):
        raise Refusal("A smoke path is not the expected file or directory type.")
    return [identity.st_dev, identity.st_ino]


def active_host_routes(routes, host):
    if isinstance(routes, list):
        return [item for node in routes for item in active_host_routes(node, host)]
    if not isinstance(routes, dict):
        return []
    found = []
    for matcher in routes.get("match", []):
        if any(fnmatch.fnmatchcase(host, pattern.lower()) for pattern in matcher.get("host", [])):
            found.append(digest(json.dumps(routes, sort_keys=True).encode()))
            break
    for value in routes.values():
        found.extend(active_host_routes(value, host))
    return found


class SmokeBox:
    def __init__(self, deploy, tenants, domain):
        self.deploy = deploy
        self.domain = domain
        self.tenant = tenants / SLUG
        self.route = deploy / "caddy-tenants" / f"{SLUG}.caddy"
        self.private = tenants / LEASE_DIRECTORY
        self.lease = self.private / "lease.json"

    def registry_digest(self):
        raw = (self.deploy / "tenants" / "registry.yml").read_bytes()
        tenants = yaml.safe_load(raw)["tenants"]
        expected = {
            "domain": self.domain, "domain_mode": "subdomain", "db": DB, "db_role": ROLE,
            "compose_project": PROJECT, "box": "staging", "managed": "scripts", "status": "retired",
            "frontend_tag": PROJECT, "backend_tag": "staging", "modules": ["core"],
            "template": "classic", "currency": "EUR", "languages": ["en"],
        }
        smoke = tenants.get(SLUG, {})
        if any(smoke.get(key) != value for key, value in expected.items()) or smoke.get("domain_aliases"):
            raise Refusal("The on-box registry does not describe the exact retired smoke fixture.")
        for slug, row in tenants.items():
            if slug == SLUG:
                continue
            if any(str(row.get(key, "")).lower() == expected[key] for key in ("db", "db_role", "compose_project", "domain")):
                raise Refusal("Another registry entry claims smoke resources.")
            if self.domain in [str(alias).lower() for alias in row.get("domain_aliases") or []]:
                raise Refusal("Another registry entry claims the smoke hostname.")
        return digest(raw)

    def command(self, label, *args, stdin=None, env=None):
        result = subprocess.run(
            args, cwd=self.deploy, input=stdin, env=env, text=True, capture_output=True, check=False, timeout=30,
        )
        if result.returncode != 0:
            raise Refusal(f"Cannot verify {label} on the staging box.")
        return result.stdout

    def postgres(self, label, sql, *, password=None, **variables):
        settings = {}
        for line in (self.deploy / ".env").read_text().splitlines():
            key, sep, value = line.partition("=")
            if sep and key in ("BOX_ROLE", "POSTGRES_USER"):
                if key in settings:
                    raise Refusal("The box has ambiguous PostgreSQL settings.")
                settings[key] = value
        username = settings.get("POSTGRES_USER", "")
        if settings.get("BOX_ROLE") != "staging" or not re.fullmatch(r"[a-zA-Z_]\w*", username, re.ASCII):
            raise Refusal("Staging PostgreSQL identity cannot be verified.")
        options = [part for key, value in variables.items() for part in ("-v", f"{key}={value}")]
        exec_env = ("--env", "SMOKE_DB_PASSWORD") if password is not None else ()
        child_env = {**os.environ, "SMOKE_DB_PASSWORD": password} if password is not None else None
        return self.command(
            label, *COMPOSE, *exec_env, "postgres", "psql", "-X", "-qAt", "-U", username,
            "-d", "postgres", "-v", "ON_ERROR_STOP=1", *options, stdin=sql, env=child_env,
        ).strip()

    def database_state(self, name=DB):
        state = json.loads(self.postgres("PostgreSQL custody", DATABASE_INVENTORY, database=name, role=name))
        if not re.fullmatch(r"\d+", state["cluster"], re.ASCII) or state["foreign_role_use"] is not False:
            raise Refusal("The PostgreSQL role has unexpected privileges or ownership.")
        if state["database"] is not None and (state["role"] is None or state["owner"] != state["role"]):
            raise Refusal("The smoke database is not owned by its expected role.")
        return state

    @staticmethod
    def require_created_database(lease, state):
        if state["cluster"] != lease["cluster"] or any(
            state[field] != lease["created"][field] for field in ("database", "role")
        ):
            raise Refusal("PostgreSQL resource identities do not match the recorded creates.")

    def child_lease(self, *, provisioning):
        raw = (self.deploy / "tenants" / "registry.yml").read_bytes()
        return verify_child_registry(raw, provisioning, self.private)

    def create_database(self, password):
        if not re.fullmatch(r"[a-zA-Z0-9]{32}", password):
            raise Refusal("The smoke database password has an invalid generated format.")
        lease = self.child_lease(provisioning=True)
        database = lease["database"]
        self.require_created_database(lease, self.database_state(database))
        role_oid = self.postgres("exclusive smoke role creation", r"""
\getenv role_password SMOKE_DB_PASSWORD
BEGIN;
CREATE ROLE :"role" LOGIN PASSWORD :'role_password';
SELECT oid::text FROM pg_roles WHERE rolname = :'role';
COMMIT;
""", role=database, password=password)
        if not POSTGRES_OID.fullmatch(role_oid):
            raise Refusal("PostgreSQL did not identify the role just created.")
        lease["created"]["role"] = role_oid
        self.save(lease)
        result = self.postgres("exclusive smoke database creation", """
CREATE DATABASE :"database" OWNER :"role";
SELECT oid::text || ':' || datdba::text FROM pg_database WHERE datname = :'database';
""", database=database, role=database)
        database_oid, sep, owner_oid = result.partition(":")
        if not POSTGRES_OID.fullmatch(database_oid) or not sep or owner_oid != role_oid:
            raise Refusal("PostgreSQL did not identify the database just created under its new role.")
        lease["created"]["database"] = database_oid
        self.save(lease)
        print("Recorded exclusively created PostgreSQL identities.")
        return 0

    def drop_database(self):
        lease = self.child_lease(provisioning=False)
        database = lease["database"]
        state = self.database_state(database)
        self.require_created_database(lease, state)
        quarantine = CI_DB_PREFIX + secrets.token_hex(12)
        lease["quarantine"] = quarantine
        self.save(lease)
        # RENAME and OID verification share a transaction. DROP DATABASE must
        # run outside it, using the new private name only after a verified move.
        if state["database"]:
            self.postgres("removal of the verified smoke database", DROP_OWNED_DATABASE,
                          database=database, quarantine=quarantine,
                          database_oid=state["database"], role_oid=state["role"])
        if state["role"]:
            self.postgres("removal of the verified smoke role", DROP_OWNED_ROLE,
                          role=database, quarantine=quarantine, role_oid=state["role"])
        empty = self.database_state(quarantine)
        if empty["cluster"] != lease["cluster"] or empty["database"] or empty["role"]:
            raise Refusal("The smoke quarantine could not be verified empty.")
        return 0

    def caddy_servers(self):
        compose = yaml.safe_load((self.deploy / "docker-compose.prod.yml").read_text())
        published = compose["services"]["caddy"]["environment"].get("CADDY_ADMIN")
        port = admin_port(published)
        running = self.command(
            "the Caddy admin listener", *COMPOSE, "caddy", "sh", "-c", 'printf %s "${CADDY_ADMIN-}"',
        )
        # Earlier staging containers leave Caddy's default implicit. The stated
        # Compose value is that same default and does not require a recreate.
        if running and admin_port(running) != port:
            raise Refusal("Caddy's running admin listener differs from the deployment configuration.")
        host = running or published
        request = f"GET {CADDY_ROUTES_PATH} HTTP/1.0\r\nHost: {host}\r\nConnection: close\r\n\r\n"
        # A raw connection to container loopback cannot use a proxy or follow redirects.
        response = self.command(
            "the active Caddy routes", *COMPOSE, "caddy", "busybox", "nc", "-w", "10", IPV4_LOOPBACK, port,
            stdin=request,
        )
        headers, separator, body = response.partition("\n\n")
        status = headers.split("\n", 1)[0]
        if not separator or not re.fullmatch(r"HTTP/1\.[01] 200(?: .*)?", status):
            raise Refusal("Caddy did not return an HTTP success response for its active routes.")
        servers = json.loads(body)
        if not isinstance(servers, dict) or not servers:
            raise Refusal("Caddy did not return its active HTTP servers.")
        return servers

    def smoke_containers(self):
        containers = []
        services = set()
        expected_services = {f"{service}-{SLUG}" for service in ("backend", "frontend", "redis")}
        for row in self.command(
            "Docker containers", "docker", "ps", "-a", "--no-trunc", "--format",
            '{{.ID}}\t{{.Names}}\t{{.Label "com.docker.compose.project"}}\t{{.Label "com.docker.compose.service"}}',
        ).splitlines():
            identity, name, project, service = row.split("\t")
            if project == PROJECT or name.startswith((PROJECT + "-", PROJECT + "_")):
                if project != PROJECT or service not in expected_services or service in services:
                    raise Refusal("An unexpected or duplicate container claims the smoke project.")
                services.add(service)
                containers.append(identity)
        return containers

    def snapshot(self, database=DB):
        tenant = inspect_path(self.tenant, stat.S_ISDIR)
        compose = inspect_path(self.tenant / "docker-compose.yml", stat.S_ISREG)
        env = inspect_path(self.tenant / ".env", stat.S_ISREG)
        route = inspect_path(self.route, stat.S_ISREG)
        if not self.route.parent.is_dir():
            raise Refusal("The staging route directory is missing.")
        for path in self.route.parent.glob("*.caddy"):
            if path != self.route and self.domain in path.read_text().lower():
                raise Refusal("Another Caddy site file claims the smoke hostname.")
        active_routes = sorted(active_host_routes(self.caddy_servers(), self.domain))
        if active_routes and not route:
            raise Refusal("Caddy has an active smoke route without its expected site file.")
        containers = self.smoke_containers()
        volumes = set(self.command(
            "Docker volume labels", "docker", "volume", "ls", "--filter",
            f"label=com.docker.compose.project={PROJECT}", "--format", "{{.Name}}",
        ).splitlines())
        names = self.command("Docker volume names", "docker", "volume", "ls", "--format", "{{.Name}}").splitlines()
        prefixed = {name for name in names if name.startswith(PROJECT + "_")}
        expected = {PROJECT + "_backend_keys", PROJECT + "_redisdata"}
        if volumes != prefixed or not volumes <= expected:
            raise Refusal("Unexpected Docker volumes claim the smoke project.")
        volume_ids = {
            name: self.command("a smoke volume identity", "docker", "volume", "inspect", "--format", "{{.CreatedAt}}", name).strip()
            for name in sorted(volumes)
        }
        if any(not created for created in volume_ids.values()):
            raise Refusal("Docker did not provide a smoke volume creation identity.")
        return {
            "database": self.database_state(database), "tenant": tenant, "containers": sorted(containers), "volumes": volume_ids,
            "route": [*route, digest(self.route.read_bytes())] if route else None,
            "active_routes": active_routes,
            "compose": [*compose, digest((self.tenant / "docker-compose.yml").read_bytes())] if compose else None,
            "env": [*env, digest((self.tenant / ".env").read_bytes())] if env else None,
        }

    @staticmethod
    def require_empty(state):
        if any(state[key] for key in ("tenant", "compose", "env", "route", "active_routes", "containers", "volumes")):
            raise Refusal("Smoke has an existing directory, route, container or volume.")
        if state["database"]["database"] is not None or state["database"]["role"] is not None:
            raise Refusal("Smoke has an existing database or role.")

    def save(self, lease):
        with NamedTemporaryFile(mode="w", dir=self.private, delete=False) as handle:
            path = Path(handle.name)
            json.dump(lease, handle)
            handle.flush()
            os.fsync(handle.fileno())
        try:
            path.replace(self.lease)
        finally:
            path.unlink(missing_ok=True)

    def operate(self, run, registry, operation, *args):
        log = self.private / f"{run}-{operation}.log"
        with log.open("x") as output:
            result = subprocess.run(
                args, cwd=self.deploy, env={
                    **os.environ, "SMOKE_REGISTRY_SHA": registry, "SMOKE_LEASE_RUN": run,
                },
                stdout=output, stderr=subprocess.STDOUT, check=False,
            )
        if result.returncode != 0:
            print(f"Smoke {operation} failed. Private on-box log: {log}", file=sys.stderr)
        return result.returncode

    def provision(self, run):
        if inspect_path(self.lease, stat.S_ISREG):
            raise Refusal("A smoke lease already exists. Review it on the staging box.")
        registry = self.registry_digest()
        initial = self.snapshot()
        self.require_empty(initial)
        database = CI_DB_PREFIX + secrets.token_hex(12)
        database_state = self.database_state(database)
        if database_state != initial["database"]:
            raise Refusal("The per-run PostgreSQL identity is not empty in the verified cluster.")
        self.tenant.mkdir()
        tenant_identity = inspect_path(self.tenant, stat.S_ISDIR)
        self.save({
            "run": run, "registry": registry, "database": database, "cluster": database_state["cluster"],
            "created": {"database": None, "role": None}, "state": None,
        })
        result = self.operate(run, registry, "provision", "./provision-tenant.sh", SLUG, "--smoke-lease")
        if self.registry_digest() != registry:
            raise Refusal("The registry changed during smoke provisioning. The lease was retained.")
        lease = json.loads(self.lease.read_text())
        state = self.snapshot(database)
        self.require_created_database(lease, state["database"])
        if state["tenant"] != tenant_identity:
            raise Refusal("The smoke directory identity changed during provisioning.")
        lease["state"] = state
        self.save(lease)
        return result

    def teardown(self, run):
        if inspect_path(self.lease, stat.S_ISREG) is None:
            print("No resources leased by this smoke attempt.")
            return 0
        lease = json.loads(self.lease.read_text())
        if lease["run"] != run or lease["state"] is None:
            raise Refusal("This run does not own a complete smoke lease.")
        registry = self.registry_digest()
        if registry != lease["registry"] or self.snapshot(lease["database"]) != lease["state"]:
            raise Refusal("Smoke registry or resource custody changed. The lease was retained.")
        result = self.operate(
            run, registry, "teardown",
            "./deprovision-tenant.sh", SLUG, "--drop-db", "--purge", "--no-archive", "--smoke-lease",
        )
        if result != 0:
            return result
        self.require_empty(self.snapshot(lease["database"]))
        self.lease.unlink()
        print("Smoke teardown verified all resources absent.")
        return 0

    def execute(self, operation, run):
        self.private.mkdir(mode=0o700, exist_ok=True)
        parent = self.private.lstat()
        if not stat.S_ISDIR(parent.st_mode) or parent.st_mode & 0o077 or parent.st_uid != os.geteuid():
            raise Refusal("The staging smoke lease directory is not private.")
        fd = os.open(self.private / "lock", os.O_WRONLY | os.O_CREAT | os.O_NOFOLLOW, 0o600)
        with os.fdopen(fd, "w") as lock:
            fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
            return self.provision(run) if operation == "provision" else self.teardown(run)


if __name__ == "__main__":
    try:
        operation, run, domain = sys.argv[1:]
        if operation not in {"provision", "teardown", "create-db", "drop-db"} or not WORKFLOW_ATTEMPT.fullmatch(run):
            raise Refusal("Invalid smoke operation or workflow attempt.")
        if not re.fullmatch(r"smoke(?:\.[a-z0-9][a-z0-9-]*){2,}", domain):
            raise Refusal("Invalid smoke hostname.")
        box = SmokeBox(Path(__file__).resolve().parent, TENANTS, domain)
        if operation in {"create-db", "drop-db"}:
            if run != os.environ.get("SMOKE_LEASE_RUN"):
                raise Refusal("The PostgreSQL operation does not identify this lease.")
            sys.exit(box.create_database(os.environ.pop("SMOKE_DB_PASSWORD", "")) if operation == "create-db"
                     else box.drop_database())
        sys.exit(box.execute(operation, run))
    except Refusal as failure:
        sys.exit(f"Smoke custody refused: {failure}")
    except (OSError, ValueError, TypeError, KeyError, subprocess.SubprocessError, yaml.YAMLError) as failure:
        sys.exit(f"Smoke custody probe failed ({type(failure).__name__}). Check the staging box.")
