#!/usr/bin/env python3
"""scripts/ci/ci-metrics.py — one line of numbers per macOS CI job (#3019).

The #3013 receipts (Mac-minutes, cache outcome, compiler hit counts, phase
seconds) were assembled by hand from downloaded job logs. The macOS build jobs
(pr-check.yml build-and-test and cache-warm.yml's warm job, `--job cache-warm`;
not the advisory older-macOS launch) end with `ci-metrics.py emit`, which prints
one line

    EW-CI-METRICS {"job": ..., "family": ..., "phase_build_release_s": 359, ...}

and a Markdown table into $GITHUB_STEP_SUMMARY. `collect` pulls those lines
back out of the last N completed runs, adds each job's queue seconds from the
jobs API, and prints JSON lines: the input for the efficiency regrade.

emit reads:
  --metrics-file   the `phase_<name>_s=<int>` lines scripts/lib/ci-phase.sh
                   appended (one per wrapped phase)
  --log GLOB       phase logs to count compiler `Cache hit` / `Cache miss`
                   remarks in (repeatable); a log that does not exist is an
                   error, a glob that matches nothing is an error
  --set KEY=VALUE  values the workflow already knows (cache matched key, exact
                   hit, in-process validation outcome/seconds, restore and save
                   seconds); repeatable; VALUE may be empty
  --job, --family  identity

emit is advisory in the workflows (continue-on-error), so a nonzero exit here
never fails a lane; it does make a broken instrument visible in the step log
instead of printing a plausible line with holes. Unreadable inputs exit 1
AFTER printing whatever was collected, with `"errors": [...]` in the JSON.

collect needs `gh` authenticated with actions:read on the repository:
  ci-metrics.py collect --workflow pr-check.yml --runs 10 [--event pull_request]
  ci-metrics.py collect --workflow cache-warm.yml --runs 10 --event push
It prints every row it could read, then exits 1 if anything was unreadable: a
job log, a run's job list, a broken marker, or a runner label RUNNER_LABELS does
not know (#3729: it once reported zero Mac jobs after a runner rename, and
exited 0 with a log error on every row).

`--self-test` runs the fixture matrix and never touches GitHub.
"""
from __future__ import annotations

import argparse
import contextlib
import glob
import io
import json
import os
import re
import subprocess
import sys
import tempfile
from datetime import datetime, timezone
from unittest import mock

MARKER = "EW-CI-METRICS "
# Xcode's compilation-cache remarks. The job's own diagnostic line
# `==> Xcode cache: matched=<key> hit=false` must NOT count: it never carries
# the two words adjacent, and the regex requires exactly that adjacency.
# `Cache hit rate: 95%` is a summary, not an event: excluded by the lookahead.
HIT_RE = re.compile(r"\bcache hit\b(?![ \t]+(?:rate|ratio)\b)", re.IGNORECASE)
MISS_RE = re.compile(r"\bcache miss\b(?![ \t]+(?:rate|ratio)\b)", re.IGNORECASE)
PHASE_RE = re.compile(r"^phase_([A-Za-z0-9_]+)_s=(\d+)$")
# collect: every job that ran on a macOS runner counts toward Mac-minutes,
# including the advisory older-macOS launch and jobs that failed before their
# metrics step. Selected by runner LABEL, never by name, so a renamed or added
# macOS job cannot fall out of the accounting. A label in neither row is
# "unknown": collect reports it, and the self-test fails on any workflow in
# .github/workflows that uses one, so a new runner name is added here first.
RUNNER_LABELS = {
    "macos": re.compile(r"macos(-[0-9a-z.]+)*|xcode-\d+(\.\d+)*"),
    "linux": re.compile(r"ubuntu(-[0-9a-z.]+)*"),
}
METRICS_STEP = "CI metrics"
ANSI_RE = re.compile(r"\x1b\[[0-9;?]*[ -/]*[@-~]")
CACHE_SIZE_RE = re.compile(r"Cache Size: ~\d+ MB \((\d+) B\)")
CACHE_KEY_RE = re.compile(r"Cache restored from key: (\S+)")


def _ncpu() -> int | None:
    try:
        out = subprocess.run(["sysctl", "-n", "hw.ncpu"], capture_output=True, text=True, timeout=10)
        if out.returncode == 0 and out.stdout.strip().isdigit():
            return int(out.stdout.strip())
    except (OSError, subprocess.SubprocessError):
        pass
    return os.cpu_count()


