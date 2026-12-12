#!/usr/bin/env python3
"""Remember a passed eval-package compile by its exact inputs (founder 2026-12-12).

scripts/ci/compile-eval-packages.sh compiles the eval runners against the checkout's
app packages. Every new worktree compiled them from zero (95 to 190 s) even when the
app code was the same as a compile that already passed. The compile is a pure function
of its inputs, so a full run may reuse the earlier PASS when every input is identical.

Inputs (the key): the committed trees of every path the compile reads (INPUT_PATHS),
the compiler the compile runs (path and version), the SDK and the machine architecture. An uncommitted, untracked or
ignored file under those paths gives no key, so such a tree always compiles. A key is recorded only
after the compile passed on this Mac.

Usage:
  eval-compile-cache.py key --root DIR       print the key, or nothing (exit 0) when none
  eval-compile-cache.py check KEY            exit 0 and print the recorded pass time if KEY passed
  eval-compile-cache.py record KEY           record KEY as passed now
Any read or git failure exits nonzero: the caller then compiles.
"""
import hashlib
import os
import shutil
import subprocess
import sys
from datetime import datetime, timezone
from pathlib import Path

# Everything the eval compile reads from this checkout. Remote packages are pinned by
# Package.resolved (and binary targets by checksum in Package.swift), both listed here.
INPUT_PATHS = (
    "Sources",
    "Package.swift",
    "Package.resolved",
    "scripts/eval/Package.swift",
    "scripts/eval/Package.runner-only-pins.json",
    "scripts/eval/apple_runner",
    "scripts/eval/alias_runner",
    "scripts/eval/prompt_render",
    "scripts/ci/compile-eval-packages.sh",
    "scripts/ci/seed-eval-package-pins.py",
    "scripts/lib/eval-compile-cache.py",
)
STORE = Path(os.environ.get("EW_EVAL_COMPILE_CACHE_DIR",
                            Path.home() / "Library/Caches/EnviousWispr/eval-compile-pass"))


def git(root: str, *args: str) -> str:
    return subprocess.run(["git", "-C", root, *args], check=True, capture_output=True,
                          text=True).stdout


def toolchain_identity() -> str:
    """The compiler the compile script runs (`swift` from PATH, as compile-eval-packages.sh
    calls it), its version, and the SDK SwiftPM builds against."""
    swift = shutil.which("swift")
    if swift is None:
        raise FileNotFoundError("no swift on PATH")
    def run(*cmd: str) -> str:
        done = subprocess.run(cmd, check=True, capture_output=True, text=True)
        return done.stdout + done.stderr
    return "\n".join((os.path.realpath(swift), run(swift, "--version"),
                      run("xcrun", "--show-sdk-path"), run("xcrun", "--show-sdk-version"),
                      os.environ.get("DEVELOPER_DIR", "")))


def key(root: str) -> str:
    # Uncommitted, untracked or ignored input: no key, so the run compiles. Ignored
    # `Package.resolved` files are SwiftPM's own resolution records (the compile seeds the
    # one it uses from the root pins) and `.DS_Store` is Finder's; neither is compiled.
    status = git(root, "status", "--porcelain", "--ignored", "--untracked-files=all", "--",
                 *INPUT_PATHS)
    for line in status.splitlines():
        if line.startswith("!! ") and Path(line[3:]).name in (".DS_Store", "Package.resolved"):
            continue
        return ""
    digest = hashlib.sha256()
    for path in INPUT_PATHS:
        # Fails nonzero when a listed path is missing: a renamed input must be listed again.
        digest.update(f"{path} {git(root, 'rev-parse', f'HEAD:{path}').strip()}\n".encode())
    version = os.environ.get("EW_EVAL_TOOLCHAIN_VERSION")  # self-test only: no xcrun on Linux
    if version is None:
        version = toolchain_identity()
    digest.update(version.encode())
    digest.update(os.uname().machine.encode())
    return digest.hexdigest()


def main(argv: list[str]) -> int:
    if len(argv) == 3 and argv[0] == "key" and argv[1] == "--root":
        print(key(argv[2]))
        return 0
    if len(argv) == 2 and argv[0] in ("check", "record") and len(argv[1]) == 64:
        entry = STORE / argv[1]
        if argv[0] == "check":
            if not entry.is_file():
                return 1
            print(entry.read_text().strip())
            return 0
        STORE.mkdir(parents=True, exist_ok=True)
        entry.write_text(datetime.now(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ") + "\n")
        return 0
    print(__doc__, file=sys.stderr)
    return 2


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
