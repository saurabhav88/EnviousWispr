#!/usr/bin/env python3
"""Balance reviewed private fixtures beside protected stateful tests (#4089).

Execution and verdicts stay in lib/xcode-test-run.sh. This owner coordinates
processes, derives complementary selections, and preserves a complete result.
Unreviewed suites stay together; each worker remains internally serial.
A failed or hung group never stops its siblings (#4612): every group runs to
its own end, then a failing run lists every group's failing tests together.
#5106: when at most RETRY_CAP cases failed on assertions alone, those cases run
once more, isolated, and the record goes to retry.json beside the log. A retry
counts only when every group is proven complete (its result holds exactly the
cases `xcodebuild -enumerate-tests` lists for its selection) and every retried
case passed; lib/lane-verdict.py then accepts the original failures by name and
the run is reported FLAKY. Anything else fails as before.
"""

import argparse
import errno
import json
import os
import re
from pathlib import Path
import signal
import shutil
import subprocess
import sys
import tempfile
import threading
import time
from urllib.parse import unquote, urlsplit


# Exact suite types, not tags or filenames. The credential file also contains
# key-writing suites, and TestInventoryFreezeTests has a baseline writer. Neither
# belongs in the source group. New/unlisted suites remain in the serial group.
SOURCE_SUITES = (
    "DesktopEffectIsolationFreezeTests",
    "ProviderSetupCredentialOwnershipTests",
    "SettingsMapRegistrationTests",
    "SentryScopeWriterFreezeTests",
)
TARGET = "EnviousWisprTests"
REQUIRED = f"{TARGET} EnviousWisprDesktopEffectsTests EnviousWisprASRTests"
# Existing owned-process termination precedent: scripts/mutation-battery.py.
TERMINATION_GRACE_SECONDS = 10
# How long an EPERM group may take to show every member as exited (#4612).
EPERM_SETTLE_SECONDS = 3
SIGNALS = (signal.SIGHUP, signal.SIGINT, signal.SIGTERM, signal.SIGQUIT)
# #4461/#4507: a progress line at most this often while workers run, so a caller
# watching this process's own output (a remote dispatcher) sees it alive.
PROGRESS_SECONDS = 60


# #5106: one isolated retry, for at most this many failed cases across all groups.
RETRY_CAP = 2
# Failure messages a retry may follow: assertion and confirmation issues only. A
# crash ("Test crashed with signal", "Crash: xctest at"), a cancellation ("Testing
# was canceled"), a time limit or anything unlisted fails the run without a retry.
ASSERTION_MESSAGE = re.compile(
    r"^(Expectation failed|Confirmation was confirmed|Issue recorded|XCTAssert\w* failed|XCTFail\b)")
ENUMERATE_SECONDS = 300
# Run-level markers in a group's test output or result that rule a retry out.
CRASH_MARKER = re.compile(r"Test crashed with signal|Crash: |Testing was canceled|Restarting after unexpected exit"
                          r"|unexpectedly exited|Fatal error")


def is_parameterized(identity):
    """A Swift Testing function that takes arguments: `name(value:)`, `name(_:)`."""
    function = identity.rsplit("/", 1)[-1]
    return "(" in function and ":" in function[function.index("("):]


def blocking_issues(payload, accepted):
    """Why this result rules out an accepted retry, or None.

    Every failure message anywhere is checked for a crash marker, whatever its case's
    result; a refused case may carry assertion messages only; a message outside any
    case (a run-level issue) or with no text is never covered by a retry; a failed row
    under a case that says it passed is a contradiction; and a parameterized case that
    ran but reports no rows makes the run's completeness unprovable. Known limit: a
    case that reports SOME of its rows is judged like any passing case in a run with no
    retry (the lane judge has never counted rows); a retry adds no new exposure there."""
    problems = []

    def walk(node, case=None, target=None):
        if not isinstance(node, dict):
            return
        if node.get("nodeType") == "Unit test bundle":
            target = node.get("name")
        if node.get("nodeType") == "Test Case":
            case = node
        if node.get("nodeType") == "Failure Message":
            text = str(node.get("name") or "")
            if not text.strip():
                problems.append("a failure with no message")
            elif CRASH_MARKER.search(text):
                problems.append(f"a crash or cancellation: {text[:120]!r}")
            elif case is None:
                problems.append(f"a run-level issue: {text[:120]!r}")
            elif case.get("result") not in accepted and not ASSERTION_MESSAGE.match(text):
                problems.append(f"a non-assertion failure: {text[:120]!r}")
        if (node.get("nodeType") == "Arguments" and case is not None and case.get("result") in accepted
                and node.get("result") not in (None, "Passed", "Skipped", "Expected Failure")):
            problems.append(f"a row that says {node.get('result')!r} under a case that says {case.get('result')!r}")
        if node is case and node.get("result") not in ("Skipped",):
            try:
                identity = case_identity(node, target)
            except ValueError as error:
                identity, _ = None, problems.append(f"a case with no usable identity ({error})")
            if identity and is_parameterized(identity) \
                    and not any(c.get("nodeType") == "Arguments" for c in node.get("children") or []):
                problems.append(f"a parameterized case with no rows: {identity}")
        for child in node.get("children") or []:
            walk(child, case, target)

    for root in payload.get("testNodes") or []:
        walk(root)
    return problems[0] if problems else None


