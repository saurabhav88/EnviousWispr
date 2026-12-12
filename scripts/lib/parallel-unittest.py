#!/usr/bin/env python3
"""Run the cases of Python unittest files side by side, one process per case.

Usage:
  parallel-unittest.py [--jobs N] FILE [FILE ...]
  parallel-unittest.py --self-test

Why: the runner's own self-tests (`scripts/xcode-test.sh --self-test`) ran their
files one after another, each case spawning real shell runners in private
fixtures. That took about 2.5 minutes of every push preflight and cloud quick
check while the Mac sat mostly idle. Each case already builds its own temporary
folder, so this runs the CASES in parallel.

Contract, so a parallel run can never report more than the serial one:
- Cases are listed by importing each FILE in a child process (never here), the
  same loader `unittest.main()` uses. A file that lists no case fails.
- Each case runs as `python3 FILE <Class.case>` from the caller's folder, so the
  file's own `__main__` (and any argument parsing it does) runs as before.
- A case passes only when its process exits 0 AND reports exactly one test run
  (`Ran 1 test`). Anything else is a failure, printed in full.
- Exit 0 all passed; 1 any case failed; 2 usage or nothing listed.
"""
import argparse
import os
import re
import subprocess
import sys
import tempfile
import time
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path

LIST_CHILD = r"""
import importlib.util, sys, unittest
import os
path = sys.argv[1]
sys.argv = [path]
# As `python3 FILE` would: the file's own folder first on the import path.
sys.path[0] = os.path.dirname(os.path.abspath(path))
spec = importlib.util.spec_from_file_location("ew_parallel_listed", path)
module = importlib.util.module_from_spec(spec)
spec.loader.exec_module(module)
def walk(suite):
    for test in suite:
        if isinstance(test, unittest.TestSuite):
            yield from walk(test)
        else:
            yield test
for test in walk(unittest.defaultTestLoader.loadTestsFromModule(module)):
    name = test.id()
    if not name.startswith("ew_parallel_listed."):
        raise SystemExit("unexpected test id: " + name)
    print(name[len("ew_parallel_listed."):])
"""

RAN_ONE = re.compile(r"^Ran 1 test in ", re.M)


def list_cases(path: Path) -> list[str]:
    done = subprocess.run([sys.executable, "-c", LIST_CHILD, str(path)],
                          capture_output=True, text=True)
    if done.returncode != 0:
        sys.stderr.write(done.stdout + done.stderr)
        raise SystemExit(f"parallel-unittest: could not list the cases of {path} (exit {done.returncode})")
    return [line for line in done.stdout.splitlines() if line.strip()]


def run_case(path: Path, case: str) -> tuple[str, bool, str, float]:
    started = time.monotonic()
    done = subprocess.run([sys.executable, str(path), case],
                          stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True)
    output = done.stdout
    ok = done.returncode == 0 and len(RAN_ONE.findall(output)) == 1
    return case, ok, f"exit {done.returncode}\n{output}", time.monotonic() - started


def run(files: list[Path], jobs: int) -> int:
    started = time.monotonic()
    work = []
    for path in files:
        cases = list_cases(path)
        if not cases:
            print(f"parallel-unittest: {path} lists no test case", file=sys.stderr)
            return 2
        work += [(path, case) for case in cases]
    with ThreadPoolExecutor(max_workers=jobs) as pool:
        results = list(pool.map(lambda item: (item[0], *run_case(*item)), work))
    failed = [r for r in results if not r[2]]
    for path, case, _, output, _ in failed:
        print(f"==> FAIL {path.name} {case} ({output.splitlines()[0]})")
        print(output)
    for path in files:
        mine = [r for r in results if r[0] == path]
        bad = sum(1 for r in mine if not r[2])
        print(f"==> {path.name}: {len(mine)} cases, {bad} failed")
    print(f"==> parallel-unittest: {len(results)} cases in {len(files)} file(s), "
          f"{len(failed)} failed, {time.monotonic() - started:.0f}s with {jobs} jobs")
    return 1 if failed else 0


def self_test() -> int:
    checks = []

    def check(name: str, got, want) -> None:
        checks.append(got == want)
        print(f"  {'ok  ' if got == want else 'FAIL'} {name} (got {got!r}, want {want!r})")

    with tempfile.TemporaryDirectory(prefix="ew-parallel-unittest-") as tmp:
        root = Path(tmp)

        def write(name: str, body: str) -> Path:
            path = root / name
            path.write_text("import sys, unittest\n" + body +
                            "\nif __name__ == '__main__':\n    unittest.main()\n")
            return path

        good = write("good.py", "class A(unittest.TestCase):\n"
                                "    def test_one(self): pass\n"
                                "    def test_two(self): pass\n"
                                "class B(unittest.TestCase):\n"
                                "    @unittest.skip('x')\n    def test_skip(self): pass\n")
        bad = write("bad.py", "class A(unittest.TestCase):\n"
                              "    def test_pass(self): pass\n"
                              "    def test_fail(self): self.fail('boom')\n")
        error = write("error.py", "class A(unittest.TestCase):\n"
                                  "    def test_error(self): raise RuntimeError('x')\n")
        empty = write("empty.py", "")
        # A file whose __main__ ignores the case name and runs everything: two tests
        # run per process, so no case may pass on that output.
        greedy = root / "greedy.py"
        greedy.write_text("import unittest\nclass A(unittest.TestCase):\n"
                          "    def test_a(self): pass\n    def test_b(self): pass\n"
                          "if __name__ == '__main__':\n    unittest.main(argv=['x'])\n")
        # A file that parses its own arguments first, as xcode-test-self-test.py does.
        parsed = write("parsed.py", "import argparse\nP = argparse.ArgumentParser()\n"
                                    "P.add_argument('--runner', default='x')\n"
                                    "ARGS, UNIT = P.parse_known_args()\n"
                                    "class A(unittest.TestCase):\n"
                                    "    def test_one(self): pass\n")
        parsed.write_text(parsed.read_text().replace("unittest.main()", "unittest.main(argv=[__file__, *UNIT])"))

        def code(*files: Path) -> int:
            return subprocess.run([sys.executable, __file__, "--jobs", "3", *map(str, files)],
                                  capture_output=True, text=True).returncode

        check("listing finds every case, skipped included", sorted(list_cases(good)),
              ["A.test_one", "A.test_two", "B.test_skip"])
        check("all passing (a skip passes) exits 0", code(good), 0)
        check("one failing case exits 1", code(good, bad), 1)
        check("an erroring case exits 1", code(error), 1)
        check("a file with no case exits 2", code(empty), 2)
        check("a process that runs more than its one case fails", code(greedy), 1)
        check("a file that parses its own arguments still runs one case", code(parsed), 0)
        check("a missing file is refused", code(root / "missing.py"), 1)
    passed = all(checks)
    print(f"==> parallel-unittest self-test: {sum(checks)}/{len(checks)} {'PASS' if passed else 'FAIL'}")
    return 0 if passed else 1


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("--jobs", type=int, default=min(os.cpu_count() or 2, 8))
    parser.add_argument("--self-test", action="store_true")
    parser.add_argument("files", nargs="*", type=Path)
    args = parser.parse_args()
    if args.self_test:
        return self_test()
    if not args.files or args.jobs < 1:
        parser.print_usage(sys.stderr)
        return 2
    return run([p.resolve() for p in args.files], args.jobs)


if __name__ == "__main__":
    sys.exit(main())
