#!/usr/bin/env python3
"""Answer a repeated scripts/xcode-test.sh request from its saved result, and explain a failed run.

  run-memory.py lookup --state FILE --root DIR --lane NAME -- RUNNER-ARGS...
      exit 0 = run the tests, 3 = answered with a saved pass, 65 = with a saved test failure
  run-memory.py record --state FILE --host HOST --run-exit RC [--lane-dir DIR | --remote-file FILE]
  run-memory.py summarize --root DIR --label NAME --log FILE --bundle DIR --started EPOCH --run-exit RC --out FILE

Every rerun of unchanged code costs minutes and gives the same answer, so a filtered
Debug run that finished is remembered for 24 hours in `test-results/` beside the
test-run log. The key is the WHOLE working tree (tests read scripts/, website/, docs/
and more, so a shorter path list would answer wrongly), the ignored files under the
compiled roots, the filters, the lane and the Xcode build; not the worktree, so a lead
gets a writer's answer for identical files. A full run is never remembered here: only
this checkout's own validation receipt can answer it.

Whatever is not known to be safe runs: `request` accepts a closed list of options and no
EW_/TEST_RUNNER_ setting, and `record` keeps only a complete pass or a complete list of
failed tests. Known limits: a test that depends on the date, installed models or apps, or
machine load can change its answer within the 24 hours; `--rerun-reason` always runs.
A failure in this file prints one warning and the tests run.
"""

import argparse
from datetime import datetime, timezone
import hashlib
import importlib.util
import json
import os
from pathlib import Path
import platform
import re
import shlex
import subprocess
import sys
import tempfile
import time

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE))
import remote_ship  # noqa: E402

MAX_AGE = 24 * 3600
SAVED_PASS, TEST_FAILURE = 3, 65  # 65 is xcodebuild's own exit for failed tests
IGNORED_INPUT_ROOTS = ("Sources", "Tests", "Vendor")
SESSION_VARS = ("CLAUDE_CODE_SESSION_ID", "CODEX_THREAD_ID", "CODEX_SESSION_ID", "ANTIGRAVITY_CONVERSATION_ID")
ACCEPTED = ("Passed", "Skipped", "Expected Failure")  # lane-verdict.sh EW_LANE_ACCEPTED_RESULTS
MESSAGE_LIMIT = 2000
# Compiler, linker and tool errors, and Swift Testing's own issue lines. Anchored at the
# line start: a build log also quotes source lines that contain "error:".
LOG_PROBLEM = re.compile(r"^(?:/\S.*?:\d+(?::\d+)?: (?:fatal )?error: |(?:[\w.+-]+: )?(?:fatal )?error: "
                         r"|✘ .* recorded an issue ).*$", re.M)


def load(name):
    spec = importlib.util.spec_from_file_location(name.replace("-", "_"), HERE / f"{name}.py")
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


def request(args):
    """(filters, host, rerun reason, may a saved result answer this?)"""
    values, filters, other = {"--host": "auto", "--rerun-reason": "", "--configuration": "Debug"}, set(), []
    left = iter(args)
    for option in left:
        if option == "--filter":
            filters.add(next(left))
        elif option in values:
            values[option] = next(left)
        elif not (option == "--serial" and "--filter" in args):  # a filtered run is always serial
            other.append(option)
    # Every other option (--real-boundary, Release, a chosen output folder, one added later)
    # and every setting that can steer a test (writers of exports and baselines) must run.
    safe = (not other and values["--configuration"] == "Debug" and not os.environ.get("CI")
            and not os.environ.get("DERIVED_DATA_PATH") and not load("remote-lane").env_blockers())
    return sorted(filters), values["--host"], values["--rerun-reason"], safe


def identity(root, filters, lane):
    """(working tree id, key). No key when a hidden git flag can hide an edit from the tree id."""
    tree = remote_ship.dev_snapshot_tree(root)
    flags = filter(None, remote_ship.git(root, "ls-files", "-v", "-z").split("\0"))
    if any(entry[0].islower() or entry[0] == "S" for entry in flags):
        return tree, None
    ignored = []
    for name in filter(None, remote_ship.git(root, "ls-files", "--others", "--ignored", "--exclude-standard", "-z",
                                             "--", *IGNORED_INPUT_ROOTS).split("\0")):
        info = os.lstat(Path(root) / name)
        ignored.append([name, info.st_size, info.st_mtime_ns])
    parts = [1, tree, sorted(ignored), filters, lane, load("validation-receipt").toolchain()]
    return tree, hashlib.sha256(json.dumps(parts).encode()).hexdigest()


def fresh(ended):
    return 0 <= time.time() - ended <= MAX_AGE


def folder():
    return load("test-run-log").default_path().parent / "test-results"


