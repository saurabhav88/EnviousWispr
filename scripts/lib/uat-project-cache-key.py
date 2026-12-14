#!/usr/bin/env python3
"""Identify the generated files used by one backup Dev build."""

import hashlib
import os
from pathlib import Path
import sys


ROOTS = (
    Path("Derived"),
    Path("EnviousWispr.xcodeproj"),
    Path("EnviousWispr.xcworkspace"),
)
REQUIRED = (
    Path("EnviousWispr.xcodeproj/project.pbxproj"),
    Path("EnviousWispr.xcworkspace/contents.xcworkspacedata"),
)
MARKER = Path("EnviousWispr.xcodeproj/.ew-uat-project-cache")


def cache_key(inputs_key):
    if not inputs_key:
        raise ValueError("generation inputs key is missing")
    if not all(path.is_dir() and not path.is_symlink() for path in ROOTS):
        raise ValueError("generated project folders are missing")
    if not all(path.is_file() and not path.is_symlink() for path in REQUIRED):
        raise ValueError("generated project files are missing")

    digest = hashlib.sha256(inputs_key.encode("utf-8") + b"\0")
    for root in ROOTS:
        for path in sorted(root.rglob("*")):
            if path == MARKER:
                continue
            if path.is_symlink():
                raise ValueError(f"unverified generated symlink: {path}")
            if path.is_file():
                digest.update(os.fsencode(path) + b"\0")
                digest.update(hashlib.sha256(path.read_bytes()).digest())
    return digest.hexdigest()


if __name__ == "__main__":
    try:
        if len(sys.argv) != 3 or sys.argv[1] != "--inputs-key" or not sys.argv[2].strip():
            raise ValueError("usage: uat-project-cache-key.py --inputs-key KEY")
        print(cache_key(sys.argv[2]))
    except (IndexError, OSError, ValueError):
        sys.exit(1)