def unaccepted_in(payload):
    """Every failure message anywhere in a result (a passing retry carries none)."""
    found = []

    def walk(node):
        if isinstance(node, dict):
            if node.get("nodeType") == "Failure Message":
                found.append(node.get("name") or "<a failure with no message>")
            for child in node.get("children") or []:
                walk(child)

    for root in payload.get("testNodes") or []:
        walk(root)
    return found


def read_payload(bundle, cancelled, timeout=ENUMERATE_SECONDS):
    """`xcresulttool get test-results tests`, bounded and cancellable."""
    out = Path(str(bundle) + ".tests.json")
    with out.open("wb") as handle:
        rc = run_cancellable(["xcrun", "xcresulttool", "get", "test-results", "tests", "--path", str(bundle)],
                             cancelled, timeout, stdout=handle)
    if rc != 0:
        raise ValueError(f"xcresulttool exited {rc} for {bundle}")
    return json.loads(out.read_text())


def run_cancellable(command, cancelled, timeout, **kwargs):
    """subprocess.run that stops its own session at once when this run is cancelled."""
    kwargs.setdefault("stdout", subprocess.DEVNULL)
    proc = subprocess.Popen(command, start_new_session=True, stdin=subprocess.DEVNULL,
                            stderr=subprocess.DEVNULL, **kwargs)
    deadline = time.monotonic() + timeout
    try:
        while observed_exit(proc) is None:
            if cancelled:
                raise InterruptedError(f"interrupted by signal {cancelled[0]}")
            if time.monotonic() > deadline:
                raise TimeoutError(f"{command[0]} took over {timeout} s")
            time.sleep(0.05)
    finally:
        stop_children([proc])
    return proc.returncode


class Hung(RuntimeError):
    """A worker printed nothing for the no-output limit; the run exits 5."""


def watchdog_module(root):
    import importlib.util
    spec = importlib.util.spec_from_file_location("output_watchdog", root / "scripts/lib/output-watchdog.py")
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


FORWARD_LOCK = threading.Lock()


def pump(stream, handle, clock, card, forward):
    """Copy one worker's raw output bytes to its driver log, timing silence; with
    `forward`, also to this process's stdout (a remote run's stream, #4507 §3.7)."""
    fd = stream.fileno()
    while True:
        try:
            data = os.read(fd, 65536)
        except OSError:
            return  # the pipe was closed during cleanup
        if not data:
            return
        handle.write(data)
        handle.flush()
        clock.saw(data)
        card.touch()
        if forward:
            with FORWARD_LOCK:
                sys.stdout.buffer.write(data)
                sys.stdout.buffer.flush()


def case_identity(node, target):
    """`<bundle>/<suite>/<function>`, without a run-specific URL prefix."""
    if not isinstance(target, str) or not target:
        raise ValueError("test case has no bundle identity")
    url = node.get("nodeIdentifierURL")
    if url:
        parts = unquote(urlsplit(url).path).strip("/").split("/")
        if target not in parts:
            raise ValueError(f"test URL does not name {target}: {url}")
        return "/".join(parts[parts.index(target):])
    name = node.get("nodeIdentifier")
    if not isinstance(name, str) or not name:
        raise ValueError("test case has no identifier")
    return name if name.startswith(target + "/") else target + "/" + name


def failure_details(payload, accepted):
    """{identity: {nodeIdentifier, result, messages}} for every case the lane judge refuses."""
    found = {}

    def messages(node, out):
        for child in node.get("children") or []:
            if child.get("nodeType") == "Failure Message" and child.get("name"):
                out.append(str(child["name"]))
            messages(child, out)
        return out

    def walk(node, target=None):
        if node.get("nodeType") == "Unit test bundle":
            target = node.get("name")
        if node.get("nodeType") == "Test Case":
            if node.get("result") not in accepted:
                found[case_identity(node, target)] = {
                    "bundle": target, "node_identifier": node.get("nodeIdentifier") or node.get("name"),
                    "result": node.get("result"), "messages": messages(node, [])}
            return
        for child in node.get("children") or []:
            walk(child, target)

    for root in payload["testNodes"]:
        walk(root)
    return found


def inventory(payload):
    """Keep case identities/results AND parameter rows, without run URL prefixes."""
    if not isinstance(payload, dict) or not isinstance(payload.get("testNodes"), list):
        raise ValueError("result payload has no testNodes array")
    found = {}

    def arguments(node):
        return tuple((child.get("nodeType"), child.get("name"), child.get("result"),
                      arguments(child)) for child in node.get("children") or []
                     if child.get("nodeType") != "Failure Message")

    def walk(node, target=None):
        if not isinstance(node, dict):
            raise ValueError("invalid result node")
        if node.get("nodeType") == "Unit test bundle":
            target = node.get("name")
        if node.get("nodeType") == "Test Case":
            identity = case_identity(node, target)
            if identity in found:
                raise ValueError(f"duplicate test case: {identity}")
            found[identity] = (node.get("result"), arguments(node))
            return
        for child in node.get("children") or []:
            walk(child, target)

    for root in payload["testNodes"]:
        walk(root)
    if not found:
        raise ValueError("result contains no test cases")
    return found


def read_inventory(bundle):
    result = subprocess.run(
        ["xcrun", "xcresulttool", "get", "test-results", "tests", "--path", str(bundle)],
        check=True, capture_output=True, text=True)
    return inventory(json.loads(result.stdout))


