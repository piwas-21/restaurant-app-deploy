import hashlib
import importlib.util
import json
from pathlib import Path
from tempfile import TemporaryDirectory
import unittest
from unittest.mock import patch


path = Path(__file__).resolve().parents[1] / "tenants" / "demo_frontend_handover.py"
spec = importlib.util.spec_from_file_location("handover", path)
handover = importlib.util.module_from_spec(spec)
spec.loader.exec_module(handover)


class DemoAdapterTest(unittest.TestCase):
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
            self.assertNotIn("depends_on", slot)
            frontend["ports"] = ["3000:3000"]
            with self.assertRaises(ValueError):
                handover.slot_definition(pinned)

    def test_same_revision_or_noindex_does_not_replace_exact_demo_canonical(self):
        robots = "User-Agent: *\nDisallow: /\n"
        demo = '<link href="https://demo.example.invalid/fr/menu" rel="canonical"/>'
        handover.verify_demo_bake("demo.example.invalid", demo, robots)
        with self.assertRaises(ValueError):
            handover.verify_demo_bake("demo.example.invalid", demo.replace("demo.", "classic."), robots)
        with self.assertRaises(ValueError):
            handover.verify_demo_bake("demo.example.invalid", demo, robots + "Sitemap: injected\n")

    def test_archive_cleanup_verifies_exact_paths_and_content(self):
        with TemporaryDirectory() as directory:
            root = Path(directory).resolve()
            state = root / "state"
            previous = "sha256:" + "1" * 64
            archive = root / "frontend-assets" / previous.removeprefix("sha256:")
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
                handover.remove_archive()
                self.assertFalse(archive.exists())


if __name__ == "__main__":
    unittest.main()
