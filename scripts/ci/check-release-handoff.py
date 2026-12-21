#!/usr/bin/env python3
"""Check the unsigned-app archive before the signing job unpacks it (#5569).

The compile job runs Tuist, SwiftPM and xcodebuild, so the signing job treats its archive
as untrusted data. The SHA-256 check in release.yml proves only that the bytes did not
change in transit; this check proves the archive cannot write outside build/ when unpacked.

Rules:
- `EnviousWispr.app` and `dSYMs` are present as top-level directory entries.
- Every other member is a relative path, has no `..` part, and starts with one of them.
- Members are regular files, directories or symlinks only (no hard links, devices, FIFOs).
- A symlink target is relative and stays inside its own top-level tree.

Usage: python3 -I scripts/ci/check-release-handoff.py <archive.tar>
Exit 0: safe. Exit 1: unsafe or unreadable (the reason is printed).
"""

import posixpath
import sys
import tarfile

ROOTS = ("EnviousWispr.app", "dSYMs")


def fail(message: str) -> None:
    print(f"::error::release handoff rejected: {message}")
    sys.exit(1)


def check(path: str) -> int:
    try:
        archive = tarfile.open(path, mode="r:")
    except (OSError, tarfile.TarError) as error:
        fail(f"cannot read {path}: {error}")
    seen_roots = set()
    count = 0
    with archive:
        for member in archive:
            count += 1
            name = member.name
            if name.startswith("./"):
                name = name[2:]
            name = name.rstrip("/")
            parts = name.split("/")
            if not name or name.startswith("/") or ".." in parts or "" in parts:
                fail(f"unsafe path {member.name!r}")
            if parts[0] not in ROOTS:
                fail(f"{member.name!r} is outside {ROOTS}")
            if len(parts) == 1:
                if not member.isdir():
                    fail(f"top-level {name!r} is not a directory")
                seen_roots.add(name)
            if member.issym():
                target = member.linkname
                if target.startswith("/"):
                    fail(f"symlink {member.name!r} has absolute target {target!r}")
                resolved = posixpath.normpath(posixpath.join(posixpath.dirname(name), target))
                if resolved != parts[0] and not resolved.startswith(parts[0] + "/"):
                    fail(f"symlink {member.name!r} -> {target!r} leaves {parts[0]}")
            elif not (member.isfile() or member.isdir()):
                fail(f"{member.name!r} is not a file, directory or symlink")
    missing = [root for root in ROOTS if root not in seen_roots]
    if missing:
        fail(f"missing top-level directories {missing}")
    print(f"==> release handoff safe: {count} entries under {', '.join(ROOTS)}")
    return 0


if __name__ == "__main__":
    if len(sys.argv) != 2:
        print("usage: check-release-handoff.py <archive.tar>")
        sys.exit(1)
    sys.exit(check(sys.argv[1]))