def check_partition(source, remainder):
    selected = {f"{TARGET}/{suite}" for suite in SOURCE_SUITES}
    source_suites = {"/".join(identity.split("/")[:2]) for identity in source}
    remaining_suites = {"/".join(identity.split("/")[:2]) for identity in remainder}
    if source_suites != selected:
        raise ValueError(f"source suite membership differs: missing={sorted(selected - source_suites)}, "
                         f"unexpected={sorted(source_suites - selected)}")
    if selected & remaining_suites:
        raise ValueError(f"source suites also ran in the serial group: {sorted(selected & remaining_suites)}")
    if source.keys() & remainder.keys():
        raise ValueError("test identities overlap between groups")


def worker_budget():
    """EW_LOCAL_TEST_WORKERS (1-4, default 4): the running Mac's process budget
    (#4507; a remote dispatcher passes the host's ci_workers). Read once, here."""
    raw = os.environ.get("EW_LOCAL_TEST_WORKERS", "")
    if raw == "":
        return 4
    if not raw.isdigit() or not 1 <= int(raw) <= 4:
        raise ValueError(f"EW_LOCAL_TEST_WORKERS must be 1-4, got {raw!r}")
    return int(raw)


def balanced_groups(root, group_dir, workers=4):
    profile_path = root / "scripts/local-test-costs.json"
    if not profile_path.exists():
        if workers == 1:
            return [("serial", REQUIRED, [])]
        # Compatibility with older standalone runner copies: retain the original
        # reviewed split rather than infer safety from test names or class tags.
        selectors = [f"{TARGET}/{suite}" for suite in SOURCE_SUITES]
        return [("source", TARGET, selectors), ("serial", REQUIRED, [])]
    from local_test_plan import plan_groups
    profile = json.loads(profile_path.read_text())
    # #4279: a --real-boundary run (TEST_RUNNER_EW_REAL_BOUNDARY, set by xcode-test.sh) includes
    # real-model and GPU tests in any suite, tagged or not; those must never overlap, so it stays one
    # process like the inventory baseline writer.
    groups, loads = plan_groups(
        root, profile,
        single_worker=os.environ.get("TEST_RUNNER_EW_WRITE_TEST_INVENTORY_BASELINE") == "1"
        or os.environ.get("TEST_RUNNER_EW_REAL_BOUNDARY") == "1", workers=workers)
    (group_dir / "worker-plan.json").write_text(json.dumps(
        {"estimated_case_seconds": loads, "groups": dict(groups),
         "worker_budget": workers, "launched_groups": len(groups)}, indent=2) + "\n")
    print("==> Worker estimated case-seconds (not wall time): "
          + ", ".join(f"{load:.1f}" for load in loads), flush=True)
    return [(name, REQUIRED if name == "serial" else TARGET, list(names))
            for name, names in groups]


def check_group_partition(inventories, groups):
    seen = set()
    selected = {name: set(names) for name, _, names in groups if name != "serial"}
    all_selected = set().union(*selected.values()) if selected else set()
    for name, cases in inventories.items():
        suites = {"/".join(identity.split("/")[:2]) for identity in cases}
        if name == "serial":
            if suites & all_selected:
                raise ValueError(f"selected suites also ran in the serial group: {sorted(suites & all_selected)}")
        elif suites != selected[name]:
            raise ValueError(f"{name} suite membership differs: missing={sorted(selected[name] - suites)}, "
                             f"unexpected={sorted(suites - selected[name])}")
        if seen & cases.keys():
            raise ValueError("test identities overlap between groups")
        seen.update(cases)


def observed_exit(proc):
    """Observe completion WITHOUT releasing this child's reserved PID/PGID."""
    status = os.waitid(os.P_PID, proc.pid, os.WEXITED | os.WNOHANG | os.WNOWAIT)
    if status is None:
        return None
    if status.si_code == os.CLD_EXITED:
        return status.si_status
    if status.si_code in (os.CLD_KILLED, os.CLD_DUMPED):
        return -status.si_status
    raise RuntimeError(f"unexpected child exit state: {status}")


def group_census(pgid):
    """Every process in group `pgid` as (pid, state, command)."""
    output = subprocess.check_output(["ps", "-axo", "pid=,pgid=,stat=,comm="], text=True)
    members = []
    for line in output.splitlines():
        parts = line.split(None, 3)
        if len(parts) >= 3 and int(parts[1]) == pgid:
            members.append((int(parts[0]), parts[2], parts[3] if len(parts) > 3 else ""))
    return members


def finished_state(state):
    """A zombie (Z) or a process already on its way out (E) runs no more code."""
    return state.startswith("Z") or "E" in state


