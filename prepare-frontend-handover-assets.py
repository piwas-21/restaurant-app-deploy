#!/usr/bin/env python3
"""Prepare immutable asset overlap from two previously verified image exports."""

import argparse
import hashlib
import json
import os
from pathlib import Path, PurePosixPath
import re
import shutil
import stat
import sys
import tempfile
import time
from urllib.parse import quote


COMPONENT = re.compile(r"[-A-Za-z0-9_@()\[\]][-A-Za-z0-9_.@()\[\]]{0,127}")
HOST = re.compile(r"(?:[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?\.)+[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?")
SLUG = re.compile(r"[a-z0-9][a-z0-9-]{1,30}")
DIGEST = re.compile(r"sha256:[0-9a-f]{64}")
HASHED_FILE = re.compile(r"(?:^|[-.])[0-9a-f]{8,}\.(?:js|css|woff2?|ttf|otf|png|jpe?g|gif|webp|avif|svg|ico)$")
BUILD_ID = re.compile(r"[A-Za-z0-9_-]{20,64}")
BUILD_MANIFESTS = {"_buildManifest.js", "_ssgManifest.js"}
ROOT_COMPONENT = re.compile(r"/[A-Za-z0-9_./-]+")
MAX_FILES = 8000
MAX_FILE_BYTES = 32 * 1024**2
MAX_INVENTORY_BYTES = 256 * 1024**2
MAX_RETAINED_FILES = 128
MAX_RETAINED_BYTES = 32 * 1024**2
MAX_TTL_SECONDS = 3600
FILE_CHANGED = "Static file changed during verification"


def fail(message):
    raise ValueError(message)


def verify_scope(slug, host, previous_digest, candidate_digest, expires, now):
    if not SLUG.fullmatch(slug) or len(host) > 253 or not HOST.fullmatch(host):
        fail("Invalid tenant scope")
    if not all(DIGEST.fullmatch(d) for d in (previous_digest, candidate_digest)) or previous_digest == candidate_digest:
        fail("Distinct full image digests are required")
    if not 0 < expires - now <= MAX_TTL_SECONDS:
        fail("Invalid asset expiry")


def hash_stream(descriptor, output=None):
    details = os.fstat(descriptor)
    if not stat.S_ISREG(details.st_mode) or details.st_nlink != 1 or details.st_size > MAX_FILE_BYTES:
        fail("Invalid static file metadata")
    digest = hashlib.sha256()
    size = 0
    while chunk := os.read(descriptor, 64 * 1024):
        size += len(chunk)
        if size > details.st_size:
            fail(FILE_CHANGED)
        digest.update(chunk)
        if output is not None:
            output.write(chunk)
    if size != details.st_size:
        fail(FILE_CHANGED)
    return {"bytes": size, "sha256": digest.hexdigest()}


def inspect_entry(name, descriptor, relative, seen):
    if not COMPONENT.fullmatch(name) or len(relative) > 512 or relative.lower() in seen or len(seen) == MAX_FILES:
        fail("Unsafe, aliased or excessive static paths")
    details = os.stat(name, dir_fd=descriptor, follow_symlinks=False)
    seen[relative.lower()] = (relative, stat.S_IFMT(details.st_mode))
    return details


def hash_inventory_file(name, directory_fd, details, remaining_bytes):
    if not stat.S_ISREG(details.st_mode):
        fail("Static export contains a non-file entry")
    if details.st_size > remaining_bytes:
        fail("Static export exceeds its byte budget")
    descriptor = os.open(name, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK, dir_fd=directory_fd)
    try:
        entry = hash_stream(descriptor)
    finally:
        os.close(descriptor)
    if entry["bytes"] != details.st_size:
        fail(FILE_CHANGED)
    return entry


def inventory(root):
    if not root.is_dir() or root.is_symlink():
        fail("Expected a real static export directory")
    root = root.resolve()
    entries, seen, size = {}, {}, 0

    def raise_walk_error(error):
        raise error

    for folder, directories, files, descriptor in os.fwalk(root, onerror=raise_walk_error):
        relative_folder = Path(folder).relative_to(root)
        if len(relative_folder.parts) > 20:
            fail("Static export is nested too deeply")
        for name in sorted(directories + files):
            relative = (relative_folder / name).as_posix()
            details = inspect_entry(name, descriptor, relative, seen)
            if stat.S_ISDIR(details.st_mode):
                continue
            entries[relative] = hash_inventory_file(name, descriptor, details, MAX_INVENTORY_BYTES - size)
            size += details.st_size
    if not entries:
        fail("Static export has no files")
    return entries, seen


def old_only_assets(previous, candidate, previous_paths, candidate_paths):
    for path in previous_paths.keys() & candidate_paths.keys():
        if previous_paths[path] != candidate_paths[path]:
            fail("A shared static path has a case or type alias across exports")
    for path in previous.keys() & candidate.keys():
        if previous[path] != candidate[path]:
            fail("A shared immutable URL differs between the two exports")

    old_only = sorted(previous.keys() - candidate.keys())
    if len(old_only) > MAX_RETAINED_FILES or sum(previous[path]["bytes"] for path in old_only) > MAX_RETAINED_BYTES:
        fail("Previous assets exceed their retention budget")
    for path in old_only:
        parts = PurePosixPath(path).parts
        has_namespace = len(parts) == 2 and BUILD_ID.fullmatch(parts[0]) and parts[1] in BUILD_MANIFESTS
        if not (has_namespace or HASHED_FILE.search(parts[-1])):
            fail("An old-only URL has no supported immutable asset name")
    return old_only


