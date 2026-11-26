"""Run the smoke lease against a disposable filesystem and fake service inventories."""

import importlib.util
import json
import os
from pathlib import Path
import secrets
from subprocess import CompletedProcess
from tempfile import TemporaryDirectory
import unittest
from unittest.mock import Mock, patch

import yaml

script = Path(__file__).resolve().parents[1] / "provisioning-smoke-lease.py"
spec = importlib.util.spec_from_file_location("smoke_lease", script)
fixture = importlib.util.module_from_spec(spec)
spec.loader.exec_module(fixture)


class SmokeLeaseTests(unittest.TestCase):
    def setUp(self):
        scratch = TemporaryDirectory()
        self.addCleanup(scratch.cleanup)
        root = Path(scratch.name)
        deploy = root / "deploy"
        tenants = root / "tenants"
        (deploy / "tenants").mkdir(parents=True)
        (deploy / "caddy-tenants").mkdir()
        tenants.mkdir()
        (deploy / ".env").write_text("BOX_ROLE=staging\nPOSTGRES_USER=postgres\n")
        self.domain = "smoke." + "example.invalid"
        self.box = fixture.SmokeBox(deploy, tenants, self.domain)
        self.registry = deploy / "tenants" / "registry.yml"
        self.compose = deploy / "docker-compose.prod.yml"
        self.write_caddy_listener("localhost:2019")
        self.row = {
            "box": "staging", "managed": "scripts", "status": "retired",
            "domain": self.domain, "domain_mode": "subdomain", "db": "tenant_smoke", "db_role": "tenant_smoke",
            "compose_project": "tenant-smoke", "frontend_tag": "tenant-smoke", "backend_tag": "staging",
            "modules": ["core"], "template": "classic", "currency": "EUR", "languages": ["en"],
        }
        self.write_registry()
        self.inventory = {
            "the Caddy admin listener": "",
            "the active Caddy routes": '{"server":{"routes":[]}}',
            "Docker containers": "", "Docker volume labels": "", "Docker volume names": "",
            "a smoke volume identity": "created-at",
        }
        self.database = {
            "cluster": "123", "database": None, "owner": None, "role": None, "foreign_role_use": False,
        }
        self.box.command = Mock(side_effect=self.observe)
        self.box.operate = Mock(side_effect=self.mutate)

    def write_registry(self, **others):
        self.registry.write_text(yaml.safe_dump({"tenants": {"smoke": self.row, **others}}))

    def write_caddy_listener(self, address):
        self.compose.write_text(yaml.safe_dump({"services": {"caddy": {"environment": {"CADDY_ADMIN": address}}}}))

    def observe(self, name, *args, **kwargs):
        if name == "PostgreSQL custody":
            database = args[args.index("ON_ERROR_STOP=1") + 2].split("=", 1)[1]
            self.assertRegex(database, r"^(?:tenant_smoke|rumi_ci_smoke_[a-f0-9]{24})$")
            self.assertIn(f"role={database}", args)
            self.assertIn("pg_shdepend", kwargs["stdin"])
            return json.dumps(self.database)
        result = self.inventory[name]
        if isinstance(result, Exception):
            raise result
        if name == "the active Caddy routes" and not result.startswith("HTTP/"):
            return "HTTP/1.0 200 OK\nContent-Type: application/json\n\n" + result
        return result

    def mutate(self, run, registry, operation, *args):
        self.assertEqual(run, "5-1")
        self.assertEqual(registry, self.box.registry_digest())
        self.assertIn("--smoke-lease", args)
        if operation == "provision":
            self.assertTrue(self.box.tenant.is_dir())
            (self.box.tenant / "docker-compose.yml").write_text("name: tenant-smoke\n")
            self.box.route.write_text("# synthetic route\n")
            self.inventory["the active Caddy routes"] = json.dumps(
                {"server": {"routes": [{"match": [{"host": [self.domain]}]}]}}
            )
            self.inventory["Docker containers"] = "id\ttenant-smoke-frontend-smoke-1\ttenant-smoke\tfrontend-smoke\n"
            for key in ("Docker volume labels", "Docker volume names"):
                self.inventory[key] = "tenant-smoke_redisdata\n"
            self.database.update(database="456", owner="789", role="789")
            lease = json.loads(self.box.lease.read_text())
            lease["created"] = {"database": "456", "role": "789"}
            self.box.save(lease)
        else:
            self.box.route.unlink()
            (self.box.tenant / "docker-compose.yml").unlink()
            self.box.tenant.rmdir()
            self.inventory.update({
                "the active Caddy routes": '{"server":{"routes":[]}}',
                "Docker containers": "", "Docker volume labels": "", "Docker volume names": "",
            })
            self.database.update(database=None, owner=None, role=None)
        return 0

    def assert_preflight_refuses(self):
        with self.assertRaises(fixture.Refusal):
            self.box.execute("provision", "5-1")
        self.assertFalse(self.box.lease.exists())
        self.assertEqual(self.box.execute("teardown", "5-1"), 0)
        self.box.operate.assert_not_called()

    def test_empty_preflight_provisions_and_only_its_own_lease_can_destroy(self):
        self.assertEqual(self.box.execute("provision", "5-1"), 0)
        self.assertTrue(self.box.lease.exists())
        with self.assertRaisesRegex(fixture.Refusal, "already exists"):
            self.box.execute("provision", "5-2")
        with self.assertRaisesRegex(fixture.Refusal, "does not own"):
            self.box.execute("teardown", "5-2")
        self.assertEqual(self.box.operate.call_count, 1)
        self.assertEqual(self.box.execute("teardown", "5-1"), 0)
        self.assertFalse(self.box.lease.exists())
        self.assertEqual(self.box.operate.call_count, 2)

    def test_different_fixture_mapping_is_refused(self):
        self.row["db"] = "tenant_other"
        self.write_registry()
        self.assert_preflight_refuses()

    def test_other_registry_alias_and_database_mapping_are_refused(self):
        for other in ({"domain_aliases": [self.domain]}, {"db_role": self.row["db_role"]}):
            with self.subTest(other=other):
                self.write_registry(other=other)
                self.assert_preflight_refuses()

    def test_orphan_database_and_role_are_refused(self):
        for given in ({"database": "456", "owner": "777"}, {"database": None, "owner": None, "role": "789"}):
            with self.subTest(given=given):
                self.database.update(given)
                self.assert_preflight_refuses()

    def test_container_volume_route_and_directory_are_refused(self):
        probes = (
            ("Docker containers", "id\ttenant-smoke-frontend-smoke-1\ttenant-smoke\tfrontend-smoke\n"),
            ("Docker volume names", "tenant-smoke_redisdata\n"),
            ("the active Caddy routes", json.dumps({"s": {"routes": [{"match": [{"host": [self.domain]}]}]}})),
        )
        for name, value in probes:
            with self.subTest(probe=name), patch.dict(self.inventory, {name: value}):
                self.assert_preflight_refuses()
        self.box.tenant.mkdir()
        self.assert_preflight_refuses()

    def test_read_failure_refuses_instead_of_treating_resource_as_absent(self):
        with patch.dict(self.inventory, {"Docker containers": fixture.Refusal("Docker failed")}):
            self.assert_preflight_refuses()
        with patch.object(fixture.subprocess, "run", return_value=CompletedProcess([], 7, "", "private diagnostics")):
            with self.assertRaises(fixture.Refusal) as refusal:
                fixture.SmokeBox.command(self.box, "Docker inventory", "docker", "ps")
        self.assertEqual(str(refusal.exception), "Cannot verify Docker inventory on the staging box.")

    def test_implicit_default_and_confirmed_running_listener_use_only_loopback(self):
        for configured, running, port in (("localhost:2019", "", "2019"), ("localhost:2020", "127.0.0.1:2020", "2020")):
            with self.subTest(configured=configured), patch.dict(self.inventory, {"the Caddy admin listener": running}):
                self.write_caddy_listener(configured)
                self.assertIn("server", self.box.caddy_servers())
                probe = self.box.command.call_args
                self.assertEqual(probe.args[-7:], ("caddy", "busybox", "nc", "-w", "10", "127.0.0.1", port))
                self.assertIn("GET /config/apps/http/servers HTTP/1.0\r\n", probe.kwargs["stdin"])
                self.assertIn(f"Host: {running or configured}\r\n", probe.kwargs["stdin"])

    def test_refuses_invalid_published_or_live_listeners_before_connecting(self):
        for configured, running in (
            (None, ""), ("localhost:65536", ""), ("0.0.0.0:2019", ""),
            ("localhost:2\u066019", ""),
            ("localhost:2019", "192.0.2.1:2019"), ("localhost:2019", "localhost:2020"),
            ("localhost:2019", "localhost:2019/path"),
        ):
            with self.subTest(configured=configured, running=running):
                self.box.command.reset_mock()
                self.write_caddy_listener(configured)
                with patch.dict(self.inventory, {"the Caddy admin listener": running}):
                    with self.assertRaises(fixture.Refusal):
                        self.box.caddy_servers()
                self.assertNotIn("the active Caddy routes", [call.args[0] for call in self.box.command.call_args_list])

    def test_route_redirect_is_refused_without_a_second_connection(self):
        redirect = "HTTP/1.1 302 Found\nLocation: /elsewhere\n\n"
        with patch.dict(self.inventory, {"the active Caddy routes": redirect}):
            with self.assertRaisesRegex(fixture.Refusal, "HTTP success"):
                self.box.caddy_servers()
        self.assertEqual([call.args[0] for call in self.box.command.call_args_list],
                         ["the Caddy admin listener", "the active Caddy routes"])

    def test_postgres_username_remains_ascii(self):
        env = self.box.deploy / ".env"
        env.write_text(env.read_text().replace("postgres", "postgr\u00e9s"))
        with self.assertRaisesRegex(fixture.Refusal, "PostgreSQL identity"):
            self.box.database_state()
        self.box.command.assert_not_called()

    def test_lease_identifiers_reject_unicode_decimals(self):
        self.database["cluster"] = "1\u06623"
        with self.assertRaises(fixture.Refusal):
            self.box.database_state()
        for pattern, valid, invalid in (
            (fixture.POSTGRES_OID, "123", "1\u06623"),
            (fixture.WORKFLOW_ATTEMPT, "123-42", "1\u06623-42"),
            (fixture.WORKFLOW_ATTEMPT, "123-42", "123-4\u0662"),
        ):
            with self.subTest(valid=valid, invalid=invalid):
                self.assertIsNotNone(pattern.fullmatch(valid))
                self.assertIsNone(pattern.fullmatch(invalid))

    def test_invalid_live_ownership_and_registry_drift_leave_the_lease(self):
        self.assertEqual(self.box.execute("provision", "5-1"), 0)
        self.database["owner"] = "999"
        with self.assertRaisesRegex(fixture.Refusal, "owned by its expected role"):
            self.box.execute("teardown", "5-1")
        self.database["owner"] = "789"
        self.row["domain"] = "changed." + self.domain
        self.write_registry()
        with self.assertRaisesRegex(fixture.Refusal, "exact retired smoke fixture"):
            self.box.execute("teardown", "5-1")
        self.assertEqual(self.box.operate.call_count, 1)
        self.assertTrue(self.box.lease.exists())

    def test_replaced_container_under_the_same_project_is_not_destroyed(self):
        self.box.execute("provision", "5-1")
        self.inventory["Docker containers"] = self.inventory["Docker containers"].replace("id\t", "other\t")
        with self.assertRaisesRegex(fixture.Refusal, "resource custody changed"):
            self.box.execute("teardown", "5-1")
        self.assertEqual(self.box.operate.call_count, 1)
        self.assertTrue(self.box.lease.exists())

    def test_failed_provision_with_verified_partial_resources_can_be_cleaned(self):
        def partial(*args):
            rc = self.mutate(*args)
            if args[2] == "provision":
                self.database.update(database=None, owner=None)
                lease = json.loads(self.box.lease.read_text())
                lease["created"]["database"] = None
                self.box.save(lease)
                return 7
            return rc

        self.box.operate.side_effect = partial
        self.assertEqual(self.box.execute("provision", "5-1"), 7)
        self.assertTrue(self.box.lease.exists())
        self.assertEqual(self.box.execute("teardown", "5-1"), 0)
        self.assertFalse(self.box.lease.exists())

    def test_database_not_recorded_by_the_create_path_is_never_adopted(self):
        def unseen_create(*args):
            self.database.update(database="456", owner="789", role="789")
            return 1

        self.box.operate.side_effect = unseen_create
        with self.assertRaisesRegex(fixture.Refusal, "do not match the recorded creates"):
            self.box.execute("provision", "5-1")
        with self.assertRaisesRegex(fixture.Refusal, "does not own a complete"):
            self.box.execute("teardown", "5-1")
        self.assertEqual(self.box.operate.call_count, 1)

    def test_password_only_enters_the_role_creates_subprocess_environment(self):
        password = secrets.token_hex(16)
        name = fixture.CI_DB_PREFIX + "a" * 24
        self.box.private.mkdir(mode=0o700)
        self.box.child_lease = Mock(return_value={
            "database": name, "cluster": self.database["cluster"], "created": {"database": None, "role": None},
        })
        self.box.command.side_effect = [json.dumps(self.database), "789", "456:789"]
        self.assertEqual(self.box.create_database(password), 0)

        probe, role, database = self.box.command.call_args_list
        self.assertIn("--env", role.args)
        self.assertIn("SMOKE_DB_PASSWORD", role.args)
        self.assertEqual(role.kwargs["env"]["SMOKE_DB_PASSWORD"], password)
        self.assertIn(r"\getenv role_password SMOKE_DB_PASSWORD", role.kwargs["stdin"])
        self.assertIn("PASSWORD :'role_password'", role.kwargs["stdin"])
        for command in (probe, role, database):
            self.assertNotIn(password, " ".join(command.args) + command.kwargs["stdin"])
        self.assertIsNone(probe.kwargs["env"])
        self.assertIsNone(database.kwargs["env"])

    def test_lifecycle_requires_the_same_registry_and_held_lease(self):
        raw = self.registry.read_bytes()
        self.box.execute("provision", "5-1")
        with patch.dict(os.environ, {"SMOKE_LEASE_RUN": "5-1", "SMOKE_REGISTRY_SHA": fixture.digest(raw)}):
            with self.assertRaises(SystemExit):
                fixture.verify_child_registry(raw, provisioning=False, private=self.box.private)
            with (self.box.private / "lock").open("rb") as lock:
                fixture.fcntl.flock(lock, fixture.fcntl.LOCK_EX)
                fixture.verify_child_registry(raw, provisioning=False, private=self.box.private)
                with self.assertRaises(SystemExit):
                    fixture.verify_child_registry(raw + b"\n", provisioning=False, private=self.box.private)
                with self.assertRaises(SystemExit):
                    fixture.verify_child_registry(raw, provisioning=True, private=self.box.private)


if __name__ == "__main__":
    unittest.main(verbosity=2)