def signal_owned_group(proc, sig):
    deadline = time.monotonic() + EPERM_SETTLE_SECONDS
    while True:
        try:
            os.killpg(proc.pid, sig)
            return
        except ProcessLookupError:
            return
        except PermissionError:
            # Darwin's POSIX killpg reports EPERM when it found NO member it could
            # signal: a group of only zombies, or members still exiting. #4612:
            # the old zombie-only census raised once on a just-failed worker's
            # group; a member still exiting (ps state E) is the inferred cause,
            # not reproduced. Refusals now name the live members. Accept the
            # group only after a complete census
            # positively establishes it; a terminated leader alone says nothing
            # about its descendants, and the unreaped leader must still be listed.
            members = group_census(proc.pid)
            if (any(pid == proc.pid for pid, _, _ in members)
                    and all(finished_state(state) for _, state, _ in members)):
                return
            if time.monotonic() >= deadline:
                live = [f"{pid} {state} {command}" for pid, state, command in members
                        if not finished_state(state)]
                raise PermissionError(
                    errno.EPERM, f"cannot signal process group {proc.pid} "
                    f"(leader listed: {any(pid == proc.pid for pid, _, _ in members)}; "
                    f"live members: {live or 'none'})")
            time.sleep(0.05)  # a member may be mid-exit; re-check the census


def stop_children(children):
    """Stop only sessions created by this supervisor, then reap their leaders."""
    # Signal handlers only record cancellation. Cleanup cannot be interrupted by
    # another handled signal, nor can a signal interrupt spawn before registration.
    failures = []
    for proc in children:
        try:
            signal_owned_group(proc, signal.SIGTERM)
        except Exception as error:
            failures.append(error)
    try:
        deadline = time.monotonic() + TERMINATION_GRACE_SECONDS
        for proc in children:
            while observed_exit(proc) is None and time.monotonic() < deadline:
                time.sleep(0.01)
    finally:
        # Even a completed leader remains an unreaped child until ALL group
        # signalling is finished. Its PID cannot be reused by another session
        # during a long wait for the other group. Reaping it in poll()/wait()
        # earlier would make a later killpg target a potentially unrelated job.
        for proc in children:
            try:
                signal_owned_group(proc, signal.SIGKILL)
            except Exception as error:
                failures.append(error)
        for proc in children:
            proc.wait()
    if failures:
        raise RuntimeError(f"owned group cleanup failed: {failures}")


def report_failed_groups(groups, outcomes, group_dir, root):
    """Print one end-of-run summary: every group's outcome, then every failing
    test from every group. Failing tests are the `ERROR: <label> ...` lines the
    verdict owner (lib/lane-verdict.py, via xcode-test-run.sh) already printed
    into each group's driver log; this only gathers them in one place. That owner
    names at most 20 cases per group; past that, the rest are read from the
    group's result bundle with the same owner's accepted set."""
    print("==> Debug groups summary:", flush=True)
    for name, _, _ in groups:
        kind, detail = outcomes.get(name, ("passed", None))
        text = {"passed": "passed", "failed": f"FAILED (exit {detail})",
                "hung": f"HUNG ({detail})"}[kind]
        print(f"==>   {name}: {text}", flush=True)
    print("==> Failing tests from all groups:", flush=True)
    for name, _, _ in groups:
        if name not in outcomes:
            continue
        label = f"Debug {name} group"
        driver = group_dir / (name + "-driver.log")
        try:
            lines = driver.read_text(errors="replace").splitlines()
        except OSError as error:
            print(f"ERROR: {label}: driver log unreadable: {error}", flush=True)
            continue
        found = [line for line in lines if line.startswith(f"ERROR: {label}")]
        if not found:
            # No verdict lines (a hang, a crash before the verdict, a setup error):
            # the driver log's tail is the only evidence there is.
            found = [f"ERROR: {label} printed no verdict; last driver log lines:"]
            found += ["    " + line for line in lines[-25:]]
        capped = any(line.startswith(f"ERROR: {label} and ") and line.endswith(" more")
                     for line in found)
        for line in found:
            print(line, flush=True)
        if capped:
            for line in uncapped_failures(root, group_dir / (name + ".xcresult"), label):
                print(line, flush=True)


def uncapped_failures(root, bundle, label):
    """Every case in `bundle` whose result the lane judge does not accept."""
    import importlib.util
    try:
        spec = importlib.util.spec_from_file_location("lane_verdict", root / "scripts/lib/lane-verdict.py")
        judge = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(judge)
        result = subprocess.run(
            ["xcrun", "xcresulttool", "get", "test-results", "tests", "--path", str(bundle)],
            check=True, capture_output=True, text=True)
        payload = json.loads(result.stdout)
        cases = []
        for node in payload["testNodes"]:
            judge._test_cases(node, cases)
    except Exception as error:
        return [f"ERROR: {label}: full failing list unavailable ({error}); bundle: {bundle}"]
    accepted = judge._accepted()
    lines = [f"ERROR: {label} full failing list:"]
    for case in cases:
        if case.get("result") not in accepted:
            identity = case.get("nodeIdentifier") or case.get("name") or "<unnamed test>"
            lines.append(f"ERROR: {label} result is {case.get('result')!r}: {identity}")
    return lines


def group_selection(name, suites, selected):
    return (["-skip-testing:" + suite for suite in selected] if name == "serial"
            else ["-only-testing:" + suite for suite in suites])


def xctestrun(products, scheme):
    runs = sorted(Path(products).glob(f"{scheme}_*.xctestrun"))
    if len(runs) != 1:
        raise ValueError(f"expected exactly one {scheme}_*.xctestrun under {products}, found {len(runs)}")
    return runs[0]


