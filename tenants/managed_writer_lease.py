#!/usr/bin/env python3
"""Validate and lock the deployed directory leases for the two managed staging tenants."""

import argparse
from contextlib import ExitStack, contextmanager
import fcntl
import json
import os
from pathlib import Path
import stat
import sys


MANAGED_WRITERS = ("kebabdilhan", "pidegrill-preview")
DIRECTORY_FLAGS = os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW


class WriterLeaseRefused(Exception):
    pass


def identity(entry, owners):
    if (not stat.S_ISDIR(entry.st_mode) or entry.st_uid not in owners
            or entry.st_mode & (stat.S_IWGRP | stat.S_IWOTH)):
        raise WriterLeaseRefused("An untrusted owner or mode was found on the managed writer lease directory path.")
    return entry.st_dev, entry.st_ino, entry.st_mode, entry.st_uid, entry.st_gid


@contextmanager
def opened_anchor(deploy_dir, slug):
    if slug == "kebabdilhan":
        leaf = "kebabdilhan"
    elif slug == "pidegrill-preview":
        leaf = "pidegrill-preview"
    else:
        raise WriterLeaseRefused("This tenant has no managed writer lease.")
    with ExitStack() as cleanup:
        try:
            descriptor = os.open(deploy_dir, DIRECTORY_FLAGS)
            cleanup.callback(os.close, descriptor)
            root = os.fstat(descriptor)
            actor = os.geteuid()
            if actor != 0 and root.st_uid not in (0, actor):
                raise WriterLeaseRefused("The deploy checkout has an untrusted owner.")
            owners = (0, actor, root.st_uid)
            chain = [identity(root, owners)]
            for component in ("tenants", "writer-leases", leaf):
                descriptor = os.open(component, DIRECTORY_FLAGS, dir_fd=descriptor)
                cleanup.callback(os.close, descriptor)
                chain.append(identity(os.fstat(descriptor), owners))
        except OSError as error:
            raise WriterLeaseRefused("Could not securely open the managed writer lease directory path.") from error
        yield descriptor, chain, owners


def require_anchor(deploy_dir, slug, descriptor, expected):
    with opened_anchor(deploy_dir, slug) as (_, chain, owners):
        if json.dumps(chain) != expected or identity(os.fstat(descriptor), owners) != chain[-1]:
            raise WriterLeaseRefused("The managed writer lease directory identity changed.")


@contextmanager
def hold_managed_writer(deploy_dir, slug):
    with opened_anchor(deploy_dir, slug) as (descriptor, chain, _):
        try:
            fcntl.flock(descriptor, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except BlockingIOError as error:
            raise WriterLeaseRefused(f"The managed writer lease for '{slug}' is busy. Retry after the writer finishes.") from error

        def require_current():
            require_anchor(deploy_dir, slug, descriptor, json.dumps(chain))

        require_current()
        yield require_current


def main():
    parser = argparse.ArgumentParser(description=__doc__, allow_abbrev=False)
    parser.add_argument("slug", choices=MANAGED_WRITERS)
    parser.add_argument("--verify-fd", type=int, choices=(7,))
    parser.add_argument("--expected")
    args = parser.parse_args()
    if (args.verify_fd is None) != (args.expected is None):
        parser.error("--verify-fd and --expected must be supplied together")
    try:
        if args.verify_fd is None:
            with opened_anchor(Path.cwd(), args.slug) as (_, chain, _):
                print(json.dumps(chain))
        else:
            require_anchor(Path.cwd(), args.slug, args.verify_fd, args.expected)
    except (WriterLeaseRefused, OSError) as error:
        print(f"ERROR: {error}", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