def saved_result(key, host):
    entries = [json.loads(path.read_text()) for path in folder().glob(f"{key}.*.json")]
    entries = [e for e in entries if fresh(e["ended"]) and (e["host"] != "local" or e["macos"] == platform.version())]
    # A pass beside a failure of the same code is a flaky test or a difference between Macs.
    if len({e["verdict"] for e in entries}) > 1:
        print("==> run memory: saved results for exactly this code disagree, so the tests run")
        return None
    # Without --host the runner may pick any Mac, so any Mac's result answers and is named;
    # a request that names a Mac (or `local`) is answered only by that Mac's own result.
    entries = [e for e in entries if host in ("auto", e["host"])]
    return max(entries, key=lambda e: e["ended"], default=None)


def receipt_result(root, host):
    """This checkout's receipt as an answer to a full run, while it is still valid for these files."""
    owner = load("validation-receipt")
    if not owner.receipt_path(root).exists():
        return None
    data = json.loads(owner.receipt_path(root).read_text())
    try:
        now = owner.capture(root)
    except owner.Ineligible:
        return None
    if data.get("tree") != now["tree"] or data.get("toolchain") != now["toolchain"]:
        return None
    owner.validate(data, root=root)
    ended = datetime.strptime(data["utc"], "%Y-%m-%dT%H:%M:%SZ").replace(tzinfo=timezone.utc).timestamp()
    ran_on = data.get("tested_on", "local")
    if "flaky_cases" in data or not fresh(ended) or host not in ("auto", ran_on):
        return None
    return {"verdict": "PASS", "tests": data["executed_tests"], "ended": ended, "host": ran_on,
            "log": data["result_bundle"], "failures": [], "receipt": str(owner.receipt_path(root))}


def show_failures(failures):
    for item in failures:
        print(f"FAIL {item['test']}")
        print("     " + f"{item['at']}: {item['message']}".replace("\n", "\n     "))


def show(entry, root, args):
    where = "this Mac" if entry["host"] == "local" else entry["host"]
    when = time.strftime("%Y-%m-%d %H:%M:%S", time.localtime(entry["ended"]))
    print("==> not run again: these tests already finished on exactly this code")
    show_failures(entry["failures"])
    print(f"==> Debug lane verdict: {entry['verdict']} (saved result): {entry['tests']} tests, {when}, on {where}")
    print(f"==> log: {entry['log']}" + ("" if Path(entry["log"]).exists() else " (already cleaned up)"))
    if "receipt" in entry:
        print(f"==> validation receipt: still valid for this tree, kept ({entry['receipt']})")
    print("==> to run them anyway: "
          + shlex.join([f"{root}/scripts/xcode-test.sh", "--rerun-reason", "why a new run is needed", *args]), flush=True)


def lookup(opts):
    filters, host, reason, safe = request(opts.args)
    state = {"filters": filters, "worktree": opts.root, "lane": opts.lane, "rerun_reason": reason or None,
             "session": next((os.environ[k] for k in SESSION_VARS if os.environ.get(k)), None),
             "content_tree": None, "key": None, "reused": False}
    entry = None
    try:
        state["content_tree"], key = identity(opts.root, filters, opts.lane)
        state["key"] = key if safe and filters else None
        if safe and key and not reason:
            entry = saved_result(key, host) if filters else receipt_result(opts.root, host)
        if entry:
            show(entry, opts.root, opts.args)
            state["reused"] = True
    finally:
        Path(opts.state).write_text(json.dumps(state))
    if not entry:
        return 0
    return SAVED_PASS if entry["verdict"] == "PASS" else TEST_FAILURE


def record(opts):
    state = json.loads(Path(opts.state).read_text())
    if not state["key"] or state["reused"] or opts.run_exit not in (0, TEST_FAILURE):
        return 0
    lane = opts.lane_dir
    if opts.remote_file:  # a backup Mac tested the shipped copy, not these files
        shipped, lane = load("test-run-log").remote_note(opts.remote_file)
        unchanged = shipped == state["content_tree"]
    if not lane or not (Path(lane) / "run-result.json").exists() or (Path(lane) / "retry.json").exists():
        return 0
    result = json.loads((Path(lane) / "run-result.json").read_text())
    if result["outcome"] != ("pass" if opts.run_exit == 0 else "tests") or result["tests"] < 1:
        return 0
    if not opts.remote_file:
        unchanged = identity(state["worktree"], state["filters"], state["lane"])[1] == state["key"]
    if not unchanged:
        print("==> run memory: result not saved, because files changed during the run")
        return 0
    verdict = "PASS" if opts.run_exit == 0 else "FAIL"
    entry = {"verdict": verdict, "tests": result["tests"], "failures": result["failures"], "ended": time.time(),
             "host": opts.host, "macos": platform.version(), "log": str(Path(lane) / Path(result["log"]).name)}
    store = folder()
    store.mkdir(parents=True, exist_ok=True)
    for old in store.glob("*.json"):
        if time.time() - old.stat().st_mtime > MAX_AGE:
            old.unlink(missing_ok=True)
    fd, tmp = tempfile.mkstemp(prefix=".result.", dir=str(store))
    with os.fdopen(fd, "w") as out:
        json.dump(entry, out)
    os.replace(tmp, store / f"{state['key']}.{opts.host}.{verdict}.json")
    return 0


