import hashlib
from copy import deepcopy
import importlib.util
import json
import os
from pathlib import Path
import signal
from tempfile import TemporaryDirectory
import unittest
from unittest.mock import patch


path = Path(__file__).resolve().parents[1] / "tenants" / "demo_frontend_handover.py"
spec = importlib.util.spec_from_file_location("handover", path)
handover = importlib.util.module_from_spec(spec)
spec.loader.exec_module(handover)


class DemoAdapterTest(unittest.TestCase):
    def test_ingress_route_switch_requires_the_exact_peer_only_compose_phase(self):
        overlay = Path.cwd() / "tenants/ingress-canary-demo/backend-peer.yml"
        selection = f"COMPOSE_FILE=docker-compose.yml:{overlay}"
        model = {
            "name": "tenant-demo",
            "networks": {"demo_ingress": {"name": handover.INGRESS_NETWORK, "external": True}},
            "services": {"backend-demo": {
                "networks": {"rumi": {}, "demo_ingress": {"aliases": [handover.INGRESS_ALIAS]}},
                "environment": {},
            }},
        }
        with patch.object(handover, "demo_compose", side_effect=[selection.encode(), json.dumps(model)]):
            handover.require_peer_only_selection()
        with patch.object(handover, "demo_compose", return_value=(selection + ":backend-strict.yml").encode()):
            with self.assertRaises(ValueError):
                handover.require_peer_only_selection()
        service = model["services"]["backend-demo"]
        service["environment"][handover.TRUSTED_INGRESS_SETTING] = "192.0.2.23"
        with patch.object(handover, "demo_compose", side_effect=[selection.encode(), json.dumps(model)]):
            with self.assertRaises(ValueError):
                handover.require_peer_only_selection()

    def test_ingress_switch_rejects_runtime_peer_drift(self):
        caddy_id = "1" * 64
        backend_id = "2" * 64
        network_id = "3" * 64
        caddy_ip = "192.0.2.23"
        backend_ip = "192.0.2.25"
        network = {"Name": handover.INGRESS_NETWORK, "Id": network_id, "Containers": {caddy_id: {}, backend_id: {}},
                   "Internal": True, "Driver": "bridge", "EnableIPv6": False}
        edge = {"Id": caddy_id, "State": {"Running": True}, "NetworkSettings": {"Networks": {
            handover.NETWORK: {},
            handover.INGRESS_NETWORK: {"NetworkID": network_id, "IPAddress": caddy_ip},
        }}}
        backend = {"Config": {"Env": []}, "HostConfig": {"PortBindings": {}}, "NetworkSettings": {"Networks": {
            handover.NETWORK: {},
            handover.INGRESS_NETWORK: {
                "NetworkID": network_id, "IPAddress": backend_ip, "Aliases": [handover.INGRESS_ALIAS],
            },
        }}}

        def verify(edge_fixture, backend_fixture, network_fixture, address=caddy_ip):
            with patch.object(handover, "docker", side_effect=[caddy_id.encode(), json.dumps([network_fixture])]), \
                    patch.object(handover, "inspect_container", side_effect=[edge_fixture, backend_fixture]):
                return handover.ingress_peer_attachment(backend_id, address)

        self.assertEqual(verify(edge, backend, network), (caddy_id, network_id, caddy_ip, backend_ip))
        with self.assertRaises(ValueError):
            verify(edge, backend, network, address="192.0.2.24")
        foreign_member = deepcopy(network)
        foreign_member["Containers"]["4" * 64] = {}
        with self.assertRaises(ValueError):
            verify(edge, backend, foreign_member)
        strict_backend = deepcopy(backend)
        strict_backend["Config"]["Env"] = [f"{handover.TRUSTED_INGRESS_SETTING}={caddy_ip}"]
        with self.assertRaises(ValueError):
            verify(edge, strict_backend, network)

    def test_ingress_alias_requires_single_peer_address_and_reserved_source(self):
        source = "192.0.2.23"
        peer = "192.0.2.25"
        another = "192.0.2.26"
        hosts = f"{peer} STREAM peer\n{peer} DGRAM peer\n".encode()
        route = f"{peer} dev eth1 src {source}\n".encode()
        with patch.object(handover, "caddy_command", side_effect=[hosts, route]) as command:
            handover.require_ingress_peer_route(source, peer)
            self.assertEqual(command.call_args_list[0].args, ("getent", "ahosts", handover.INGRESS_ALIAS))
            self.assertEqual(command.call_args_list[1].args, ("ip", "-4", "route", "get", peer))
        for invalid_hosts in (b"", f"{another} STREAM peer\n".encode(),
                              hosts + f"{another} STREAM peer\n".encode(), hosts + b"::1 STREAM peer\n"):
            with self.subTest(hosts=invalid_hosts), \
                    patch.object(handover, "caddy_command", return_value=invalid_hosts) as command:
                with self.assertRaises(ValueError):
                    handover.require_ingress_peer_route(source, peer)
                command.assert_called_once()
        for invalid_route in (f"{peer} dev eth0 src {another}", f"{peer} via {another} dev eth1 src {source}",
                              f"{another} dev eth1 src {source}", f"{peer} dev eth1"):
            with self.subTest(route=invalid_route), \
                    patch.object(handover, "caddy_command", side_effect=[hosts, invalid_route.encode()]):
                with self.assertRaises(ValueError):
                    handover.require_ingress_peer_route(source, peer)

    def test_asset_readback_budget_is_a_bounded_integer(self):
        direct = "http://127.0.0.1:3000"
        settings = {"assetReadbackSeconds": 40, "directFrontendBaseUrl": direct}
        with patch.object(handover, "read_json", return_value=settings):
            self.assertEqual(handover.readback_settings(), (40, direct))
        for invalid in (0, 121, True, "40"):
            with self.subTest(invalid=invalid), \
                    patch.object(handover, "read_json", return_value=dict(settings, assetReadbackSeconds=invalid)), \
                    self.assertRaises(ValueError):
                handover.readback_settings()
        for invalid in ("http://127.0.0.1", "https://127.0.0.1:3000", "http://other.example.test:3000",
                        "http://account@127.0.0.1:3000", direct + "/path", direct + "?query", direct + "#fragment"):
            with self.subTest(invalid=invalid), \
                    patch.object(handover, "read_json", return_value=dict(settings, directFrontendBaseUrl=invalid)), \
                    self.assertRaises(ValueError):
                handover.readback_settings()

    def test_interrupted_arm_does_not_publish_incomplete_rollback_state(self):
        with TemporaryDirectory() as directory:
            root = Path(directory).resolve()
            state = root / ".demo-frontend-handover"
            original = b"fixture prior route\n"
            (root / "demo.caddy").write_bytes(original)
            route = {"prior": "fixture identity"}, {"services": {}}
            real_save = handover.save

            def interrupted_save(path, payload):
                real_save(path, payload)
                if path.name == "slot.json":
                    os.kill(os.getpid(), signal.SIGKILL)

            with patch.object(handover, "STATE", state), patch.object(handover, "preflight", return_value=route):
                child = os.fork()
                if child == 0:
                    with patch.object(handover, "save", side_effect=interrupted_save):
                        handover.arm_candidate("digest", "revision", "demo.example.invalid")
                    os._exit(2)
                _, status = os.waitpid(child, 0)
                self.assertTrue(os.WIFSIGNALED(status))
                self.assertEqual(os.WTERMSIG(status), signal.SIGKILL)
                self.assertFalse(state.exists())
                self.assertEqual((root / "demo.caddy").read_bytes(), original)
                staging, = root.glob(".demo-frontend-unarmed-*")
                self.assertEqual(handover.read_json(staging / "slot.json"), route[1])
                real_sync = handover.sync_directory

                def verify_sync(path):
                    self.assertEqual(state.exists(), path == root)
                    real_sync(path)

                with patch.object(handover, "sync_directory", side_effect=verify_sync) as sync:
                    handover.arm_candidate("digest", "revision", "demo.example.invalid")
                self.assertEqual(sync.call_count, 2)
                self.assertEqual(handover.read_json(state / "identity.json"), route[0])
                self.assertEqual(handover.read_json(state / "slot.json"), route[1])
                self.assertEqual((state / "prior.caddy").read_bytes(), original)

    def test_project_uses_only_the_pinned_frontend_and_preserves_service_budget(self):
        frontend = {
            "image": handover.FRONTEND_REPO + ":tenant-demo", "pull_policy": "always",
            "networks": {"rumi": None}, "depends_on": {"backend-demo": {}},
            "environment": {"TENANT_FEATURES_REQUEST_TIMEOUT_MS": "3000"}, "restart": "unless-stopped",
            "logging": {"driver": "json-file", "options": {"max-file": "3", "max-size": "10m"}},
            "mem_limit": str(512 * 1024 * 1024), "cpus": 1, "command": None, "entrypoint": None,
        }
        source = {"name": "tenant-demo", "services": {"frontend-demo": frontend},
                  "networks": {"rumi": {"name": "deploy_rumi", "external": True, "ipam": {}}}}
        pinned = handover.FRONTEND_REPO + "@sha256:" + "1" * 64
        with patch.object(handover, "demo_compose", side_effect=lambda *args: json.dumps(source)):
            candidate = handover.slot_definition(pinned)["services"]
            self.assertEqual(list(candidate), ["frontend-demo-b"])
            slot = candidate["frontend-demo-b"]
            self.assertEqual(slot["image"], pinned)
            self.assertEqual(slot["logging"], frontend["logging"])
            self.assertEqual(slot["pull_policy"], "never")
            self.assertEqual(slot["cpus"], 1)
            self.assertNotIn("depends_on", slot)
            frontend["ports"] = ["3000:3000"]
            with self.assertRaises(ValueError):
                handover.slot_definition(pinned)
            del frontend["ports"]

        model = json.dumps(source)
        decimal_cpu = model.replace('"cpus": 1', '"cpus": 1.0')
        with patch.object(handover, "demo_compose", return_value=decimal_cpu):
            candidate = handover.slot_definition(pinned)
            self.assertEqual(candidate["services"]["frontend-demo-b"]["cpus"], 1)
        excessive_cpu = model.replace('"cpus": 1', '"cpus": 1.00000000000000000001')
        with patch.object(handover, "demo_compose", return_value=excessive_cpu), self.assertRaises(ValueError):
            handover.slot_definition(pinned)

        frontend["environment"]["TENANT_FEATURES_REQUEST_TIMEOUT_MS"] = "1９"
        invalid_timeout = json.dumps(source)
        with patch.object(handover, "demo_compose", return_value=invalid_timeout), self.assertRaises(ValueError):
            handover.slot_definition(pinned)

    def test_same_revision_or_noindex_does_not_replace_exact_demo_canonical(self):
        robots = "User-Agent: *\nDisallow: /\n"
        demo = '<link href="https://demo.example.invalid/fr/menu" rel="canonical"/>'
        handover.verify_demo_bake("demo.example.invalid", demo, robots)
        classic = demo.replace("demo.", "classic.")
        with self.assertRaises(ValueError):
            handover.verify_demo_bake("demo.example.invalid", classic, robots)
        with self.assertRaises(ValueError):
            handover.verify_demo_bake("demo.example.invalid", demo, robots + "Sitemap: injected\n")

    def test_selector_is_idempotent_and_refuses_an_unowned_marker(self):
        with TemporaryDirectory() as directory:
            state = Path(directory).resolve()
            marker = state / "selected"
            with patch.object(handover, "STATE", state), patch.object(handover, "SELECTOR_FILE", marker), \
                    patch.object(handover, "checked_slots"), patch.object(handover, "verify_loaded_route"):
                handover.select_slot("candidate")
                original_inode = marker.stat().st_ino
                self.assertEqual(marker.read_bytes(), b"candidate\n")
                handover.select_slot("candidate")
                self.assertEqual(marker.stat().st_ino, original_inode)
                handover.select_slot("prior")
                handover.select_slot("prior")
                self.assertFalse(marker.exists())
                victim = state / "preserve"
                victim.write_text("candidate\n")
                marker.symlink_to(victim)
                with self.assertRaises(ValueError):
                    handover.select_slot("prior")
                self.assertTrue(marker.is_symlink())
                self.assertEqual(victim.read_text(), "candidate\n")

    def test_standby_drain_requires_a_quiet_window(self):
        with TemporaryDirectory() as directory:
            marker = Path(directory) / "selected"
            ticks = [0]
            counters = iter([1, 0, 1, 0, 0, 0])

            def sample(_path):
                return [{"address": handover.STANDBY_ADDRESS, "num_requests": next(counters)}]

            def monotonic():
                return ticks[0]

            def sleep(seconds):
                ticks[0] += seconds

            with patch.object(handover, "SELECTOR_FILE", marker), patch.object(handover, "slot_compose", return_value=b"id"), \
                    patch.object(handover, "verify_loaded_route"), patch.object(handover, "checked_slots"), \
                    patch.object(handover, "DRAIN_TIMEOUT_SECONDS", 8), patch.object(handover, "DRAIN_QUIET_SECONDS", 2), \
                    patch.object(handover.time, "monotonic", monotonic), patch.object(handover.time, "sleep", sleep), \
                    patch.object(handover, "caddy_admin", side_effect=sample):
                handover.require_standby_idle()
                self.assertEqual(ticks[0], 5)
                marker.touch()
                with self.assertRaises(ValueError):
                    handover.require_standby_idle()

    def test_archive_cleanup_verifies_exact_paths_and_content(self):
        with TemporaryDirectory() as directory:
            root = Path(directory).resolve()
            state = root / "state"
            previous = "sha256:" + "1" * 64
            archive = root / "frontend-assets" / previous.removeprefix("sha256:")
            archive.mkdir(mode=0o755, parents=True)
            relative = "_next/static/chunks/asset-12345678.js"
            entry = archive / relative
            entry.parent.mkdir(parents=True)
            entry.write_bytes(b"fixture")
            state.mkdir()
            handover.save(state / "identity.json", {"previousDigest": previous})
            handover.save(state / "assets.json", {"previousDigest": previous, "files": [
                {"path": "/" + relative, "bytes": 7, "sha256": hashlib.sha256(b"fixture").hexdigest()},
            ]})
            with patch.object(handover, "ROOT", root), patch.object(handover, "STATE", state):
                extra = archive / "unknown"
                extra.write_bytes(b"x")
                with self.assertRaises(KeyError):
                    handover.remove_archive()
                self.assertTrue(entry.exists())
                extra.unlink()
                selector = archive.parent / "selector"
                selector.mkdir(mode=0o755)
                (selector / "b-123").symlink_to(f"../{archive.name}")
                retired = archive.with_suffix(".retired")
                real_rmtree = handover.shutil.rmtree

                def interrupted_cleanup(path):
                    if path == retired:
                        (retired / relative).unlink()
                        raise OSError("interrupted archive cleanup")
                    real_rmtree(path)

                with patch.object(handover.shutil, "rmtree", side_effect=interrupted_cleanup), \
                        self.assertRaises(OSError):
                    handover.remove_archive()
                self.assertFalse(archive.exists())
                self.assertFalse(selector.exists())
                self.assertTrue(retired.is_dir())
                (retired / "unowned").touch()
                with self.assertRaises(KeyError):
                    handover.remove_archive()
                (retired / "unowned").unlink()
                handover.remove_archive()
                self.assertFalse(retired.exists())


if __name__ == "__main__":
    unittest.main()
