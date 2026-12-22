#!/usr/bin/env python3
"""Check the unpacked unsigned app before the signing job uses it (#5569).

The compile job runs Tuist, SwiftPM and xcodebuild, so the signing job treats its archive as
untrusted data. release.yml unpacks it into an empty staging folder (macOS `tar` refuses
absolute paths, `..` and writing through a symlink), runs this check there, and only then moves
the two trees into build/. The check reads the real files on disk, not the archive's entry names,
so a chain of symlinks is followed to where the system would actually go.

Rules:
- The folder holds exactly `EnviousWispr.app` and `dSYMs`, both real directories.
- Everything inside is a regular file, directory or symlink; no file has a second hard link.
- Every symlink is relative and resolves inside its own top-level tree.

Usage: python3 -I scripts/ci/check-release-handoff.py <unpacked-folder> | --self-test
Exit 0: safe. Exit 1: unsafe or unreadable (the reason is printed).
"""

import os
import stat
import sys
import tempfile

ROOTS = ("EnviousWispr.app", "dSYMs")


class Unsafe(Exception):
    pass


def check(folder: str) -> int:
    folder = os.path.realpath(folder)
    found = sorted(os.listdir(folder))
    if found != sorted(ROOTS):
        raise Unsafe(f"expected exactly {ROOTS}, found {found}")

    def stop(error: OSError) -> None:
        raise error

    count = 0
    for name in ROOTS:
        root = os.path.join(folder, name)
        if not stat.S_ISDIR(os.lstat(root).st_mode):
            raise Unsafe(f"{name} is not a real directory")
        for parent, directories, files in os.walk(root, onerror=stop):
            for entry in directories + files:
                count += 1
                path = os.path.join(parent, entry)
                shown = os.path.relpath(path, folder)
                info = os.lstat(path)
                if stat.S_ISLNK(info.st_mode):
                    target = os.readlink(path)
                    if os.path.isabs(target):
                        raise Unsafe(f"symlink {shown!r} has absolute target {target!r}")
                    real = os.path.realpath(path)
                    if real != root and not real.startswith(root + os.sep):
                        raise Unsafe(f"symlink {shown!r} -> {target!r} leaves {name}")
                elif stat.S_ISREG(info.st_mode):
                    if info.st_nlink != 1:
                        raise Unsafe(f"{shown!r} has {info.st_nlink} hard links")
                elif not stat.S_ISDIR(info.st_mode):
                    raise Unsafe(f"{shown!r} is not a file, directory or symlink")
    return count


def self_test() -> int:
    contents = "EnviousWispr.app/Contents"

    def link(target: str, path: str):
        return lambda base: os.symlink(target, os.path.join(base, path))

    def chain(base: str) -> None:
        # Each link looks contained by name alone; the last one really leaves the folder.
        os.symlink("..", os.path.join(base, contents, "back"))
        os.symlink("back/..", os.path.join(base, contents, "escape"))
        os.symlink("escape/../outside.txt", os.path.join(base, contents, "profile"))

    def framework(base: str) -> None:
        os.makedirs(os.path.join(base, contents, "F.framework/Versions/B/Headers"))
        os.symlink("B", os.path.join(base, contents, "F.framework/Versions/Current"))
        os.symlink("Versions/Current/Headers", os.path.join(base, contents, "F.framework/Headers"))

    cases = [
        ("plain app", True, lambda base: None),
        ("framework links", True, framework),
        ("chained links", False, chain),
        ("absolute link", False, link("/etc/passwd", f"{contents}/abs")),
        ("link into the other tree", False, link("../../dSYMs", f"{contents}/esc")),
        ("dangling link outside", False, link("../../../nothing", f"{contents}/gone")),
        ("hard link", False, lambda base: os.link(
            os.path.join(base, "dSYMs/f"), os.path.join(base, contents, "hard"))),
        ("named pipe", False, lambda base: os.mkfifo(os.path.join(base, contents, "pipe"))),
        ("extra top-level entry", False, lambda base: os.mkdir(os.path.join(base, "extra"))),
        ("missing dSYMs", False, lambda base: os.rename(
            os.path.join(base, "dSYMs"), os.path.join(base, contents, "dSYMs"))),
    ]
    failures = 0
    for label, want_safe, change in cases:
        with tempfile.TemporaryDirectory() as outer:
            base = os.path.join(outer, "unpacked")
            os.makedirs(os.path.join(base, contents))
            os.mkdir(os.path.join(base, "dSYMs"))
            for path in (os.path.join(base, "dSYMs/f"), os.path.join(outer, "outside.txt")):
                with open(path, "w", encoding="utf-8") as handle:
                    handle.write("x")
            change(base)
            try:
                check(base)
                safe, reason = True, "accepted"
            except Unsafe as error:
                safe, reason = False, str(error)
        good = safe == want_safe
        failures += not good
        print(f"{'PASS' if good else 'FAIL'} {label}: {reason}")
    print(f"==> release-handoff self-test: {len(cases)} cases, {failures} failed")
    return 1 if failures else 0


def main() -> int:
    if len(sys.argv) != 2:
        print("usage: check-release-handoff.py <unpacked-folder> | --self-test")
        return 1
    if sys.argv[1] == "--self-test":
        return self_test()
    try:
        count = check(sys.argv[1])
    except (Unsafe, OSError) as error:
        print(f"::error::release handoff rejected: {error}")
        return 1
    print(f"==> release handoff safe: {count} entries under {', '.join(ROOTS)}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