def archive_root_for(args):
    parent = args.archive_parent
    if not ROOT_COMPONENT.fullmatch(parent) or any(part in ("", ".", "..") for part in parent[1:].split("/")):
        fail("Invalid archived static parent")
    return f"{parent}/{args.slug}/frontend-assets/{args.previous_digest.removeprefix('sha256:')}"


def render_handler(host, upstream, archive_root, expires, paths):
    if not paths:
        return ""
    # Next emits route components such as [locale] as URL escapes. Match the decoded
    # allowlist and only its literal or canonical encoded spelling on the wire.
    raw_paths = sorted({spelling for path in paths for spelling in (path, quote(path, safe="/"))})
    uri = "{http.request.uri}"
    deadline = f"int({{time.now.unix}}) < {expires}"
    canonical = f"{json.dumps(raw_paths)}.exists(p, {uri} == p || {uri}.startsWith(p + \"?\"))"
    return f'''    @handoverStatic {{
        host {host}
        method GET HEAD
        expression `{deadline} && {{http.request.uri.path}} in {json.dumps(paths)} && {canonical}`
    }}
    handle @handoverStatic {{
        reverse_proxy {upstream} {{
            @handoverMiss status 404
            handle_response @handoverMiss {{
                route {{
                    @handoverUnexpired expression `{deadline}`
                    header {{
                        Cache-Control "private, no-store"
                        X-Content-Type-Options nosniff
                        match status 200 206 304
                    }}
                    file_server @handoverUnexpired {{
                        root {archive_root}
                        pass_thru
                    }}
                    copy_response
                }}
            }}
        }}
    }}
'''


def copy_asset(previous, relative, expected, target):
    target.parent.mkdir(parents=True, exist_ok=True)
    descriptor = os.open(previous / relative, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK)
    try:
        with target.open("xb") as output:
            if hash_stream(descriptor, output) != expected:
                fail("An exported asset changed while preparing the overlap")
            output.flush()
            os.fchmod(output.fileno(), stat.S_IRUSR)
            os.fsync(output.fileno())
    finally:
        os.close(descriptor)


def prepare(args):
    verify_scope(args.slug, args.host, args.previous_digest, args.candidate_digest, args.expires, int(time.time()))
    upstream = f"frontend-{args.slug}-{args.slot}:3000"
    archive_root = archive_root_for(args)
    if args.previous_static.resolve() == args.candidate_static.resolve():
        fail("Distinct static exports are required")
    previous, previous_paths = inventory(args.previous_static)
    candidate, candidate_paths = inventory(args.candidate_static)
    relative_paths = old_only_assets(previous, candidate, previous_paths, candidate_paths)
    uri_prefix = "/_next/static/"
    paths = [uri_prefix + path for path in relative_paths]
    handler = render_handler(args.host, upstream, archive_root, args.expires, paths)
    manifest = {
        "tenant": args.slug, "host": args.host, "previousDigest": args.previous_digest,
        "candidateDigest": args.candidate_digest, "expiresAtUnix": args.expires, "archiveRoot": archive_root,
        "candidateUpstream": upstream,
        "files": [{"path": uri, **previous[relative]} for relative, uri in zip(relative_paths, paths, strict=True)],
    }
    # An uncommitted bundle is private and has no live Caddy reference. Publish
    # only a complete bundle by creating the manifest after the files and route.
    work = Path(tempfile.mkdtemp(prefix="frontend-handover-", dir=args.output_parent))
    try:
        for relative, uri in zip(relative_paths, paths, strict=True):
            copy_asset(args.previous_static, relative, previous[relative], work / "files" / uri.lstrip("/"))
        if args.expires <= time.time():
            fail("Asset retention expired before preparation finished")
        (work / "route.caddy.fragment").write_text(handler, encoding="ascii")
        (work / "manifest.json").write_text(json.dumps(manifest, sort_keys=True) + "\n", encoding="ascii")
    except (OSError, ValueError):
        shutil.rmtree(work)
        raise
    print(work)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    for name in ("previous-static", "candidate-static", "output-parent"):
        parser.add_argument(f"--{name}", type=Path, required=True)
    for name in ("slug", "host", "previous-digest", "candidate-digest"):
        parser.add_argument(f"--{name}", required=True)
    parser.add_argument("--slot", choices=("a", "b"), required=True)
    parser.add_argument("--archive-parent", default="/srv/tenants")
    parser.add_argument("--expires", type=int, required=True)
    try:
        prepare(parser.parse_args())
    except (OSError, ValueError) as error:
        print(f"ERROR: could not prepare frontend asset handover: {error}", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