def read_phases(path: str, errors: list) -> dict:
    phases: dict = {}
    try:
        with open(path, encoding="utf-8") as fh:
            for raw in fh:
                line = raw.strip()
                if not line:
                    continue
                m = PHASE_RE.match(line)
                if not m:
                    errors.append(f"metrics-file: unparseable line {line!r}")
                    continue
                key = f"phase_{m.group(1)}_s"
                # A phase wrapped twice (a retry) keeps the SUM, and says so.
                phases[key] = phases.get(key, 0) + int(m.group(2))
    except OSError as exc:
        errors.append(f"metrics-file: {exc}")
    return phases


def count_cache_remarks(patterns: list, errors: list) -> tuple:
    """(hits, misses, measured). `measured` is True only when at least one log
    was read AND nothing asked for was missing or unreadable: a partial count
    would otherwise be published as a measurement. Each file is counted once
    even when two patterns match it."""
    hits = misses = 0
    seen: set = set()
    complete = True
    for pattern in patterns:
        matches = sorted(glob.glob(pattern))
        if not matches:
            errors.append(f"log: no file matches {pattern!r}")
            complete = False
        for path in matches:
            canonical = os.path.realpath(path)
            if canonical in seen:
                continue
            seen.add(canonical)
            try:
                with open(path, encoding="utf-8", errors="replace") as fh:
                    for line in fh:
                        if HIT_RE.search(line):
                            hits += 1
                        elif MISS_RE.search(line):
                            misses += 1
            except OSError as exc:
                errors.append(f"log {path}: {exc}")
                complete = False
    if patterns and not seen:
        errors.append("log: no phase log could be read; hit/miss counts are not measurements")
    return hits, misses, bool(seen) and complete


def parse_sets(items: list, errors: list) -> dict:
    out: dict = {}
    for item in items:
        if "=" not in item:
            errors.append(f"--set expects KEY=VALUE, got {item!r}")
            continue
        key, value = item.split("=", 1)
        key = key.strip()
        if not re.fullmatch(r"[A-Za-z0-9_]+", key):
            errors.append(f"--set key must match [A-Za-z0-9_]+, got {key!r}")
            continue
        value = value.strip()
        if re.fullmatch(r"-?\d+", value):
            out[key] = int(value)
        elif value.lower() in ("true", "false"):
            out[key] = value.lower() == "true"
        else:
            out[key] = value
    return out


def build_record(args, env: dict) -> tuple:
    errors: list = []
    record = {
        "job": args.job,
        "family": args.family,
        "run_id": env.get("GITHUB_RUN_ID", ""),
        "run_attempt": env.get("GITHUB_RUN_ATTEMPT", ""),
        "sha": env.get("GITHUB_SHA", ""),
        "event": env.get("GITHUB_EVENT_NAME", ""),
        "ncpu": _ncpu(),
    }
    record.update(read_phases(args.metrics_file, errors))
    hits, misses, measured = count_cache_remarks(args.log, errors)
    if measured:
        record["compiler_cache_hits"] = hits
        record["compiler_cache_misses"] = misses
    record.update(parse_sets(args.set, errors))
    # Every phase is wrapped exactly once and none nests another (the
    # overlapped eval+tests pair was measured slower and removed, #3019), so
    # the total is a plain sum.
    phases = {k: v for k, v in record.items()
              if k.startswith("phase_") and k.endswith("_s") and type(v) is int}
    record["phases_total_s"] = sum(phases.values())
    if errors:
        record["errors"] = errors
    return record, errors


def summary_table(record: dict) -> str:
    rows = ["| metric | value |", "|---|---|"]
    for key in sorted(record):
        if key == "errors":
            continue
        rows.append(f"| `{key}` | {record[key]} |")
    for err in record.get("errors", []):
        rows.append(f"| error | {err} |")
    return "\n".join(rows) + "\n"