def enumerated_cases(products, scheme, selection, output, cancelled=()):
    """The case identities `xcodebuild -enumerate-tests` lists for one selection.

    #5106 chunk 1 (Xcode 27.2): this set equals a complete group's result
    inventory (all four groups of a full run and the merge, 17298 of 17298) and
    exposes a readable truncated result (628 of 2838 after SIGINT)."""
    rc = run_cancellable(
        ["xcodebuild", "test-without-building", "-xctestrun", str(xctestrun(products, scheme)),
         "-destination", "platform=macOS,arch=arm64", "-enumerate-tests",
         "-test-enumeration-format", "json", "-test-enumeration-style", "flat",
         "-test-enumeration-output-path", str(output), *selection], cancelled, ENUMERATE_SECONDS)
    if rc != 0:
        raise ValueError(f"xcodebuild -enumerate-tests exited {rc}")
    payload = json.loads(Path(output).read_text())
    if payload.get("errors"):
        raise ValueError(f"enumeration reported errors: {payload['errors'][:3]}")
    found = set()
    for value in payload.get("values") or []:
        for test in value.get("enabledTests") or []:
            identity = test.get("identifier")
            if not isinstance(identity, str) or not identity:
                raise ValueError("enumeration lists a test with no identifier")
            found.add(identity)
    if not found:
        raise ValueError("enumeration lists no tests")
    return found


# The line lib/xcode-test-run.sh prints for a failed group; xcodebuild exits 65 when
# tests ran to their end and some failed. A signal, a crash of xcodebuild or a setup
# failure exits otherwise, and such a group is never retried.
GROUP_FAILURE_LINE = re.compile(r"^ERROR: Debug (\S+) group failed \(xcodebuild rc=(\d+), verdict rc=(\d+)\)$")


def rows_signature(rows):
    """The parameter rows a case ran, by kind and name (results ignored)."""
    return sorted((row[0], row[1]) for row in rows if row[0] == "Arguments")


