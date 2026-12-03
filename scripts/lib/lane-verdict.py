#!/usr/bin/env python3
"""Judge one Xcode test lane from its result bundle (#2401).

Owner for the STRUCTURED half of `ew_lane_verdict`; `lane-verdict.sh` owns the
count guard and the contract, and its header owns the reasoning. This file is
separate for one reason: an inline heredoc inside a shell function cannot be
imported by a test, so it could only be exercised by running a whole lane, and
in practice would never be exercised at all.

Input is the JSON from `xcrun xcresulttool get test-results tests --path <bundle>`
on stdin's named file. Exits 0 when every Test Case carries an accepted result,
1 otherwise, and 1 on any malformed input — a measurement authority fails CLOSED,
because a half-failed judge that prints a verdict looks like a real one.

#5106: with EW_LANE_RETRY_EVIDENCE naming the group supervisor's retry.json, the
refused cases are accepted only when that record is this run's (its run_id equals
EW_TEST_RUN_ID), says every group was proven complete and the retry accepted,
names exactly the refused cases with their original `Failed` result, and the
retry bundle it names, read here again, holds exactly those cases, each Passed
with every parameter row Passed. The original result stays as it is; the
accepted cases are printed as FLAKY. Without the variable nothing changes.
"""

from __future__ import annotations

import json
import os
import sys

# Passed to us so the shell file stays the single place the accepted set is
# stated. Split on newlines, not spaces: "Expected Failure" contains one.
DEFAULT_ACCEPTED = ("Passed", "Skipped", "Expected Failure")


def _accepted() -> frozenset[str]:
    raw = os.environ.get("EW_LANE_ACCEPTED", "")
    # The shell passes a space-joined string for readability at the call site.
    # Reconstruct rather than split, because one member contains a space and a
    # naive split would silently accept the token "Expected" on its own.
    known = {value for value in DEFAULT_ACCEPTED if value in raw}
    return frozenset(known) if known else frozenset(DEFAULT_ACCEPTED)


def _test_cases(node: object, out: list[dict]) -> None:
    if not isinstance(node, dict):
        return
    if node.get("nodeType") == "Test Case":
        out.append(node)
        return
    for child in node.get("children") or []:
        _test_cases(child, out)


def _failure_messages(node: object, out: list[str]) -> None:
    if not isinstance(node, dict):
        return
    if node.get("nodeType") == "Failure Message":
        name = node.get("name")
        if name:
            out.append(str(name))
    for child in node.get("children") or []:
        _failure_messages(child, out)


def _rows_passed(node: dict) -> bool:
    for child in node.get("children") or []:
        if child.get("nodeType") == "Failure Message":
            return False
        if child.get("nodeType") == "Arguments" and child.get("result") != "Passed":
            return False
        if "result" in child and child.get("result") != "Passed":
            return False
        if not _rows_passed(child):
            return False
    return True


def _row_names(node: dict) -> list:
    return sorted(str(child.get("name")) for child in node.get("children") or []
                  if child.get("nodeType") == "Arguments")


def _bundle_cases(node: object, out: list, bundle: str | None = None) -> None:
    """(bundle name, Test Case node) pairs, so a case is named with its test bundle."""
    if not isinstance(node, dict):
        return
    if node.get("nodeType") == "Unit test bundle":
        bundle = node.get("name")
    if node.get("nodeType") == "Test Case":
        out.append((bundle, node))
        return
    for child in node.get("children") or []:
        _bundle_cases(child, out, bundle)


def _qualified(bundle, node) -> str:
    return f"{bundle}/{node.get('nodeIdentifier') or node.get('name')}"