def cmd_emit(args) -> int:
    record, errors = build_record(args, os.environ)
    line = MARKER + json.dumps(record, sort_keys=True, separators=(",", ":"))
    print(line)
    summary = os.environ.get("GITHUB_STEP_SUMMARY")
    if summary:
        try:
            with open(summary, "a", encoding="utf-8") as fh:
                fh.write(f"### CI metrics: {record['job']}\n\n{summary_table(record)}\n")
        except OSError as exc:
            errors.append(f"step summary: {exc}")
            print(f"ci-metrics: could not write step summary: {exc}", file=sys.stderr)
    for err in errors:
        print(f"ci-metrics: {err}", file=sys.stderr)
    return 1 if errors else 0


# --- collect -----------------------------------------------------------------

def _gh_json(args: list):
    proc = subprocess.run(["gh", *args], capture_output=True, text=True, timeout=120)
    if proc.returncode != 0:
        raise RuntimeError(f"gh {' '.join(args[:3])}: {proc.stderr.strip()}")
    return json.loads(proc.stdout)


def _gh_text(args: list) -> str:
    proc = subprocess.run(["gh", *args], capture_output=True, text=True, timeout=300)
    if proc.returncode != 0:
        raise RuntimeError(f"gh {' '.join(args[:3])}: {proc.stderr.strip()}")
    return proc.stdout


def _job_log(repo: str, job_id) -> str:
    """One job's log without colour codes. Current `gh` refuses to print a log
    holding terminal escapes unless told to; an older one rejects that flag."""
    path = f"repos/{repo}/actions/jobs/{job_id}/logs"
    try:
        text = _gh_text(["api", path, "--allow-escape-sequences"])
    except RuntimeError as exc:
        if "unknown flag" not in str(exc):
            raise
        text = _gh_text(["api", path])
    return ANSI_RE.sub("", text)


def _iso(s: str) -> datetime:
    return datetime.fromisoformat(s.replace("Z", "+00:00")).astimezone(timezone.utc)


def extract_restore_facts(log_text: str) -> dict:
    """The archive size and key `actions/cache/restore` prints. Only the log has
    the ARCHIVE bytes; the in-job line carries the on-disk size, which is a
    different number and is never substituted for this one."""
    out: dict = {}
    m = CACHE_SIZE_RE.search(log_text)
    if m:
        out["cache_archive_bytes"] = int(m.group(1))
    m = CACHE_KEY_RE.search(log_text)
    if m:
        out["cache_restored_from_key"] = m.group(1)
    return out


def runner_class(labels) -> str:
    """"macos" if any label is a Mac runner, "linux" if every label is Linux,
    else "unknown" (no labels included)."""
    names = [str(label).lower() for label in labels or []]
    if any(RUNNER_LABELS["macos"].fullmatch(name) for name in names):
        return "macos"
    if names and all(RUNNER_LABELS["linux"].fullmatch(name) for name in names):
        return "linux"
    return "unknown"


def step_seconds(steps: list) -> dict:
    """Step name -> seconds, for the steps that ran. Repeated names are summed."""
    out: dict = {}
    for step in steps:
        if step.get("conclusion") != "skipped" and step.get("started_at") and step.get("completed_at"):
            seconds = int((_iso(step["completed_at"]) - _iso(step["started_at"])).total_seconds())
            out[step["name"]] = out.get(step["name"], 0) + seconds
    return out


def marker_problem(job: dict, records: list) -> str | None:
    """Why this job's metrics cannot be trusted, or None. No marker is expected
    when the job has no metrics step, or the step was skipped or cancelled, or
    the job was stopped before the step finished. Only a successful job must
    have every input: one that failed or was cancelled (a newer push cancels
    the older one) also reports inputs it never got to write."""
    stopped = job.get("conclusion") in ("cancelled", "timed_out")
    for rec in records:
        if rec.get("parse_error"):
            return f"marker: {rec['parse_error']}"
        if rec.get("errors") and job.get("conclusion") == "success":
            return f"emit: {rec['errors']}"
    if records:
        return None
    for step in job.get("steps") or []:
        if step.get("name") != METRICS_STEP or step.get("conclusion") in ("skipped", "cancelled"):
            continue
        if step.get("conclusion") is None and stopped:
            continue
        return f"the {METRICS_STEP} step ended {step.get('conclusion')} but the log has no marker"
    return None


