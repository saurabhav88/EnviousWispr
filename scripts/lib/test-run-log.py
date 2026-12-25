#!/usr/bin/env python3
"""One line per scripts/xcode-test.sh run, for the busy-Mac routing decision (#5106).

  test-run-log.py host-line --kind KIND            print the run-host line for this Mac
  test-run-log.py record --run-id ID --kind KIND --host HOST --started EPOCH --exit RC
                         [--lane-dir DIR | --remote-file FILE] [--receipt FILE]
  test-run-log.py --self-test

`record` appends one JSON object to
~/Library/Application Support/EnviousWispr-dev/test-runs.jsonl (outside every
checkout; EW_TEST_RUN_LOG overrides the path) and drops lines older than 14 days,
both under one flock. Unknown values are null. --lane-dir is a local run's log
folder: its run-host.txt holds the execution host's `==> run host:` line and its
retry.json the accepted retry, if any; files older than --started are ignored.
--remote-file is what remote-lane.py noted for a backup Mac run: the shipped tree
and, once fetched, the results folder whose lane/ copy is read the same way.
--queue-wait is the seconds this run waited in THIS Mac's queue for a slot (local or a
backup Mac's dispatch slot), as the queue helper measured it. A backup Mac's own queue
wait, when that Mac is busy with its own runs, is not included: it shows in the run's
streamed output as that Mac's `==> phase local CI queue wait:` line.
--state is run-memory.py's note about the request: filters, content tree, worktree, session
and rerun reason. Its `reused` marks a request answered from a saved result: nothing ran, so
its kind and outcome are both "reused", never one of the kinds a statistic counts as a run.
--receipt is a local run's validation receipt: its tree is recorded only when it
was written during this run. Recording is advice only: every failure prints a warning and exits 0, so
it can never change a test run's result. Routing itself is not built: the
follow-up issue compares these lines first.
"""

import argparse
import fcntl
import json
import math
import os
from pathlib import Path
import re
import socket
import subprocess
import sys
import tempfile
import time

KEEP_SECONDS = 14 * 24 * 3600
HOST_LINE = re.compile(r"^==> run host: (\S+) load1=(\S+) ncpu=(\S+) kind=(\S+)\s*$")



def parse_queue_wait(text):
    """The queue helper's slot wait in seconds, or None when the value is missing or
    unusable. A bad value never costs the run its record."""
    try:
        value = float(text)
    except ValueError:
        return None
    return round(value, 1) if math.isfinite(value) and value >= 0 else None

def default_path():
    override = os.environ.get("EW_TEST_RUN_LOG")
    if override:
        return Path(override)
    return Path.home() / "Library/Application Support/EnviousWispr-dev/test-runs.jsonl"


def load1():
    try:
        return round(os.getloadavg()[0], 2)
    except OSError:
        return None


def host_name():
    """The Bonjour name (unique per Mac on a network); the socket name can be a bare `Mac`."""
    try:
        name = subprocess.run(["/usr/sbin/scutil", "--get", "LocalHostName"], capture_output=True,
                              text=True, timeout=5).stdout.strip()
    except (OSError, subprocess.SubprocessError):
        name = ""
    return (name or socket.gethostname().split(".")[0] or "unknown").replace(" ", "-")


def host_line(kind):
    load = load1()
    return (f"==> run host: {host_name()} "
            f"load1={'null' if load is None else f'{load:.2f}'} ncpu={os.cpu_count() or 'null'} kind={kind}")


def outcome(rc):
    return {0: "pass", 5: "hung", 2: "setup error", 4: "setup error"}.get(rc, "fail")


def number(text, kind):
    if text in (None, "", "null"):
        return None
    try:
        return kind(text)
    except ValueError:
        return None


def current(path, started):
    """The file, when it exists and was written during this run."""
    try:
        return path if path.stat().st_mtime >= (started or 0) else None
    except OSError:
        return None


def execution_sample(lane_dir, started=None):
    """(host, load1, ncpu) from the lane's run-host.txt, else Nones."""
    if not lane_dir or not current(Path(lane_dir) / "run-host.txt", started):
        return None, None, None
    try:
        lines = (Path(lane_dir) / "run-host.txt").read_text(errors="replace").splitlines()
    except OSError:
        return None, None, None
    for line in reversed(lines):
        match = HOST_LINE.match(line.strip())
        if match:
            return match.group(1), number(match.group(2), float), number(match.group(3), int)
    return None, None, None


def record(path, entry, now=None):
    now = time.time() if now is None else now
    path.parent.mkdir(parents=True, exist_ok=True)
    # The lock lives in its own file: the log itself is replaced, and a writer
    # waiting on the old inode would otherwise rewrite stale content.
    with open(path.parent / (path.name + ".lock"), "a") as lock:
        fcntl.flock(lock, fcntl.LOCK_EX)
        kept = []
        existing = path.read_text().splitlines() if path.exists() else []
        for line in existing:
            try:
                if now - float(json.loads(line).get("ended", 0)) <= KEEP_SECONDS:
                    kept.append(line)
            except (ValueError, AttributeError, TypeError):
                continue  # a damaged line is dropped, never fatal
        kept.append(json.dumps(entry, sort_keys=True))
        fd, tmp = tempfile.mkstemp(prefix=".test-runs.", dir=str(path.parent))
        with os.fdopen(fd, "w") as out:
            out.write("\n".join(kept) + "\n")
        os.replace(tmp, path)
    return entry