def failed_tests(bundle, root):
    """Every refused test case with each of its messages, and whether the list is complete."""
    out = subprocess.run(["xcrun", "xcresulttool", "get", "test-results", "tests", "--path", bundle],
                         check=True, capture_output=True, text=True, timeout=300).stdout
    found, complete = [], True

    def messages(node, row=""):
        for child in node.get("children") or []:
            if child.get("nodeType") == "Failure Message":
                spot = child.get("sourceLocation") or {}
                path = str(spot.get("filePath", "unknown file")).removeprefix(f"{root}/")
                yield f"{path}:{spot.get('lineNumber', '?')}", row + str(child.get("name"))
            else:
                yield from messages(child, f"[{child.get('name')}] " if child.get("nodeType") == "Arguments" else row)

    def walk(node, target=""):
        nonlocal complete
        if node.get("nodeType") == "Unit test bundle":
            target = f"{node.get('name')}/"
        if node.get("nodeType") != "Test Case":
            for child in node.get("children") or []:
                walk(child, target)
        elif node.get("result") not in ACCEPTED:
            for at, message in list(messages(node)) or [("unknown file:?", "no message in the result bundle")]:
                # After a crash the bundle can miss tests that never ran.
                complete = complete and node.get("result") == "Failed" and not message.startswith("Test crashed")
                if len(message) > MESSAGE_LIMIT:
                    message = message[:MESSAGE_LIMIT] + " ... (cut here; the rest is in the log)"
                found.append({"test": target + str(node.get("nodeIdentifier") or node.get("name")),
                              "at": at, "message": message})

    for node in json.loads(out).get("testNodes") or []:
        walk(node)
    return found, complete


def summarize(opts):
    log = Path(opts.log)
    text = log.read_text(errors="replace") if log.exists() else ""
    began = re.search(r"^Test Suite '.*' started at (\d{4}-\d\d-\d\d \d\d:\d\d:\d\d)", text, re.M)
    timed = re.findall(r"Test run with \d+ tests?\b.* after ([\d.]+) seconds", text)
    result = {"outcome": "pass", "failures": [], "log": opts.log,
              "tests": sum(map(int, re.findall(r"Test run with (\d+) test", text))),
              "test_seconds": round(sum(map(float, timed)), 1) if timed else None,
              "build_seconds": max(0, round(time.mktime(time.strptime(began[1], "%Y-%m-%d %H:%M:%S")) - opts.started))
              if began else None}
    if opts.run_exit != 0:
        result["outcome"] = "other"
        try:
            result["failures"], complete = failed_tests(opts.bundle, opts.root)
            if result["failures"] and complete:
                result["outcome"] = "tests"
        except Exception as error:  # a build failure can leave no readable bundle: the log still answers
            print(f"==> {opts.label}: no test results could be read ({type(error).__name__})")
        if result["failures"]:
            print(f"==> {opts.label}: {len({f['test'] for f in result['failures']})} failing test(s)")
            show_failures(result["failures"])
        else:
            problems = list(dict.fromkeys(LOG_PROBLEM.findall(text)))
            print(f"==> {opts.label}: no failing test in the result bundle; {len(problems)} error line(s) in the log")
            for line in problems:
                print(line)
        print(f"==> {opts.label} verdict: FAIL", flush=True)
    Path(opts.out).write_text(json.dumps(result))
    return 0


def main(argv):
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    sub = parser.add_subparsers(dest="command", required=True)
    for run, names in ((lookup, ("state", "root", "lane")), (record, ("state", "host", "run-exit")),
                       (summarize, ("root", "label", "log", "bundle", "started", "run-exit", "out"))):
        command = sub.add_parser(run.__name__)
        command.set_defaults(run=run)
        for name in names:
            command.add_argument(f"--{name}", required=True, type=int if name in ("run-exit", "started") else str)
        if run is record:
            command.add_argument("--lane-dir")
            command.add_argument("--remote-file")
        if run is lookup:
            command.add_argument("args", nargs="*")
    opts = parser.parse_args(argv)
    try:
        return opts.run(opts)
    except Exception as error:  # advice only: never stop a run or change its verdict
        print(f"WARNING: run memory {opts.command} failed, continuing without it: {error}", file=sys.stderr)
        return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