def drop_rerun_copies(jobs: list) -> list:
    """"Re-run failed jobs" copies each job that already passed into the new
    attempt: new id, same runner and start time. It ran once, so the earliest
    attempt's record is kept."""
    seen, out = set(), []
    for job in sorted(jobs, key=lambda job: job.get("run_attempt") or 0):
        ran = (job.get("name"), job.get("runner_name"), job.get("started_at"))
        if job.get("runner_name") and ran in seen:
            continue
        seen.add(ran)
        out.append(job)
    return out


def unclassified_runner_lines(directory: str) -> list:
    """"file:line: value" for every workflow `runs-on:` whose runner
    RUNNER_LABELS cannot name. Expressions and lists are not plain labels, so
    they are reported too. Read as text: this runs before every push, on Macs
    whose Python has no YAML parser. A job that calls a reusable workflow has no
    `runs-on:`: one in this repo is scanned in its own file, one in another repo
    is not seen here, and `collect` reports its runner."""
    out = []
    for path in sorted(glob.glob(os.path.join(directory, "*.yml")) + glob.glob(os.path.join(directory, "*.yaml"))):
        with open(path, encoding="utf-8") as fh:
            for number, line in enumerate(fh, 1):
                match = re.search(r"""\bruns-on["']?\s*:(.*)""", re.sub(r"(^|\s)#.*", "", line.rstrip("\n")))
                if not match:
                    continue
                label = match.group(1).strip().strip("\"'")
                if not re.fullmatch(r"[\w.-]+", label) or runner_class([label]) == "unknown":
                    out.append(f"{os.path.basename(path)}:{number}: {label}")
    return out


def extract_metric_lines(log_text: str) -> list:
    """Every EW-CI-METRICS record in a job log. The runner prefixes each line
    with a timestamp; the marker is searched anywhere in the line. A line whose
    JSON does not parse is reported as {"parse_error": ...} rather than dropped."""
    out = []
    for line in log_text.splitlines():
        idx = line.find(MARKER)
        if idx < 0:
            continue
        payload = line[idx + len(MARKER):].strip()
        try:
            value = json.loads(payload)
            if not isinstance(value, dict):
                raise ValueError("metrics payload must be a JSON object")
            out.append(value)
        except ValueError as exc:  # JSONDecodeError is a ValueError
            out.append({"parse_error": str(exc), "raw": payload[:200]})
    return out


def cmd_collect(args) -> int:
    repo = args.repo
    list_args = ["run", "list", "--repo", repo, "--workflow", args.workflow, "--status", "completed",
                 "--limit", str(args.runs), "--json", "databaseId,createdAt,event,headSha,conclusion,headBranch"]
    if args.event:
        list_args += ["--event", args.event]
    if args.branch:
        list_args += ["--branch", args.branch]
    runs = _gh_json(list_args)
    if not isinstance(runs, list):
        print("ci-metrics collect: run list is not a JSON array", file=sys.stderr)
        return 1
    emitted = problems = 0
    for run in runs:
        # One unreadable run or job must not lose the rows around it, so each is
        # caught whole, printed as a row, and turns the exit status red.
        try:
            run_id = run["databaseId"]
            # Every attempt (filter=all) and every page: a rerun's earlier attempt
            # cost Mac-minutes too, and the default filter hides it.
            pages = _gh_json(["api", "--paginate", "--slurp",
                              f"repos/{repo}/actions/runs/{run_id}/jobs?filter=all&per_page=100"])
            jobs = drop_rerun_copies([job for page in pages for job in page["jobs"]])
        except Exception as exc:
            print(json.dumps({"run_id": run.get("databaseId"), "run_error": f"{type(exc).__name__}: {exc}"}))
            problems += 1
            continue
        for job in jobs:
            # A skipped job used no runner.
            kind = runner_class(job.get("labels"))
            if job.get("conclusion") == "skipped" or kind == "linux":
                continue
            row = collect_job(repo, run, job)
            if kind == "unknown":
                row["runner_unclassified"] = True
            print(json.dumps(row, sort_keys=True))
            emitted += 1
            if any(key in row for key in ("log_error", "time_error", "metrics_error", "runner_unclassified")):
                problems += 1
    print(f"ci-metrics collect: {emitted} job record(s) from {len(runs)} run(s), {problems} with a problem",
          file=sys.stderr)
    return 1 if problems or not emitted else 0