def flaky_count(lane_dir, started=None):
    if not lane_dir or not current(Path(lane_dir) / "retry.json", started):
        return 0
    try:
        record = json.loads((Path(lane_dir) / "retry.json").read_text())
    except (OSError, ValueError, TypeError):
        return 0
    return len(record.get("cases") or []) if record.get("accepted") is True else 0


def receipt_tree(receipt, started):
    try:
        if not receipt or (started and Path(receipt).stat().st_mtime < started):
            return None
        tree = json.loads(Path(receipt).read_text()).get("tree")
    except (OSError, ValueError, AttributeError):
        return None
    return tree if isinstance(tree, str) and len(tree) == 40 else None


def remote_note(path):
    try:
        note = json.loads(Path(path).read_text())
    except (OSError, ValueError, TypeError):
        return None, None
    if not isinstance(note, dict):
        return None, None
    tree = note.get("tree") if isinstance(note.get("tree"), str) and len(note["tree"]) == 40 else None
    lane = str(Path(note["results"]) / "lane") if isinstance(note.get("results"), str) else None
    return tree, lane


def read_object(path):
    try:
        data = json.loads(Path(path).read_text()) if path else None
    except (OSError, ValueError):
        return {}
    return data if isinstance(data, dict) else {}


def build_entry(opts, now=None):
    now = time.time() if now is None else now
    if opts.remote_file:
        tree, lane = remote_note(opts.remote_file)
    else:
        tree, lane = receipt_tree(opts.receipt, opts.started), opts.lane_dir
    host, load, ncpu = execution_sample(lane, opts.started)
    asked = read_object(opts.state)
    result = read_object(lane and current(Path(lane) / "run-result.json", opts.started))
    reused = asked.get("reused") is True
    return {
        **{key: asked.get(key) for key in ("filters", "content_tree", "worktree", "session", "rerun_reason")},
        **{key: result.get(key) for key in ("build_seconds", "test_seconds")}, "reused": reused,
        "run_id": opts.run_id, "tree": tree, "kind": "reused" if reused else opts.kind,
        "host": opts.host, "execution_host": host, "load1": load, "ncpu": ncpu,
        "elapsed_seconds": round(now - opts.started, 1) if opts.started else None,
        "queue_wait_seconds": opts.queue_wait,
        "outcome": "reused" if reused else outcome(opts.exit), "exit": opts.exit,
        "flaky_retried": flaky_count(lane, opts.started), "ended": round(now, 1),
    }