def _retry_problem(path: str, refused: list) -> str | None:
    """None when retry.json accepts exactly these refused (bundle, case) pairs, else why not."""
    import subprocess
    from pathlib import Path

    try:
        with open(path, encoding="utf-8") as handle:
            record = json.load(handle)
    except (OSError, json.JSONDecodeError) as exc:
        return f"unreadable {path}: {exc}"
    if not isinstance(record, dict):
        return "the record is not an object"
    run_id = os.environ.get("EW_TEST_RUN_ID", "")
    if not run_id or record.get("run_id") != run_id:
        return f"the record is from run {record.get('run_id')!r}, not this run {run_id!r}"
    if record.get("accepted") is not True or record.get("completion_proven") is not True:
        return f"the supervisor did not accept the retry ({record.get('reason')})"
    cases = record.get("cases")
    if not isinstance(cases, list) or not cases or len(cases) > 2:
        return "the record names no cases, or more than two"
    named = [f"{c.get('bundle')}/{c.get('node_identifier')}" for c in cases if isinstance(c, dict)]
    if len(named) != len(cases) or len(set(named)) != len(named):
        return "the record's case names are missing or repeated"
    if sorted(named) != sorted(_qualified(b, n) for b, n in refused):
        return f"the record names {sorted(named)}, but the refused cases are {sorted(_qualified(b, n) for b, n in refused)}"
    if any(n.get("result") != "Failed" for _, n in refused) or any(c.get("result") != "Failed" for c in cases):
        return "a refused case is not an ordinary Failed result"
    bundle = record.get("retry_bundle")
    # The supervisor writes it at <log dir>/test-groups-*/retry.xcresult, beside this record.
    if (not isinstance(bundle, str) or Path(bundle).name != "retry.xcresult"
            or Path(bundle).resolve().parent.parent != Path(path).resolve().parent
            or not Path(bundle).resolve().parent.name.startswith("test-groups-")):
        return f"the retry bundle {bundle!r} is not this lane's"
    try:
        out = subprocess.run(["xcrun", "xcresulttool", "get", "test-results", "tests", "--path", bundle],
                             check=True, capture_output=True, text=True, timeout=300).stdout
        retry_payload = json.loads(out)
        retried: list = []
        for root in retry_payload.get("testNodes") or []:
            _bundle_cases(root, retried)
    except Exception as exc:  # fail closed: an unread retry is no evidence
        return f"the retry bundle could not be read: {exc}"
    def any_failure(node: object) -> bool:  # named or not, anywhere
        return isinstance(node, dict) and (node.get("nodeType") == "Failure Message"
                                           or any(any_failure(c) for c in node.get("children") or []))
    if any(any_failure(root) for root in retry_payload.get("testNodes") or []):
        return "the retry bundle reports a failure"
    names = sorted(_qualified(b, n) for b, n in retried)
    if names != sorted(named):
        return f"the retry bundle holds {names}, not exactly {sorted(named)}"
    original = {_qualified(b, n): n for b, n in refused}
    for b, case in retried:
        if case.get("result") != "Passed" or not _rows_passed(case):
            return f"{_qualified(b, case)} did not pass every row on its retry"
        if _row_names(case) != _row_names(original[_qualified(b, case)]):
            return f"{_qualified(b, case)} did not run every original parameter row again"
    return None


def main(argv: list[str]) -> int:
    if len(argv) != 2:
        print("usage: lane-verdict.py <results.json>", file=sys.stderr)
        return 1

    label = os.environ.get("EW_LANE_LABEL", "lane")
    accepted = _accepted()

    try:
        with open(argv[1], encoding="utf-8") as handle:
            payload = json.load(handle)
    except (OSError, json.JSONDecodeError) as exc:
        print(f"ERROR: {label} result payload is unreadable: {exc}", file=sys.stderr)
        return 1

    roots = payload.get("testNodes")
    if not isinstance(roots, list):
        print(f"ERROR: {label} result payload has no testNodes array", file=sys.stderr)
        return 1

    cases: list[dict] = []
    for root in roots:
        _test_cases(root, cases)

    # Zero cases is the same refusal the count guard makes, arrived at from the
    # other side. Both are kept: they can disagree, and a disagreement is itself
    # worth failing on.
    if not cases:
        print(f"ERROR: {label} result bundle contains ZERO test cases", file=sys.stderr)
        return 1

    located: list = []
    for root in roots:
        _bundle_cases(root, located)
    refused = [(b, n) for b, n in located if n.get("result") not in accepted]

    bad: list[tuple[str, object]] = []
    for case in cases:
        identity = case.get("nodeIdentifier") or case.get("name") or "<unnamed test>"
        if case.get("result") not in accepted:
            bad.append((str(identity), case.get("result")))

    evidence = os.environ.get("EW_LANE_RETRY_EVIDENCE", "")
    if bad and evidence:
        problem = _retry_problem(evidence, refused)
        if problem is None:
            for identity, _ in bad:
                print(f"==> {label}: FLAKY: {identity} failed, then passed on one isolated retry")
            print(f"==> {label} result bundle: {len(cases)} test cases, all accepted "
                  f"({len(bad)} after one isolated retry)")
            return 0
        print(f"ERROR: {label} retry evidence not accepted: {problem}", file=sys.stderr)

    if bad:
        # Lead every line with the label, so a mutation control reading this
        # output can tell WHICH check fired rather than only that something did.
        for identity, result in bad[:20]:
            messages: list[str] = []
            for case in cases:
                if (case.get("nodeIdentifier") or case.get("name")) == identity:
                    _failure_messages(case, messages)
                    break
            detail = f" — {messages[0]}" if messages else ""
            print(f"ERROR: {label} result is {result!r}: {identity}{detail}", file=sys.stderr)
        if len(bad) > 20:
            print(f"ERROR: {label} and {len(bad) - 20} more", file=sys.stderr)
        return 1

    print(f"==> {label} result bundle: {len(cases)} test cases, all accepted")
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