def attempt_retry(opts, root, groups, outcomes, group_dir, selected, cancelled, watch, card, limit):
    """#5106: the one isolated retry. Returns the record also written to retry.json."""
    record = {"run_id": os.environ.get("EW_TEST_RUN_ID") or None, "cap": RETRY_CAP,
              "eligible": False, "reason": None, "completion": {}, "completion_proven": False,
              "cases": [], "retry_bundle": None, "accepted": False}

    def finish(reason=None):
        record["reason"] = reason
        path = Path(opts.log).parent / "retry.json"
        try:
            path.write_text(json.dumps(record, indent=2, sort_keys=True) + "\n")
        except OSError as error:
            print(f"==> retry: record not written ({error}); the run fails", flush=True)
            record["accepted"] = False
        if reason:
            print(f"==> retry: not accepted: {reason}", flush=True)
        return record

    if any(kind != "failed" for kind, _ in outcomes.values()):
        return finish("a group hung")
    # lib/xcode-test-run.sh returns 1 for a test failure; a signal or any other exit is never retried.
    stopped = sorted(name for name, (_, rc) in outcomes.items() if rc != 1)
    if stopped:
        return finish(f"the {', '.join(stopped)} group did not exit normally "
                      f"({', '.join(str(outcomes[n][1]) for n in stopped)})")
    for name, _, _ in groups:
        try:
            text = (group_dir / (name + "-driver.log")).read_text(errors="replace")
        except OSError as error:
            return finish(f"the {name} group's driver log is unreadable ({error})")
        marker = CRASH_MARKER.search(text)
        if marker:
            return finish(f"the {name} group's output reports {marker.group(0)!r}")
    for name in outcomes:
        try:
            lines = (group_dir / (name + "-driver.log")).read_text(errors="replace").splitlines()
        except OSError as error:
            return finish(f"the {name} group's driver log is unreadable ({error})")
        codes = [m.group(2) for m in map(GROUP_FAILURE_LINE.match, lines) if m and m.group(1) == name]
        if codes != ["65"]:
            return finish(f"the {name} group did not end with test failures alone (xcodebuild rc={codes or 'none'})")
    accepted = {"Passed", "Skipped", "Expected Failure"}
    failing, inventories = {}, {}
    try:
        for name, _, _ in groups:
            payload = read_payload(group_dir / (name + ".xcresult"), cancelled)
            inventories[name] = inventory(payload)
            problem = blocking_issues(payload, accepted)
            if problem:
                return finish(f"the {name} group's result reports {problem}")
            for identity, detail in failure_details(payload, accepted).items():
                failing[identity] = dict(detail, group=name, rows=rows_signature(inventories[name][identity][1]))
    except InterruptedError:
        raise
    except Exception as error:
        return finish(f"a group result could not be read ({error})")
    if not failing or any(name not in {c["group"] for c in failing.values()} for name in outcomes):
        return finish("a group failed without a failing test case (setup error)")
    record["cases"] = [{"identity": identity, **detail} for identity, detail in sorted(failing.items())]
    if len(failing) > RETRY_CAP:
        return finish(f"{len(failing)} cases failed; a retry covers at most {RETRY_CAP}")
    for identity, detail in failing.items():
        if not detail["messages"] or not all(ASSERTION_MESSAGE.match(m) for m in detail["messages"]):
            return finish(f"{identity} did not fail on an assertion: {detail['messages'][:2]}")
    record["eligible"] = True
    try:
        for name, _, suites in groups:
            if cancelled:
                raise InterruptedError(f"interrupted by signal {cancelled[0]}")
            expected = enumerated_cases(opts.products, opts.scheme, group_selection(name, suites, selected),
                                        group_dir / (name + "-enumerated.json"), cancelled)
            actual = set(inventories[name])
            record["completion"][name] = {"enumerated": len(expected), "inventory": len(actual),
                                          "missing": sorted(expected - actual)[:5],
                                          "extra": sorted(actual - expected)[:5]}
    except InterruptedError:
        raise
    except Exception as error:
        return finish(f"group completeness could not be checked ({error})")
    record["completion_proven"] = all(not c["missing"] and not c["extra"]
                                      and c["enumerated"] == c["inventory"]
                                      for c in record["completion"].values())
    # The retry runs in both modes, so the record always shows what one would have found.
    prefix = group_dir / "retry"
    app_log = group_dir / "retry-app-log"
    app_log.mkdir()
    record["retry_bundle"] = str(prefix) + ".xcresult"
    env = dict(os.environ, TEST_RUNNER_EW_APP_LOG_DIRECTORY=str(app_log),
               TEST_RUNNER_CI=os.environ.get("CI", ""))
    command = ["bash", "-c", '. "$1"; shift; ew_run_tests "$@"', "local-test-retry",
               str(root / "scripts/lib/xcode-test-run.sh"), opts.products, opts.scheme,
               str(prefix), "Debug retry", "", "-parallel-testing-enabled", "NO",
               *("-only-testing:" + identity for identity in sorted(failing))]
    # Timed and owned like a group: its own session and silence clock (a silent retry is a
    # hang, exit 5), its output forwarded on a remote run so the dispatcher sees it alive,
    # and its whole process group stopped here before this run ends or is cancelled.
    print("==> retry: running " + ", ".join(sorted(failing)) + " once more, isolated", flush=True)
    if cancelled:
        raise InterruptedError(f"interrupted by signal {cancelled[0]}")
    forward = os.environ.get("EW_FORWARD_WORKER_OUTPUT") == "1"
    clock = watch.SilenceClock("Debug retry")
    hung = None
    with (group_dir / "retry-driver.log").open("wb") as handle:
        proc = subprocess.Popen(command, cwd=root, env=env, stdin=subprocess.DEVNULL, stdout=subprocess.PIPE,
                                stderr=subprocess.STDOUT, start_new_session=True)
        thread = threading.Thread(target=pump, args=(proc.stdout, handle, clock, card, forward), daemon=True)
        thread.start()
        try:
            while observed_exit(proc) is None:
                if cancelled:
                    raise InterruptedError(f"interrupted by signal {cancelled[0]}")
                if clock.silent_for() >= limit:
                    hung = clock.diagnostic(limit)
                    break
                time.sleep(0.05)
        finally:
            stop_children([proc])  # TERM, then KILL after the grace period; reaps the leader
            thread.join(timeout=TERMINATION_GRACE_SECONDS)
            proc.stdout.close()
    if hung:
        watch.record_hung(hung)
        print(f"==> HUNG: {hung}", flush=True)
        finish(f"the retry hung: {hung}")
        raise Hung(f"Debug retry did not finish: {hung}")
    rc = proc.returncode
    if rc != 0:
        record["retry_exit"] = rc
    try:
        retry_payload = read_payload(Path(record["retry_bundle"]), cancelled)
        retried = inventory(retry_payload)
        retry_text = (group_dir / "retry-driver.log").read_text(errors="replace")
    except InterruptedError:
        raise
    except Exception as error:
        return finish(f"the retry result could not be read (exit {rc}: {error})")

    def all_passed(rows):
        # A parameter row (`Arguments`) must say Passed; a note without a result
        # (`Runtime Warning`, `Skip Message`) is neutral.
        return all((row[2] == "Passed" if row[0] == "Arguments" else row[2] in (None, "Passed"))
                   and all_passed(row[3]) for row in rows)

    for case in record["cases"]:
        result, rows = retried.get(case["identity"], (None, ()))
        case["retry_result"] = result
        # Every parameter row the original ran must run again and pass: a retry with
        # fewer rows (or none) proves nothing about the row that failed.
        case["retry_rows_passed"] = (result == "Passed" and all_passed(rows)
                                     and rows_signature(rows) == case["rows"])
    if set(retried) != set(failing):
        return finish(f"the retry ran {sorted(set(retried) ^ set(failing))[:3]} beyond or short of the failed cases")
    if not all(case["retry_rows_passed"] for case in record["cases"]):
        return finish("a retried case failed again, or did not run every parameter row again")
    retry_problem = blocking_issues(retry_payload, {"Passed"})
    marker = CRASH_MARKER.search(retry_text)
    if retry_problem or marker or any(m for m in unaccepted_in(retry_payload)):
        return finish(f"the retry reports {retry_problem or (marker.group(0) if marker else 'a failure message')}")
    if rc != 0:
        return finish(f"the retry exited {rc}")
    if any(case["rows"] or is_parameterized(case["identity"]) for case in record["cases"]):
        # Xcode lists cases, not parameter rows, so nothing proves the original ran every row.
        return finish("a parameterized case failed; its rows cannot be proven complete, so the retry is diagnostic only")
    for case in record["cases"]:
        print(f"==> FLAKY: {case['identity']} failed, then passed on one isolated retry "
              f"(first failure: {case['messages'][0]})", flush=True)
    if not record["completion_proven"]:
        return finish("a group's result does not hold exactly its listed cases, so the retry is diagnostic only")
    record["accepted"] = True
    return finish()