def self_test():
    failures = []
    with tempfile.TemporaryDirectory(prefix="ew-test-run-log-") as name:
        base = Path(name)
        path = base / "sub/test-runs.jsonl"
        path.parent.mkdir(parents=True)
        old = {"run_id": "old", "ended": time.time() - KEEP_SECONDS - 60}
        path.write_text(json.dumps(old) + "\nnot json\n")
        lane = base / "lane"
        lane.mkdir()
        (lane / "run-host.txt").write_text("==> run host: m5max load1=3.25 ncpu=18 kind=full\n")
        (lane / "retry.json").write_text(json.dumps({"accepted": True, "cases": [{"identity": "a"}]}))
        started = time.time() - 100
        receipt = base / "receipt.json"
        receipt.write_text(json.dumps({"tree": "a" * 40}))
        parser = parse_args_parser()
        opts = parser.parse_args(["record", "--run-id", "r1", "--kind", "full", "--host", "m5max",
                                  "--started", str(started), "--exit", "0", "--lane-dir", str(lane),
                                  "--receipt", str(receipt)])
        record(path, build_entry(opts))
        lines = [json.loads(line) for line in path.read_text().splitlines()]
        if [line["run_id"] for line in lines] != ["r1"]:
            failures.append(f"old and damaged lines not pruned: {lines}")
        entry = lines[-1]
        if (entry["load1"], entry["ncpu"], entry["execution_host"], entry["outcome"], entry["flaky_retried"],
                entry["tree"]) != (3.25, 18, "m5max", "pass", 1, "a" * 40):
            failures.append(f"entry fields wrong: {entry}")
        if not 99 <= entry["elapsed_seconds"] <= 120:
            failures.append(f"elapsed wrong: {entry['elapsed_seconds']}")
        if entry["queue_wait_seconds"] is not None:
            failures.append(f"queue wait without --queue-wait: {entry['queue_wait_seconds']}")
        opts_q = parser.parse_args(["record", "--run-id", "rq", "--kind", "full", "--host", "local",
                                    "--started", str(started), "--exit", "0", "--queue-wait", "42.04\n"])
        if build_entry(opts_q)["queue_wait_seconds"] != 42:
            failures.append("queue wait not recorded")
        # One argument with "=", as xcode-test.sh passes it, so a value starting
        # with a dash cannot be read as another option.
        for bad in ("", "abc", "nan", "inf", "-3", "-inf"):
            opts_b = parser.parse_args(["record", "--run-id", "rb", "--kind", "full", "--host", "local",
                                        "--started", str(started), "--exit", "0", f"--queue-wait={bad}"])
            if build_entry(opts_b)["queue_wait_seconds"] is not None:
                failures.append(f"bad queue wait {bad!r} was recorded")
        os.utime(receipt, (started - 50, started - 50))  # an older run's receipt names no tree
        (lane / "retry.json").write_text(json.dumps({"accepted": False, "cases": [{"identity": "a"}]}))
        opts = parser.parse_args(["record", "--run-id", "r2", "--kind", "full", "--host", "local",
                                  "--started", str(started), "--exit", "1", "--lane-dir", str(lane),
                                  "--receipt", str(receipt)])
        entry = build_entry(opts)
        if (entry["tree"], entry["flaky_retried"], entry["outcome"]) != (None, 0, "fail"):
            failures.append(f"stale receipt or refused retry counted: {entry}")
        opts = parser.parse_args(["record", "--run-id", "r3", "--kind", "filtered", "--host", "enviousm1",
                                  "--started", "", "--exit", "4", "--lane-dir", str(base / "missing")])
        record(path, build_entry(opts))
        entry = json.loads(path.read_text().splitlines()[-1])
        if (entry["load1"], entry["execution_host"], entry["elapsed_seconds"], entry["outcome"], entry["tree"]) \
                != (None, None, None, "setup error", None):
            failures.append(f"unknown fields not null: {entry}")
        # A backup Mac run: the shipped tree, and the fetched lane's own files only.
        results = base / "remote-results"
        (results / "lane").mkdir(parents=True)
        (results / "lane/run-host.txt").write_text("==> run host: enviousm1 load1=0.50 ncpu=8 kind=full\n")
        note = base / "note.json"
        note.write_text(json.dumps({"tree": "b" * 40, "results": str(results)}))
        opts = parser.parse_args(["record", "--run-id", "r5", "--kind", "full", "--host", "enviousm1",
                                  "--started", str(started), "--exit", "1", "--remote-file", str(note),
                                  "--receipt", str(receipt)])
        entry = build_entry(opts)
        if (entry["tree"], entry["execution_host"], entry["load1"]) != ("b" * 40, "enviousm1", 0.5):
            failures.append(f"remote note not used: {entry}")
        note.write_text(json.dumps({"tree": "b" * 40, "results": None}))  # setup failed before the fetch
        entry = build_entry(opts)
        if (entry["tree"], entry["execution_host"]) != ("b" * 40, None):
            failures.append(f"a remote setup failure borrowed a lane: {entry}")
        old_lane = base / "old-lane"
        old_lane.mkdir()
        (old_lane / "run-host.txt").write_text("==> run host: old load1=9.00 ncpu=8 kind=full\n")
        os.utime(old_lane / "run-host.txt", (started - 50, started - 50))
        opts = parser.parse_args(["record", "--run-id", "r6", "--kind", "full", "--host", "local",
                                  "--started", str(started), "--exit", "2", "--lane-dir", str(old_lane)])
        if build_entry(opts)["execution_host"] is not None:
            failures.append("an older run's host line was used")
        if not HOST_LINE.match(host_line("full")):
            failures.append(f"host line does not parse: {host_line('full')}")
        os.environ["EW_TEST_RUN_LOG"] = str(base / "blocked/test-runs.jsonl")
        (base / "blocked").write_text("a file where the folder should be")
        rc = main(["record", "--run-id", "r4", "--kind", "full", "--host", "h", "--started", "1", "--exit", "0"])
        if rc != 0:
            failures.append(f"a recording failure changed the exit status: {rc}")
    for line in failures:
        print("SELF-TEST FAIL: " + line, file=sys.stderr)
    print(f"==> test-run-log self-test: {'PASS' if not failures else 'FAIL'}")
    return 1 if failures else 0


def parse_args_parser():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    sub = parser.add_subparsers(dest="command", required=True)
    line = sub.add_parser("host-line")
    line.add_argument("--kind", required=True)
    rec = sub.add_parser("record")
    rec.add_argument("--run-id", required=True)
    rec.add_argument("--kind", required=True)
    rec.add_argument("--host", required=True)
    rec.add_argument("--started", type=lambda text: float(text) if text else None, default=None)
    rec.add_argument("--exit", type=int, required=True)
    rec.add_argument("--lane-dir")
    rec.add_argument("--remote-file")
    rec.add_argument("--receipt")
    rec.add_argument("--state")
    rec.add_argument("--queue-wait", type=parse_queue_wait, default=None)
    return parser


def main(argv):
    if argv == ["--self-test"]:
        return self_test()
    try:
        opts = parse_args_parser().parse_args(argv)
        if opts.command == "host-line":
            print(host_line(opts.kind))
            return 0
        record(default_path(), build_entry(opts))
    except (Exception, SystemExit) as error:  # advice only: never change the run's status
        print(f"WARNING: test-run log not written: {error}", file=sys.stderr)
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