def collect_job(repo: str, run: dict, job: dict) -> dict:
    """One accounting row for one job attempt."""
    row = {
        "run_id": run["databaseId"],
        "run_created_at": run.get("createdAt"),
        "run_event": run.get("event"),
        "run_conclusion": run.get("conclusion"),
        "run_branch": run.get("headBranch"),
        "sha": run.get("headSha"),
        "job_name": job.get("name", ""),
        "job_conclusion": job.get("conclusion"),
        "job_id": job.get("id"),
        "job_labels": job.get("labels"),
    }
    if not job.get("runner_name") and not job.get("steps"):
        # Ended while it waited for a runner: no Mac time, and no log exists.
        row.update(never_started=True, metrics_missing=True, queue_s=None, execution_s=0)
        return row
    try:
        created = _iso(job["created_at"]) if job.get("created_at") else None
        started = _iso(job["started_at"]) if job.get("started_at") else None
        completed = _iso(job["completed_at"]) if job.get("completed_at") else None
        row["queue_s"] = int((started - created).total_seconds()) if created and started else None
        row["execution_s"] = int((completed - started).total_seconds()) if started and completed else None
        row["step_seconds"] = step_seconds(job.get("steps") or [])
    except Exception as exc:
        row["time_error"] = f"{type(exc).__name__}: {exc}"
    try:
        log_text = _job_log(repo, job["id"])
    except Exception as exc:
        row["log_error"] = f"{type(exc).__name__}: {exc}"
        return row
    records = extract_metric_lines(log_text)
    row.update(extract_restore_facts(log_text))
    problem = marker_problem(job, records)
    if problem:
        row["metrics_error"] = problem
    if not records:
        # No metrics step by design, or the job died before it. Reported, never
        # dropped, so Mac-minutes stay complete.
        row["metrics_missing"] = True
    else:
        row.update(records[-1])
        if len(records) > 1:
            # One accounting row per job: a second marker (a re-run step)
            # must not double the job's queue/execution seconds.
            row["metric_records"] = records
    return row


# --- self-test ---------------------------------------------------------------