def run_groups(opts):
    required = ("P_PID", "WEXITED", "WNOHANG", "WNOWAIT", "CLD_EXITED", "CLD_KILLED", "CLD_DUMPED")
    if not callable(getattr(os, "waitid", None)) or any(not hasattr(os, key) for key in required):
        raise RuntimeError("local test groups require POSIX waitid with WNOWAIT")
    root = Path(__file__).resolve().parent.parent
    output = Path(opts.result_bundle)
    log = Path(opts.log)
    if output.exists():
        raise ValueError(f"result already exists: {output}")
    workers = worker_budget()  # refused before any worker starts
    (log.parent / "retry.json").unlink(missing_ok=True)  # #5106: never judge with an older run's record
    group_dir = Path(tempfile.mkdtemp(prefix="test-groups-", dir=log.parent))
    groups = balanced_groups(root, group_dir, workers)
    selected = [suite for name, _, suites in groups if name != "serial" for suite in suites]
    cancelled = []
    watch = watchdog_module(root)
    limit = watch.limit_seconds()
    card = watch.CardToucher()
    # Raw worker output reaches this process's stdout only when a remote dispatcher
    # asks (EW_FORWARD_WORKER_OUTPUT=1, set for remote runs): there the stream is
    # what proves the run alive. Locally the per-group logs keep it and the runner's
    # terminal gets a progress line instead of four interleaved test logs.
    forward = os.environ.get("EW_FORWARD_WORKER_OUTPUT") == "1"
    clocks, pumps = [], []

    def cancel(signum, _frame):
        # Never raise here: Popen must finish and register its owned process
        # before cancellation can unwind. This closes the spawn/signal window.
        if not cancelled:
            cancelled.append(signum)

    previous = {sig: signal.signal(sig, cancel) for sig in SIGNALS}
    # Explicit SIG_IGN would auto-reap children. Keep this single-purpose
    # supervisor's children waitable until owned-group cleanup is complete.
    previous[signal.SIGCHLD] = signal.signal(signal.SIGCHLD, signal.SIG_DFL)
    children, handles = [], []
    try:
        for name, required, suites in groups:
            if cancelled:
                raise InterruptedError(f"interrupted by signal {cancelled[0]}")
            prefix = group_dir / name
            app_log = group_dir / (name + "-app-log")
            app_log.mkdir()
            env = dict(os.environ, TEST_RUNNER_EW_APP_LOG_DIRECTORY=str(app_log),
                       TEST_RUNNER_CI=os.environ.get("CI", ""))
            handle = (group_dir / (name + "-driver.log")).open("wb")
            handles.append(handle)
            args = group_selection(name, suites, selected)
            command = [
                "bash", "-c", '. "$1"; shift; ew_run_tests "$@"', "local-test-group",
                str(root / "scripts/lib/xcode-test-run.sh"), opts.products, opts.scheme,
                str(prefix), f"Debug {name} group", required,
                "-parallel-testing-enabled", "NO", *args,
            ]
            print(f"==> Debug {name} group: {prefix}.log", flush=True)
            child = subprocess.Popen(command, cwd=root, env=env, stdin=subprocess.DEVNULL,
                                     stdout=subprocess.PIPE, stderr=subprocess.STDOUT,
                                     start_new_session=True)
            children.append(child)
            # A separate silence clock per worker: one busy worker never keeps a
            # silent sibling alive. Timing starts when the worker starts.
            clock = watch.SilenceClock(f"Debug {name} group")
            clocks.append(clock)
            thread = threading.Thread(target=pump, args=(child.stdout, handle, clock, card, forward), daemon=True)
            thread.start()
            pumps.append(thread)
        pending = set(range(len(children)))
        next_progress = time.monotonic() + PROGRESS_SECONDS
        # #4612: one run answers for every group. A failed or hung group is
        # recorded and the others run to their own end; the lane fails afterwards
        # with every group's failures listed together.
        outcomes = {}
        # A group that has ended or hung is stopped on its own clock while the
        # others keep running: TERM at once, KILL after the grace period. Strays a
        # finished leader left behind, or a hung descendant that ignores TERM, must
        # not keep running (or holding a device) until every sibling ends. The
        # leaders stay unreaped until the final cleanup, so each PGID stays ours.
        kill_due = {}

        def stop_group(index, sig):
            try:
                signal_owned_group(children[index], sig)
            except Exception as error:
                print(f"==> Debug {groups[index][0]} group: stop request failed: {error}", flush=True)

        while pending:
            if cancelled:
                raise InterruptedError(f"interrupted by signal {cancelled[0]}")
            for index, due in tuple(kill_due.items()):
                if time.monotonic() >= due:
                    del kill_due[index]
                    stop_group(index, signal.SIGKILL)
            for index in tuple(pending):
                name = groups[index][0]
                rc = observed_exit(children[index])
                if rc is None:
                    if clocks[index].silent_for() >= limit:
                        text = clocks[index].diagnostic(limit)
                        watch.record_hung(text)
                        print(f"==> HUNG: {text}", flush=True)
                        outcomes[name] = ("hung", text)
                        pending.remove(index)
                        stop_group(index, signal.SIGTERM)
                        kill_due[index] = time.monotonic() + TERMINATION_GRACE_SECONDS
                        if pending:
                            print(f"==> Debug {name} group stopped; other groups keep running", flush=True)
                    continue
                pending.remove(index)
                stop_group(index, signal.SIGTERM)
                kill_due[index] = time.monotonic() + TERMINATION_GRACE_SECONDS
                if rc:
                    outcomes[name] = ("failed", rc)
                    print(f"==> Debug {name} group FAILED (exit {rc})"
                          + ("; other groups keep running" if pending else ""), flush=True)
                    continue
                print(f"==> Debug {name} group completed", flush=True)
            if pending:
                if not forward and time.monotonic() >= next_progress:
                    next_progress = time.monotonic() + PROGRESS_SECONDS
                    print("==> Debug groups running: " + ", ".join(
                        f"{groups[i][0]} (last output {int(clocks[i].silent_for())}s ago, "
                        f"last test {clocks[i].last_test or 'none yet'})" for i in sorted(pending)),
                        flush=True)
                time.sleep(0.05)
        if cancelled:
            raise InterruptedError(f"interrupted by signal {cancelled[0]}")
        # No unbounded wait here: a worker can exit while a descendant keeps its
        # pipe open. The driver logs are diagnostics only (results and the combined
        # log come from each group's own files), and the owned-group cleanup in the
        # finally block below ends such descendants.
        # On a full pass they stay diagnostics only; a group still in kill_due is
        # ended by that cleanup, after the merge (each leader exited cleanly).
        for thread in pumps:
            thread.join(timeout=1)
        if outcomes:
            # The summary reads the driver logs, so give every pump the chance to
            # reach EOF first: KILL what the stopped groups left (they already had
            # TERM), which closes their pipes, then wait up to the grace period.
            for index in tuple(kill_due):
                del kill_due[index]
                stop_group(index, signal.SIGKILL)
            for thread in pumps:
                thread.join(timeout=TERMINATION_GRACE_SECONDS)
            report_failed_groups(groups, outcomes, group_dir, root)
            hung = [detail for kind, detail in outcomes.values() if kind == "hung"]
            names = ", ".join(sorted(outcomes))
            if hung:
                attempt_retry(opts, root, groups, outcomes, group_dir, selected, cancelled,
                              watch, card, limit)  # records why not
                raise Hung(f"{names} did not all finish; first hang: {hung[0]}")
            if cancelled:
                raise InterruptedError(f"interrupted by signal {cancelled[0]}")
            if not attempt_retry(opts, root, groups, outcomes, group_dir, selected, cancelled,
                                 watch, card, limit)["accepted"]:
                raise RuntimeError(f"failed group(s): {names}")
            print("==> Debug groups: every failure passed on its retry; the original results are kept "
                  "and lib/lane-verdict.py judges them with retry.json", flush=True)
        inventories = {name: read_inventory(group_dir / (name + ".xcresult"))
                       for name, _, _ in groups}
        check_group_partition(inventories, groups)
        union = {}
        for cases in inventories.values():
            union.update(cases)
        if cancelled:
            raise InterruptedError(f"interrupted by signal {cancelled[0]}")
        bundles = [group_dir / (name + ".xcresult") for name, _, _ in groups]
        if len(bundles) == 1:
            shutil.copytree(bundles[0], output)
        else:
            subprocess.run(["xcrun", "xcresulttool", "merge", "--output-path", str(output),
                            *(str(bundle) for bundle in bundles)], check=True)
        merged = read_inventory(output)
        if merged != union:
            raise ValueError("merged result does not preserve every original test case and parameter result")
        if cancelled:
            raise InterruptedError(f"interrupted by signal {cancelled[0]}")
        with log.open("wb") as combined:
            for name, _, _ in groups:
                with (group_dir / (name + ".log")).open("rb") as part:
                    shutil.copyfileobj(part, combined)
        summary = " + ".join(f"{len(inventories[name])} {name}" for name, _, _ in groups)
        print(f"==> Debug groups: {summary} test cases; all results preserved", flush=True)
    finally:
        # Reap owned groups before the parent runner can release its validation
        # lock, including launch/parse/merge failures and top-level cancellation.
        original_error = sys.exc_info()[1]
        try:
            stop_children(children)
        except BaseException:
            if original_error is not None:
                print(f"ERROR: original test group failure: {original_error}", file=sys.stderr)
            raise
        finally:
            for thread in pumps:
                thread.join(timeout=TERMINATION_GRACE_SECONDS)
            for child in children:
                if child.stdout:
                    child.stdout.close()
            for handle in handles:
                handle.close()
            for sig, old in previous.items():
                signal.signal(sig, old)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--products", required=True)
    parser.add_argument("--scheme", required=True)
    parser.add_argument("--log", required=True)
    parser.add_argument("--result-bundle", required=True)
    opts = parser.parse_args()
    started = time.monotonic()
    try:
        run_groups(opts)
    except Hung as error:
        print(f"ERROR: Debug test groups: hung: {error}", file=sys.stderr, flush=True)
        return 5
    except BaseException as error:
        print(f"ERROR: Debug test groups: {error}", file=sys.stderr, flush=True)
        return 1
    print(f"==> phase debug grouped execution: {time.monotonic() - started:.3f}s", flush=True)
    return 0


if __name__ == "__main__":
    sys.exit(main())
