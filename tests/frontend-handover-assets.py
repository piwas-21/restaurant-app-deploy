"""Exercise the immutable asset preparation contract using synthetic exports."""

import argparse
import hashlib
import json
import os
from pathlib import Path
import runpy
import subprocess
import sys
import tempfile
import time
import unittest
from unittest.mock import patch


SCRIPT = Path(__file__).resolve().parents[1] / "prepare-frontend-handover-assets.py"
SHARED = "chunks/shared-0011223344556677.js"
OLD_JS = "chunks/app/[locale]/page-1122334455667788.js"
OLD_CSS = "css/2233445566778899.css"
OLD_MANIFEST = "tJV3e0xFdLrj7In57oFai/_buildManifest.js"
OLD_PATHS = (OLD_JS, OLD_CSS, OLD_MANIFEST)


class AssetHandover(unittest.TestCase):
    def setUp(self):
        scratch = tempfile.TemporaryDirectory()
        self.addCleanup(scratch.cleanup)
        self.root = Path(scratch.name)
        self.previous = self.root / "previous"
        self.candidate = self.root / "candidate"
        self.output = self.root / "output"
        self.output.mkdir()
        self.previous_digest = "sha256:" + "a" * 64
        self.candidate_digest = "sha256:" + "b" * 64
        self.expires = int(time.time()) + 600
        for root in (self.previous, self.candidate):
            self.write(root, SHARED, b"common")
        for path in OLD_PATHS:
            self.write(self.previous, path, path.encode("ascii"))
        self.write(self.candidate, "chunks/new-ffeeddccbbaa9988.js", b"new")

    @staticmethod
    def write(root, relative, contents):
        path = root / relative
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_bytes(contents)
        return path

    def args(self, **overrides):
        return dict({
            "previous_static": self.previous, "candidate_static": self.candidate, "output_parent": self.output,
            "slug": "fixture", "host": "fixture.invalid", "previous_digest": self.previous_digest,
            "candidate_digest": self.candidate_digest, "slot": "b",
            "archive_parent": "/fixtures", "expires": self.expires,
        }, **overrides)

    def run_tool(self, **overrides):
        command = [sys.executable, str(SCRIPT)]
        for key, value in self.args(**overrides).items():
            command.extend(("--" + key.replace("_", "-"), str(value)))
        return subprocess.run(command, capture_output=True, text=True, timeout=10)

    def assert_refused(self, diagnosis, **overrides):
        result = self.run_tool(**overrides)
        self.assertEqual(result.returncode, 1, result.stdout + result.stderr)
        self.assertIn(diagnosis, result.stderr)
        self.assertFalse(any(self.output.iterdir()))

    def test_exact_old_only_archive_and_caddy_guards(self):
        result = self.run_tool()
        self.assertEqual(result.returncode, 0, result.stderr)
        bundle = Path(result.stdout.strip())
        manifest = json.loads((bundle / "manifest.json").read_text())
        self.assertEqual(manifest, {
            "tenant": "fixture", "host": "fixture.invalid", "previousDigest": self.previous_digest,
            "candidateDigest": self.candidate_digest, "archiveRoot": "/fixtures/fixture/frontend-assets/" + "a" * 64,
            "candidateUpstream": "frontend-fixture-b:3000",
            "expiresAtUnix": self.expires, "files": [
                {"path": f"/_next/static/{path}", "bytes": len(path), "sha256": hashlib.sha256(path.encode()).hexdigest()}
                for path in sorted(OLD_PATHS)
            ],
        })
        files = bundle / "files"
        self.assertEqual({file.relative_to(files).as_posix() for file in files.rglob("*") if file.is_file()},
                         {f"_next/static/{path}" for path in OLD_PATHS})
        self.assertEqual((files / "_next" / "static" / OLD_JS).read_bytes(), OLD_JS.encode())
        rules = (bundle / "route.caddy.fragment").read_text()
        for text in ("method GET HEAD", "host fixture.invalid", "@handoverMiss status 404", "%5Blocale%5D",
                     "private, no-store", "copy_response", "pass_thru", f"< {self.expires}"):
            self.assertIn(text, rules)
        self.assertNotIn(SHARED, rules)
        self.assertNotIn("/api/", rules)

    def test_same_url_different_bytes_is_refused(self):
        self.write(self.candidate, SHARED, b"changed")
        self.assert_refused("shared immutable URL differs")

    def test_cross_build_directory_case_alias_is_refused(self):
        self.write(self.candidate, "chunks/app/[Locale]/different-3344556677889900.js", b"different")
        self.assert_refused("case or type alias")

    def test_symlink_and_hard_link_are_refused(self):
        symlink = self.candidate / "nested"
        symlink.symlink_to(self.previous, target_is_directory=True)
        self.assert_refused("non-file entry")
        symlink.unlink()
        os.link(self.previous / OLD_JS, self.candidate / "chunks/hardlink-3344556677889900.js")
        self.assert_refused("file metadata")

    def test_unknown_old_only_names_are_refused(self):
        self.write(self.previous, "media/mutable.js", b"mutable")
        self.assert_refused("no supported immutable asset name")

    def test_retention_limits_and_scope_are_enforced(self):
        self.assert_refused("Invalid asset expiry", expires=int(time.time()) - 1)
        self.assert_refused("Invalid asset expiry", expires=int(time.time()) + 3700)
        self.assert_refused("Invalid tenant scope", host="invalid/host")
        self.assert_refused("full image digests", candidate_digest=self.previous_digest)
        self.assert_refused("Distinct static exports", previous_static=self.candidate)
        self.assert_refused("Invalid archived static parent", archive_parent="/tmp/../other")
        for index in range(129):
            self.write(self.previous, f"chunks/old-{index:016x}.js", b"old")
        self.assert_refused("retention budget")

    def test_file_too_large_is_refused_before_hashing(self):
        oversized = self.write(self.previous, "chunks/oversized-0000111122223333.js", b"")
        with oversized.open("r+b") as stream:
            stream.truncate(32 * 1024**2 + 1)
        self.assert_refused("file metadata")

    def test_changed_export_leaves_no_partial_bundle(self):
        source = runpy.run_path(str(SCRIPT))
        copy = source["copy_asset"]

        def mutate_before_copy(previous, relative, expected, target):
            self.write(previous, relative, b"changed during preparation")
            copy(previous, relative, expected, target)

        prepare = source["prepare"]
        arguments = argparse.Namespace(**self.args())
        with patch.dict(prepare.__globals__, {"copy_asset": mutate_before_copy}):
            with self.assertRaisesRegex(ValueError, "changed while preparing"):
                prepare(arguments)
        self.assertFalse(any(self.output.iterdir()))


if __name__ == "__main__":
    unittest.main()