def self_test() -> int:
    fails = 0

    def expect(label, cond):
        nonlocal fails
        print(("ok   " if cond else "FAIL ") + label)
        if not cond:
            fails += 1

    with tempfile.TemporaryDirectory() as tmp:
        metrics = os.path.join(tmp, "m.env")
        with open(metrics, "w") as fh:
            fh.write("phase_build_release_s=359\nphase_tests_release_s=287\nphase_tests_release_s=3\n")
        log_a = os.path.join(tmp, "xcode-build-release.log")
        with open(log_a, "w") as fh:
            fh.write("remark: Cache hit for x\nCache miss\nCache miss\n==> Xcode cache: matched=k hit=false\n"
                     "something CACHE HIT here\nno cache remark on this line\nCache hit rate: 95%\nCache miss ratio 5%\n")
        log_b = os.path.join(tmp, "xcode-tests-release.log")
        with open(log_b, "w") as fh:
            fh.write("Cache hit\n")

        class A:  # emit args
            job = "build-and-test"; family = "release"; metrics_file = metrics
            log = [os.path.join(tmp, "xcode-*.log")]
            set = ["cache_matched_key=abc-def", "cache_hit=false", "cas_validate_s=87", "note="]

        env = {"GITHUB_RUN_ID": "1", "GITHUB_RUN_ATTEMPT": "1", "GITHUB_SHA": "deadbeef", "GITHUB_EVENT_NAME": "pull_request"}
        rec, errs = build_record(A, env)
        expect("clean inputs: no errors", not errs)
        expect("phase seconds parsed", rec.get("phase_build_release_s") == 359)
        expect("repeated phase is summed (retry)", rec.get("phase_tests_release_s") == 290)
        expect("phases_total_s sums the phases", rec.get("phases_total_s") == 649)
        expect("hits counted across both logs, case-insensitive", rec.get("compiler_cache_hits") == 3)
        expect("misses counted", rec.get("compiler_cache_misses") == 2)
        expect("the job's own 'cache: matched= hit=' line is NOT a hit", rec.get("compiler_cache_hits") == 3)
        expect("--set int becomes int", rec.get("cas_validate_s") == 87)
        expect("--set bool becomes bool", rec.get("cache_hit") is False)
        expect("--set empty value kept as empty string", rec.get("note") == "")
        expect("identity from env", rec.get("sha") == "deadbeef" and rec.get("event") == "pull_request")
        line = MARKER + json.dumps(rec, sort_keys=True, separators=(",", ":"))
        expect("emit line round-trips through extract_metric_lines",
               extract_metric_lines("2026-09-16T00:00:00.0Z " + line + "\nother\n") == [rec])

        class B(A):
            metrics_file = os.path.join(tmp, "missing.env")
            log = [os.path.join(tmp, "nothing-*.log")]
            set = ["bad", "weird key=1"]

        rec_b, errs_b = build_record(B, env)
        expect("missing metrics file is an error, not a silent zero", any("metrics-file" in e for e in errs_b))
        expect("glob with no match is an error", any("no file matches" in e for e in errs_b))
        expect("no readable log means NO hit/miss keys (not 0/0)", "compiler_cache_hits" not in rec_b)
        expect("malformed --set is an error", sum("--set" in e for e in errs_b) == 2)
        expect("errors travel in the record", rec_b.get("errors") == errs_b)

        class C1(A):
            log = [os.path.join(tmp, "xcode-*.log"), os.path.join(tmp, "xcode-build-*.log")]
        rec_c1, _ = build_record(C1, env)
        expect("overlapping --log patterns count each file once", rec_c1.get("compiler_cache_hits") == 3)

        class C2(A):
            log = [os.path.join(tmp, "xcode-*.log"), os.path.join(tmp, "nothing-*.log")]
        rec_c2, _ = build_record(C2, env)
        expect("a pattern with no match makes the count NOT a measurement", "compiler_cache_hits" not in rec_c2)

        with open(metrics, "a") as fh:
            fh.write("phase_eval_packages_s=120\n")
        rec_d, _ = build_record(A, env)
        expect("phases_total_s is the plain sum of every wrapped phase (359 + 290 + 120)",
               rec_d.get("phases_total_s") == 769)
        with open(metrics, "w") as fh:
            fh.write("phase_build_release_s=359\nphase_tests_release_s=287\nphase_tests_release_s=3\n")

        with open(metrics, "a") as fh:
            fh.write("garbage line\n")
        rec_c, errs_c = build_record(A, env)
        expect("unparseable metrics line is an error and the rest still parse",
               any("unparseable" in e for e in errs_c) and rec_c.get("phase_build_release_s") == 359)

        expect("collect: a metric line with broken JSON is reported, not dropped",
               extract_metric_lines(MARKER + "{not json")[0].get("parse_error") is not None)
        expect("collect: no marker means no records", extract_metric_lines("plain\nlog\n") == [])
        expect("collect: a non-object payload is a parse error, not a crash later",
               extract_metric_lines(MARKER + "null")[0].get("parse_error") is not None
               and extract_metric_lines(MARKER + "[1,2]")[0].get("parse_error") is not None)
        facts = extract_restore_facts("x Cache Size: ~5420 MB (5683439065 B)\ny Cache restored from key: macOS-ARM64-xcode-release-abc\n")
        expect("collect: archive bytes and restored key come from the restore log lines",
               facts == {"cache_archive_bytes": 5683439065, "cache_restored_from_key": "macOS-ARM64-xcode-release-abc"})
        expect("collect: no restore lines means no archive facts", extract_restore_facts("Cache not found for input keys: k") == {})
        for label, kind in (("macos-15", "macos"), ("macos-15-xlarge", "macos"), ("xcode-27", "macos"),
                            ("xcode-27.2", "macos"), ("ubuntu-latest", "linux"), ("ubuntu-24.04-arm", "linux"),
                            ("windows-latest", "unknown"), ("xcode-remote", "unknown")):
            expect(f"runner label {label} is {kind}", runner_class([label]) == kind)
        expect("a job with no labels is unknown", runner_class([]) == "unknown" and runner_class(None) == "unknown")
        workflows = os.path.join(os.path.dirname(os.path.abspath(__file__)), "../../.github/workflows")
        expect("the workflow scan finds workflows", len(glob.glob(os.path.join(workflows, "*.yml"))) > 5)
        unknown = unclassified_runner_lines(workflows)
        expect(f"every workflow runner is a label RUNNER_LABELS knows {unknown or ''}", unknown == [])
        with open(os.path.join(tmp, "w.yml"), "w") as fh:
            fh.write("jobs:\n  good:\n    runs-on: xcode-28   # runs-on: nothing\n    # runs-on: windows-latest\n"
                     "  quoted:\n    runs-on: 'ubuntu-latest'\n  win:\n    runs-on: windows-latest\n"
                     "  expr:\n    runs-on: ${{ matrix.os }}\n  list:\n    runs-on: [self-hosted]\n"
                     "  block:\n    runs-on:\n      - xcode-28\n  flow: {runs-on: windows-latest}\n")
        expect("the workflow scan names each runner it cannot classify",
               unclassified_runner_lines(tmp) == ["w.yml:8: windows-latest", "w.yml:10: ${{ matrix.os }}",
                                                  "w.yml:12: [self-hosted]", "w.yml:14: ", "w.yml:16: windows-latest}"])

        # collect end to end, with a stand-in for `gh`.
        when = {"created_at": "2026-12-15T00:00:00Z", "started_at": "2026-12-15T00:00:05Z",
                "completed_at": "2026-12-15T00:01:05Z"}

        def job(job_id, label="xcode-27", conclusion="success", step="success"):
            return {"id": job_id, "name": f"j{job_id}", "labels": [label], "conclusion": conclusion, **when,
                    "runner_name": f"r{job_id}", "run_attempt": 1, "steps": [{"name": METRICS_STEP, "conclusion": step, **when}]}

        good_log = f'T \x1b[36;1m{MARKER}{{"restore_s":7}}\x1b[0m\nT \x1b[1mCache Size:\x1b[0m ~1 MB (9 B)\n'

        def run_collect(jobs_by_run, logs, old_gh=False):
            def fake(cmd, **_):
                def reply(code, out="", err=""):
                    return subprocess.CompletedProcess(cmd, code, out, err)
                if cmd[1] == "run":
                    return reply(0, json.dumps([{"databaseId": run} for run in jobs_by_run]))
                if "--slurp" in cmd:
                    return reply(0, json.dumps([jobs_by_run[int(cmd[-1].split("/")[-2])]]))
                allowed = "--allow-escape-sequences" in cmd
                if allowed and old_gh:
                    return reply(1, err="unknown flag: --allow-escape-sequences")
                log = logs[int(cmd[2].split("/")[-2])]
                if isinstance(log, Exception):
                    raise log
                if "\x1b" in log and not allowed and not old_gh:
                    return reply(1, err="the response contains terminal escape sequences")
                return reply(0, log)

            out = io.StringIO()
            with mock.patch.object(subprocess, "run", fake), contextlib.redirect_stdout(out), \
                    contextlib.redirect_stderr(io.StringIO()):
                code = main(["collect", "--workflow", "w.yml"])
            return code, [json.loads(line) for line in out.getvalue().splitlines()]

        for old in (False, True):
            code, rows = run_collect({1: {"jobs": [job(10), job(11, "ubuntu-latest"), job(12, "", "skipped")]}},
                                     {10: good_log}, old_gh=old)
            expect(f"collect: one clean row through colour codes, Linux and skipped jobs left out (old gh: {old})",
                   code == 0 and [r["job_id"] for r in rows] == [10] and rows[0]["restore_s"] == 7
                   and rows[0]["cache_archive_bytes"] == 9 and rows[0]["queue_s"] == 5
                   and rows[0]["step_seconds"] == {METRICS_STEP: 60})
        for label, jobs, logs, key in (
                ("a log read that times out", job(20), subprocess.TimeoutExpired("gh", 300), "log_error"),
                ("a runner label nobody classified", job(20, "windows-latest"), good_log, "runner_unclassified"),
                ("an earlier broken marker before a clean one", job(20), MARKER + "{bad\n" + good_log, "metrics_error"),
                ("errors reported by emit", job(20), MARKER + '{"errors":["x"]}', "metrics_error"),
                ("a metrics step that ran but left no marker", job(20), "plain", "metrics_error"),
                ("an unreadable timestamp", {**job(20), "started_at": "soon"}, good_log, "time_error")):
            code, rows = run_collect({1: {"jobs": [job(10), jobs, job(30)]}}, {10: good_log, 20: logs, 30: good_log})
            expect(f"collect: {label} exits 1 and keeps the rows around it",
                   code == 1 and [r["job_id"] for r in rows] == [10, 20, 30] and [key in r for r in rows] == [False, True, False])
        code, rows = run_collect({1: {"jobs": [job(10)]}, 2: {}, 3: {"jobs": [job(30)]}}, {10: good_log, 30: good_log})
        expect("collect: an unreadable job list exits 1 and keeps the other runs",
               code == 1 and [r["run_id"] for r in rows] == [1, 2, 3] and "run_error" in rows[1])
        stopped = job(10, conclusion="cancelled", step=None)
        code, rows = run_collect({1: {"jobs": [stopped, job(20, step="skipped")]}}, {10: "plain", 20: "plain"})
        expect("collect: no marker from a stopped job or a skipped metrics step is expected, not a problem",
               code == 0 and [r.get("metrics_missing") for r in rows] == [True, True])
        for ended in ("cancelled", "failure"):
            code, rows = run_collect({1: {"jobs": [job(10, conclusion=ended)]}}, {10: MARKER + '{"errors":["x"]}'})
            expect(f"collect: unwritten inputs of a build that ended in {ended} are expected and stay in its row",
                   code == 0 and rows[0]["errors"] == ["x"])
        code, rows = run_collect({1: {"jobs": [job(10, conclusion="failure")]}}, {10: "plain"})
        expect("collect: a failed build whose metrics step left no marker is still a problem",
               code == 1 and "metrics_error" in rows[0])
        for ended in ("cancelled", "failure"):
            queued = {**job(10, conclusion=ended), "runner_name": None, "steps": []}
            code, rows = run_collect({1: {"jobs": [queued]}}, {10: RuntimeError("gh api: HTTP 404")})
            expect(f"collect: a job that ended in {ended} before it got a runner cost no Mac time and has no log to read",
                   code == 0 and rows[0].get("never_started") and rows[0].get("execution_s") == 0)
        copy = {**job(10), "id": 11, "run_attempt": 2, "created_at": "2026-12-15T00:05:00Z"}
        redone = {**job(20), "id": 21, "run_attempt": 2, "started_at": "2026-12-15T00:05:05Z",
                  "completed_at": "2026-12-15T00:06:05Z"}
        code, rows = run_collect({1: {"jobs": [copy, redone, job(10), job(20, conclusion="failure")]}},
                                 {10: good_log, 11: good_log, 20: good_log, 21: good_log})
        expect("collect: a re-run counts the failed job twice and the copied passed job once",
               code == 0 and [r["job_id"] for r in rows] == [10, 20, 21] and rows[0]["queue_s"] == 5)
        expect("collect: no Mac job at all exits 1", run_collect({1: {"jobs": []}}, {}) == (1, []))

    print("== ci-metrics self-test " + ("PASS" if fails == 0 else f"FAIL ({fails})") + " ==")
    return 1 if fails else 0


def main(argv=None) -> int:
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--self-test", action="store_true")
    sub = parser.add_subparsers(dest="cmd")
    emit = sub.add_parser("emit")
    emit.add_argument("--job", required=True)
    emit.add_argument("--family", required=True)
    emit.add_argument("--metrics-file", required=True)
    emit.add_argument("--log", action="append", default=[])
    emit.add_argument("--set", action="append", default=[])
    collect = sub.add_parser("collect")
    collect.add_argument("--workflow", required=True)
    collect.add_argument("--runs", type=int, default=10)
    collect.add_argument("--event", default="")
    collect.add_argument("--branch", default="")
    collect.add_argument("--repo", default=os.environ.get("GITHUB_REPOSITORY", "saurabhav88/EnviousWispr"))
    args = parser.parse_args(argv)
    if args.self_test:
        return self_test()
    if args.cmd == "emit":
        return cmd_emit(args)
    if args.cmd == "collect":
        try:
            return cmd_collect(args)
        except (RuntimeError, json.JSONDecodeError, subprocess.SubprocessError) as exc:
            print(f"ci-metrics collect: {exc}", file=sys.stderr)
            return 1
    parser.print_help()
    return 2


if __name__ == "__main__":
    sys.exit(main())
