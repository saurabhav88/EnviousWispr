#!/usr/bin/env python3
"""Process-boundary tests of the real local group supervisor and verdict owners."""

import json
import os
from pathlib import Path
import shutil
import signal
import subprocess
import sys
import tempfile
import time
import unittest

HERE = Path(__file__).resolve().parent


class GroupContract(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory(prefix="ew-local-groups-")
        self.addCleanup(self.tmp.cleanup)
        self.root = Path(self.tmp.name)
        (self.root / "scripts/lib").mkdir(parents=True)
        shutil.copyfile(HERE / "local-test-groups.py", self.root / "scripts/local-test-groups.py")
        shutil.copyfile(HERE / "local_test_plan.py", self.root / "scripts/local_test_plan.py")
        for name in ("xcode-test-run.sh", "lane-verdict.sh", "lane-verdict.py", "output-watchdog.py"):
            shutil.copyfile(HERE / "lib" / name, self.root / "scripts/lib" / name)
        self.products = self.root / "products"
        self.products.mkdir()
        (self.products / "EnviousWispr_macosx-arm64.xctestrun").write_text("fixture")
        self.logs = self.root / "build/logs"
        self.logs.mkdir(parents=True)
        self.bin = self.root / "bin"
        self.bin.mkdir()
        # Primary fixture boundary: recorded xcodebuild argv, actual independent
        # processes and signal delivery, literal vendor-shaped result payloads.
        self.executable("xcodebuild", r'''#!/usr/bin/env python3
import json, os, signal, subprocess, sys, time
from pathlib import Path
args = sys.argv[1:]
assert args[0] == 'test-without-building', args
root = Path(os.environ['FIXTURE_ROOT'])
FUNC = os.environ.get('CASE_FUNCTION', 'caseOne()')
def selected_suites(name):
    only = [a.split(':', 1)[1].split('/')[1] for a in args if a.startswith('-only-testing:')]
    if only:
        return [('EnviousWisprTests', only)]
    serial = ['StatefulTests'] + ['ExtraSuite%02d' % i for i in range(int(os.environ.get('EXTRA_SERIAL_SUITES', '0')))]
    return [('EnviousWisprTests', serial), ('EnviousWisprDesktopEffectsTests', ['DesktopTests']), ('EnviousWisprASRTests', ['ASRTests'])]
if '-enumerate-tests' in args:  # #5106: the listing a complete group must match
    out = Path(args[args.index('-test-enumeration-output-path') + 1])
    serial = not any(a.startswith('-only-testing:') for a in args)
    found = [b + '/' + s + '/' + FUNC for b, suites in selected_suites('serial' if serial else 'x') for s in suites]
    group = 'serial' if serial else ('source' if 'DesktopEffectIsolationFreezeTests' in ' '.join(args) else 'worker')
    if os.environ.get('ENUM_EXTRA') == group: found.append('EnviousWisprTests/NeverRan/caseOne()')
    (root / ('enumerate-' + group + '.args.json')).write_text(json.dumps(args))
    out.write_text(json.dumps({'errors': [], 'values': [{'testPlan': 'EnviousWispr', 'disabledTests': [], 'enabledTests': [{'identifier': i} for i in found]}]}))
    sys.exit(0)
name = Path(args[args.index('-resultBundlePath') + 1]).stem
(root / (name + '-args.json')).write_text(json.dumps(args))
(root / (name + '-env.json')).write_text(json.dumps({k: os.environ.get(k) for k in ('TEST_RUNNER_EW_APP_LOG_DIRECTORY', 'TEST_RUNNER_CI')}))
(root / (name + '.started')).write_text(str(os.getpid()))
(root / (name + '-group.pid')).write_text(str(os.getpgrp()))
peers = os.environ.get('EXPECTED_GROUPS', 'source,serial').split(',')
is_delay = os.environ.get('DELAY_GROUP') == name
if is_delay: print('still working', flush=True)
last_beat = time.monotonic()
deadline = time.monotonic() + 25
while not all((root / (peer + '.started')).exists() for peer in peers):
    if time.monotonic() > deadline: sys.exit(91)
    if is_delay and time.monotonic() - last_beat >= 0.5:
        print('still working', flush=True)
        last_beat = time.monotonic()
    time.sleep(0.01)
if os.environ.get('HOLD_GROUP') == name:
    child_code = 'import os,signal,sys,time; from pathlib import Path; '
    if os.environ.get('IGNORE_CHILD_TERM'): child_code += 'signal.signal(signal.SIGTERM, signal.SIG_IGN); '
    child_code += 'Path(sys.argv[1]).write_text(str(os.getpid())); time.sleep(60)'
    child = subprocess.Popen([sys.executable, '-c', child_code, str(root / 'grandchild.pid')])
    while True: time.sleep(0.05)
if os.environ.get('FAIL_GROUP') == name: sys.exit(65)
if is_delay:
    end = time.monotonic() + float(os.environ.get('DELAY_SECONDS', '1.5'))
    while time.monotonic() < end:  # keep printing: this group is busy, not silent
        print('still working', flush=True); time.sleep(0.5)
    marker = root / 'grandchild.pid'
    if marker.exists():
        # A zombie has run its last instruction; Linux containers whose PID 1
        # reaps slowly keep one listed, so only a non-zombie state is alive.
        ps = subprocess.run(['ps', '-o', 'stat=', '-p', marker.read_text().strip()],
                            capture_output=True, text=True).stdout.strip()
        state = 'alive' if ps and not ps.startswith('Z') else 'gone'
        (root / 'grandchild-at-peer-end').write_text(state)
target = 'EnviousWisprTests'
suites = [a.split(':', 1)[1].split('/')[1] for a in args if a.startswith('-only-testing:')]
if name == 'retry' and os.environ.get('RETRY_EXTRA'): suites.append('Bystander')
if os.environ.get('MISSING_SUITE') and suites: suites.pop()
groups = [(target, suites)] if name != 'serial' else [(target, ['StatefulTests']), ('EnviousWisprDesktopEffectsTests', ['DesktopTests']), ('EnviousWisprASRTests', ['ASRTests'])]
if os.environ.get('LEAK_SOURCE') and name == 'serial': groups[0][1].append('DesktopEffectIsolationFreezeTests')
if name == 'serial': groups[0][1].extend('ExtraSuite%02d' % i for i in range(int(os.environ.get('EXTRA_SERIAL_SUITES', '0'))))
bundles = []
for bundle, suite_names in groups:
    cases = []
    for suite in suite_names:
        identity = bundle + '/' + suite + '/' + FUNC
        failing = name in os.environ.get('FAIL_VERDICT', '').split(',') and (
            not os.environ.get('FAIL_SUITES') or suite in os.environ['FAIL_SUITES'].split(','))
        if name == 'retry':
            failing = os.environ.get('RETRY_RESULT') == 'Failed'
        result = 'Failed' if failing else 'Passed'
        children = [] if ((name == 'retry' and os.environ.get('RETRY_DROP_ROWS')) or os.environ.get('NO_ROWS')) else [{'nodeType': 'Arguments', 'name': 'input: 1', 'result': result}]
        if failing: children.append({'nodeType': 'Failure Message', 'name': os.environ.get('FAIL_MESSAGE', 'Expectation failed: (a → 1) == (b → 2)')})
        if os.environ.get('PASSED_CRASH') == name and not failing: children.append({'nodeType': 'Failure Message', 'name': 'Test crashed with signal trap.'})
        if os.environ.get('RETRY_NOTE') and name == 'retry': children.append({'nodeType': 'Failure Message', 'name': os.environ['RETRY_NOTE']})
        cases.append({'nodeType': 'Test Case', 'name': 'a real case', 'nodeIdentifier': suite + '/' + FUNC, 'nodeIdentifierURL': 'test://com.apple.xcode/Fixture/' + identity, 'result': result, 'children': children})
    if os.environ.get('ODD_SIBLING') == 'failed-row' and name == 'source': cases.append({'nodeType': 'Test Case', 'name': 'odd', 'nodeIdentifier': 'Sib/odd(value:)', 'nodeIdentifierURL': 'test://com.apple.xcode/Fixture/' + bundle + '/Sib/odd(value:)', 'result': 'Passed', 'children': [{'nodeType': 'Arguments', 'name': 'value: 1', 'result': 'Failed'}]})
    if os.environ.get('ODD_SIBLING') == 'url-only' and name == 'source': cases.append({'nodeType': 'Test Case', 'name': 'odd', 'nodeIdentifierURL': 'test://com.apple.xcode/Fixture/' + bundle + '/Sib/odd(value:)', 'result': 'Passed', 'children': []})
    if os.environ.get('ODD_SIBLING') == 'unnamed-issue' and name == 'source': cases.append({'nodeType': 'Failure Message'})
    if os.environ.get('ROWLESS_SIBLING') == name: cases.append({'nodeType': 'Test Case', 'name': 'rows', 'nodeIdentifier': 'Sib/rows(value:)', 'nodeIdentifierURL': 'test://com.apple.xcode/Fixture/' + bundle + '/Sib/rows(value:)', 'result': 'Passed', 'children': []})
    if os.environ.get('BUNDLE_ISSUE') == name: cases.append({'nodeType': 'Failure Message', 'name': os.environ.get('BUNDLE_ISSUE_TEXT', 'Test crashed with signal trap.')})
    bundles.append({'nodeType': 'Unit test bundle', 'name': bundle, 'children': cases})
if os.environ.get('DUPLICATE_IDENTITY') and name == 'source': bundles[0]['children'].append(dict(bundles[0]['children'][0]))
bundle = Path(args[args.index('-resultBundlePath') + 1]); bundle.mkdir()
(bundle / 'result.json').write_text(json.dumps({'testNodes': [{'nodeType': 'Test Plan', 'children': bundles}]}))
if os.environ.get('PRINT_MARKER') == name: print('Restarting after unexpected exit, crash, or test timeout')
print('Test run with ' + str(sum(len([c for c in b['children'] if c['nodeType'] == 'Test Case']) for b in bundles)) + ' tests passed.')
(root / (name + '.finished')).write_text('finished')
if os.environ.get('XCODEBUILD_RC_GROUP') == name: sys.exit(int(os.environ['XCODEBUILD_RC']))
# Like xcodebuild: exit 65 when tests ran to their end and some failed.
if any(c.get('result') == 'Failed' for b in bundles for c in b['children']): sys.exit(65)
''')
        self.executable("xcrun", r'''#!/usr/bin/env python3
import json, os, sys
from pathlib import Path
args = sys.argv[1:]
assert args[0] == 'xcresulttool', args
if args[1] == 'get':
    bundle = Path(args[args.index('--path') + 1])
    print((bundle / 'result.json').read_text()); sys.exit(0)
assert args[1:3] == ['merge', '--output-path'], args
if len(args[4:]) < 2:
    sys.exit(64)  # xcresulttool requires at least two input bundles.
if os.environ.get('FAIL_MERGE'): sys.exit(70)
output = Path(args[3]); output.mkdir()
roots = []
for path in args[4:]: roots.extend(json.loads((Path(path) / 'result.json').read_text())['testNodes'])
if os.environ.get('DROP_MERGED_CASE'): roots[0]['children'][0]['children'].pop()
# Xcode may give merged results another run-specific URL prefix.
def rewrite(node):
    if 'nodeIdentifierURL' in node: node['nodeIdentifierURL'] = node['nodeIdentifierURL'].replace('/Fixture/', '/MergedRun/')
    for child in node.get('children', []): rewrite(child)
for node in roots: rewrite(node)
if os.environ.get('DROP_PARAMETER'): roots[0]['children'][0]['children'][0]['children'] = []
(output / 'result.json').write_text(json.dumps({'testNodes': roots}))
''')
        self.env = dict(os.environ, PATH=str(self.bin) + os.pathsep + os.environ["PATH"],
                        FIXTURE_ROOT=str(self.root), CI="")
        for key in ("HOLD_GROUP", "FAIL_GROUP", "FAIL_VERDICT", "MISSING_SUITE", "LEAK_SOURCE",
                    "FAIL_MERGE", "DROP_MERGED_CASE", "FAIL_SUITES", "FAIL_MESSAGE", "RETRY_RESULT",
                    "RETRY_EXTRA", "ENUM_EXTRA", "RETRY_DROP_ROWS", "NO_ROWS", "CASE_FUNCTION", "PASSED_CRASH", "RETRY_NOTE", "ROWLESS_SIBLING", "ODD_SIBLING", "BUNDLE_ISSUE", "BUNDLE_ISSUE_TEXT", "PRINT_MARKER", "XCODEBUILD_RC_GROUP", "XCODEBUILD_RC", "EW_TEST_RUN_ID", "EW_LANE_RETRY_EVIDENCE", "DROP_PARAMETER", "DUPLICATE_IDENTITY", "IGNORE_CHILD_TERM", "DELAY_GROUP", "DELAY_SECONDS", "EXTRA_SERIAL_SUITES", "EW_NO_OUTPUT_LIMIT_SECS", "EW_HUNG_MARKER",
                    "EXPECTED_GROUPS", "TEST_RUNNER_EW_WRITE_TEST_INVENTORY_BASELINE",
                    "TEST_RUNNER_EW_REAL_BOUNDARY", "EW_LOCAL_TEST_WORKERS"):
            self.env.pop(key, None)
        self.command = [sys.executable, str(self.root / "scripts/local-test-groups.py"),
                        "--products", str(self.products), "--scheme", "EnviousWispr",
                        "--log", str(self.logs / "combined.log"),
                        "--result-bundle", str(self.logs / "complete.xcresult")]

    def executable(self, name, source):
        path = self.bin / name
        path.write_text(source)
        path.chmod(0o755)

    def run_groups(self, rc=0, timeout=45, **env):
        result = subprocess.run(self.command, env=dict(self.env, **env), capture_output=True,
                                text=True, timeout=timeout)
        self.assertEqual(result.returncode, rc, result.stdout + result.stderr)
        return result

    def test_real_workers_overlap_and_use_complementary_exact_selections(self):
        result = self.run_groups()
        source = json.loads((self.root / "source-args.json").read_text())
        serial = json.loads((self.root / "serial-args.json").read_text())
        expected = ["EnviousWisprTests/" + suite for suite in (
            "DesktopEffectIsolationFreezeTests", "ProviderSetupCredentialOwnershipTests",
            "SettingsMapRegistrationTests", "SentryScopeWriterFreezeTests")]
        self.assertEqual([a for a in source if a.startswith("-only-testing:")],
                         ["-only-testing:" + name for name in expected])
        self.assertEqual([a for a in serial if a.startswith("-skip-testing:")],
                         ["-skip-testing:" + name for name in expected])
        self.assertIn("4 source + 3 serial test cases; all results preserved", result.stdout)
        self.assertEqual((self.logs / "combined.log").read_text().count("Test run with"), 2)
        self.assertTrue((self.logs / "complete.xcresult/result.json").exists())
        envs = [json.loads((self.root / (name + "-env.json")).read_text()) for name in ("source", "serial")]
        self.assertNotEqual(envs[0]["TEST_RUNNER_EW_APP_LOG_DIRECTORY"],
                            envs[1]["TEST_RUNNER_EW_APP_LOG_DIRECTORY"])
        self.assertEqual([e["TEST_RUNNER_CI"] for e in envs], ["", ""])
        for args in (source, serial):
            self.assertEqual(args[args.index("-parallel-testing-enabled") + 1], "NO")

    def four_worker_profile(self):
        (self.root / "Tests/EnviousWisprTests").mkdir(parents=True)
        profile = {"schema": 2, "slots": 4,
                   "costs": {"__protected__": 100}, "blocks": []}
        for name in ("A", "B", "C"):
            path = self.root / "Tests/EnviousWisprTests" / (name + ".swift")
            path.write_text("struct " + name + " {}\n")
            suite = "EnviousWisprTests/" + name
            profile["costs"][suite] = 100
            profile["blocks"].append({"suites": [{"suite": suite,
                "file": "Tests/EnviousWisprTests/" + path.name}]})
        (self.root / "scripts/local-test-costs.json").write_text(json.dumps(profile))

    def test_four_workers_use_disjoint_outputs_and_preserve_all_results(self):
        self.four_worker_profile()
        names = ["serial", "worker-1", "worker-2", "worker-3"]
        result = self.run_groups(EXPECTED_GROUPS=",".join(names))
        self.assertEqual((self.logs / "combined.log").read_text().count("Test run with"), 4)
        envs = [json.loads((self.root / (n + "-env.json")).read_text()) for n in names]
        self.assertEqual(len({e["TEST_RUNNER_EW_APP_LOG_DIRECTORY"] for e in envs}), 4)
        all_selected = []
        for name in names[1:]:
            args = json.loads((self.root / (name + "-args.json")).read_text())
            self.assertEqual(args[args.index("-parallel-testing-enabled") + 1], "NO")
            all_selected.extend(a.removeprefix("-only-testing:") for a in args
                                if a.startswith("-only-testing:"))
        serial = json.loads((self.root / "serial-args.json").read_text())
        skipped = [a.removeprefix("-skip-testing:") for a in serial if a.startswith("-skip-testing:")]
        self.assertEqual(sorted(all_selected), sorted(skipped))
        self.assertEqual(len(set(all_selected)), 3)
        self.assertIn("all results preserved", result.stdout)

    def test_failure_in_a_new_worker_rejects_the_whole_run(self):
        self.four_worker_profile()
        self.run_groups(rc=1, EXPECTED_GROUPS="serial,worker-1,worker-2,worker-3", FAIL_GROUP="worker-2")
        self.assertFalse((self.logs / "combined.log").exists())

    def test_writer_mode_is_one_process_without_skip_selections(self):
        self.four_worker_profile()
        self.run_groups(EXPECTED_GROUPS="serial", TEST_RUNNER_EW_WRITE_TEST_INVENTORY_BASELINE="1")
        args = json.loads((self.root / "serial-args.json").read_text())
        self.assertFalse(any(a.startswith(("-skip-testing:", "-only-testing:")) for a in args))
        self.assertFalse((self.root / "worker-1.started").exists())

    def test_real_boundary_mode_is_one_process_without_skip_selections(self):
        # #4279: real-model and GPU tests in tagged suites must never run beside the protected worker.
        self.four_worker_profile()
        self.run_groups(EXPECTED_GROUPS="serial", TEST_RUNNER_EW_REAL_BOUNDARY="1")
        args = json.loads((self.root / "serial-args.json").read_text())
        self.assertFalse(any(a.startswith(("-skip-testing:", "-only-testing:")) for a in args))
        self.assertFalse((self.root / "worker-1.started").exists())

    def test_either_worker_failure_fails_the_complete_run(self):
        for name in ("source", "serial"):
            with self.subTest(group=name):
                self.run_groups(rc=1, FAIL_GROUP=name)
                self.assertFalse((self.logs / "combined.log").exists())

    def test_a_failed_group_never_stops_the_other_groups(self):
        # #4612: the source group fails at once; the serial group fails later.
        # Both run to their own end and both failing tests are listed together.
        result = self.run_groups(rc=1, FAIL_GROUP="source", DELAY_GROUP="serial", FAIL_VERDICT="serial")
        self.assertTrue((self.root / "serial.finished").exists(), result.stdout + result.stderr)
        self.assertIn("Debug source group FAILED (exit 1); other groups keep running", result.stdout)
        self.assertIn("Debug serial group FAILED (exit 1)", result.stdout)
        summary = result.stdout[result.stdout.index("==> Failing tests from all groups:"):]
        self.assertIn("ERROR: Debug source group failed (xcodebuild rc=65, verdict rc=1)", summary)
        self.assertIn("ERROR: Debug serial group result is 'Failed': StatefulTests/caseOne()", summary)
        self.assertIn("failed group(s): serial, source", result.stderr)
        self.assertFalse((self.logs / "combined.log").exists())

    def test_failing_tests_from_two_groups_are_listed_together(self):
        result = self.run_groups(rc=1, FAIL_VERDICT="source,serial")
        summary = result.stdout[result.stdout.index("==> Failing tests from all groups:"):]
        for line in ("ERROR: Debug source group result is 'Failed': DesktopEffectIsolationFreezeTests/caseOne()",
                     "ERROR: Debug serial group result is 'Failed': StatefulTests/caseOne()",
                     "ERROR: Debug serial group result is 'Failed': ASRTests/caseOne()"):
            self.assertIn(line, summary)
        self.assertIn("==>   source: FAILED (exit 1)", result.stdout)
        self.assertIn("==>   serial: FAILED (exit 1)", result.stdout)

    def test_more_than_twenty_failures_in_one_group_are_all_listed(self):
        # The verdict owner names 20 cases then "and N more"; the summary lists the rest.
        result = self.run_groups(rc=1, FAIL_VERDICT="serial", EXTRA_SERIAL_SUITES="22")
        summary = result.stdout[result.stdout.index("==> Failing tests from all groups:"):]
        self.assertIn("ERROR: Debug serial group and 5 more", summary)
        self.assertIn("ERROR: Debug serial group full failing list:", summary)
        full = summary[summary.index("full failing list:"):]
        for suite in ["StatefulTests"] + ["ExtraSuite%02d" % i for i in range(22)]:
            self.assertIn(f"result is 'Failed': {suite}/caseOne()", full)

    def wait_stopped_state(self, pid, grace=5.0):
        """Allow kernel teardown after SIGKILL under load while still catching 60s survivors."""
        deadline = time.monotonic() + grace
        while True:
            state = subprocess.run(["ps", "-o", "stat=", "-p", str(pid)],
                                   capture_output=True, text=True).stdout.strip()
            if not state or state.startswith("Z") or time.monotonic() >= deadline:
                return state
            time.sleep(0.05)

    def test_a_hung_group_is_stopped_while_the_others_still_report(self):
        marker = self.root / "hung-marker"
        marker.write_text("")
        result = self.run_groups(rc=5, HOLD_GROUP="serial", FAIL_VERDICT="source",
                                 EW_NO_OUTPUT_LIMIT_SECS="6", EW_HUNG_MARKER=str(marker))
        self.assertIn("==> HUNG: no output for 6 s in Debug serial group", result.stdout)
        self.assertIn("==>   serial: HUNG (", result.stdout)
        self.assertIn("ERROR: Debug source group result is 'Failed'", result.stdout)
        self.assertIn("ERROR: Debug serial group printed no verdict", result.stdout)
        self.assertIn("in Debug serial group", marker.read_text())
        grandchild = int((self.root / "grandchild.pid").read_text())
        state = self.wait_stopped_state(grandchild)
        self.assertTrue(not state or state.startswith("Z"), f"hung group's process survived: {state}")

    def test_a_hung_descendant_that_ignores_term_is_killed_before_siblings_end(self):
        # PR #4613 cloud review: the hung group gets KILL on its own deadline
        # (limit 6 s + 10 s grace), not only in the final cleanup after the
        # still-running sibling (20 s) ends.
        result = self.run_groups(rc=5, timeout=45, HOLD_GROUP="serial", IGNORE_CHILD_TERM="1",
                                 EW_NO_OUTPUT_LIMIT_SECS="6", DELAY_GROUP="source", DELAY_SECONDS="20")
        self.assertIn("==> HUNG: no output for 6 s in Debug serial group", result.stdout)
        self.assertEqual((self.root / "grandchild-at-peer-end").read_text(), "gone",
                         result.stdout + result.stderr)

    # --- #5106: one isolated retry -------------------------------------------------------
    def retry_record(self):
        return json.loads((self.logs / "retry.json").read_text())

    def judge(self, **env):
        payload = self.root / "complete.json"
        payload.write_text((self.logs / "complete.xcresult/result.json").read_text())
        return subprocess.run([sys.executable, str(self.root / "scripts/lib/lane-verdict.py"), str(payload)],
                              env=dict(self.env, EW_LANE_LABEL="Debug lane", **env),
                              capture_output=True, text=True)

    def test_one_assertion_failure_that_passes_on_retry_is_accepted_and_named(self):
        result = self.run_groups(FAIL_VERDICT="serial", FAIL_SUITES="StatefulTests", EW_TEST_RUN_ID="run-1",
                                 NO_ROWS="1")
        self.assertIn("==> FLAKY: EnviousWisprTests/StatefulTests/caseOne() failed, then passed", result.stdout)
        record = self.retry_record()
        self.assertEqual((record["run_id"], record["accepted"], record["completion_proven"]), ("run-1", True, True))
        self.assertEqual([(c["bundle"], c["node_identifier"]) for c in record["cases"]],
                         [("EnviousWisprTests", "StatefulTests/caseOne()")])
        self.assertEqual(record["completion"]["serial"], {"enumerated": 3, "inventory": 3, "missing": [], "extra": []})
        args = json.loads((self.root / "retry-args.json").read_text())
        self.assertEqual([a for a in args if a.startswith("-only-testing:")],
                         ["-only-testing:EnviousWisprTests/StatefulTests/caseOne()"])
        enumerated = json.loads((self.root / "enumerate-serial.args.json").read_text())
        self.assertEqual(sorted(a for a in enumerated if a.startswith("-skip-testing:")),
                         sorted(a for a in json.loads((self.root / "serial-args.json").read_text())
                                if a.startswith("-skip-testing:")))
        # The merged result keeps the original failure; the judge accepts it only with this run's record.
        self.assertTrue((self.logs / "combined.log").exists())
        evidence = str(self.logs / "retry.json")
        accepted = self.judge(EW_LANE_RETRY_EVIDENCE=evidence, EW_TEST_RUN_ID="run-1")
        self.assertEqual(accepted.returncode, 0, accepted.stdout + accepted.stderr)
        self.assertIn("FLAKY: StatefulTests/caseOne()", accepted.stdout)
        self.assertEqual(self.judge().returncode, 1)
        other = self.judge(EW_LANE_RETRY_EVIDENCE=evidence, EW_TEST_RUN_ID="run-2")
        self.assertEqual(other.returncode, 1)
        self.assertIn("not this run", other.stderr)
        tampered = self.logs / "tampered.json"
        tampered.write_text(json.dumps(dict(record, cases=record["cases"] + [dict(record["cases"][0], node_identifier="ASRTests/caseOne()")])))
        self.assertEqual(self.judge(EW_LANE_RETRY_EVIDENCE=str(tampered), EW_TEST_RUN_ID="run-1").returncode, 1)
        # Same case name in another bundle, or a retry bundle outside this lane: refused.
        tampered.write_text(json.dumps(dict(record, cases=[dict(record["cases"][0], bundle="EnviousWisprASRTests")])))
        self.assertIn("refused cases are", self.judge(EW_LANE_RETRY_EVIDENCE=str(tampered), EW_TEST_RUN_ID="run-1").stderr)
        foreign = self.root / "elsewhere/test-groups-x/retry.xcresult"
        shutil.copytree(Path(record["retry_bundle"]), foreign)
        tampered.write_text(json.dumps(dict(record, retry_bundle=str(foreign))))
        self.assertIn("is not this lane's", self.judge(EW_LANE_RETRY_EVIDENCE=str(tampered), EW_TEST_RUN_ID="run-1").stderr)

    def test_a_case_that_fails_its_retry_fails_the_run(self):
        self.run_groups(rc=1, FAIL_VERDICT="serial", FAIL_SUITES="StatefulTests", RETRY_RESULT="Failed", NO_ROWS="1")
        record = self.retry_record()
        self.assertFalse(record["accepted"])
        self.assertIn("failed again", record["reason"])
        self.assertFalse((self.logs / "combined.log").exists())

    def test_a_parameterized_case_that_passes_its_retry_is_diagnostic_only(self):
        self.run_groups(rc=1, FAIL_VERDICT="serial", FAIL_SUITES="StatefulTests")
        record = self.retry_record()
        self.assertEqual(record["cases"][0]["retry_result"], "Passed")  # it ran and is recorded
        self.assertFalse(record["accepted"])
        self.assertIn("rows cannot be proven complete", record["reason"])

    def test_a_silent_retry_is_stopped_as_hung(self):
        marker = self.root / "hung-marker"
        marker.write_text("")
        result = self.run_groups(rc=5, timeout=45, FAIL_VERDICT="serial", FAIL_SUITES="StatefulTests", NO_ROWS="1",
                                 HOLD_GROUP="retry", EW_NO_OUTPUT_LIMIT_SECS="6", EW_HUNG_MARKER=str(marker))
        self.assertIn("==> HUNG: no output for 6 s in Debug retry", result.stdout)
        self.assertIn("the retry hung", self.retry_record()["reason"])
        grandchild = self.root / "grandchild.pid"
        if grandchild.exists():
            state = subprocess.run(["ps", "-o", "stat=", "-p", grandchild.read_text().strip()],
                                   capture_output=True, text=True).stdout.strip()
            self.assertTrue(not state or state.startswith("Z"), f"the retry's process survived: {state}")

    def test_a_parameterized_function_with_no_reported_rows_is_diagnostic_only(self):
        self.run_groups(rc=1, FAIL_VERDICT="serial", FAIL_SUITES="StatefulTests", NO_ROWS="1",
                        CASE_FUNCTION="caseOne(value:)")
        self.assertIn("no rows", self.retry_record()["reason"])

    def test_a_crash_marker_in_any_group_output_rules_out_a_retry(self):
        self.run_groups(rc=1, FAIL_VERDICT="serial", FAIL_SUITES="StatefulTests", NO_ROWS="1", PRINT_MARKER="source")
        self.assertIn("output reports", self.retry_record()["reason"])
        self.assertFalse((self.root / "retry-args.json").exists())

    def test_a_run_level_issue_in_any_result_rules_out_a_retry(self):
        self.run_groups(rc=1, FAIL_VERDICT="serial", FAIL_SUITES="StatefulTests", NO_ROWS="1", BUNDLE_ISSUE="source",
                        BUNDLE_ISSUE_TEXT="Something else went wrong")
        self.assertIn("result reports", self.retry_record()["reason"])
        self.assertFalse((self.root / "retry-args.json").exists())

    def test_a_run_level_assertion_is_never_covered_by_a_retry(self):
        self.run_groups(rc=1, FAIL_VERDICT="serial", FAIL_SUITES="StatefulTests", NO_ROWS="1", BUNDLE_ISSUE="source",
                        BUNDLE_ISSUE_TEXT="Issue recorded: outside any test")
        self.assertIn("run-level issue", self.retry_record()["reason"])

    def test_a_crash_under_a_passed_case_rules_out_a_retry(self):
        self.run_groups(rc=1, FAIL_VERDICT="serial", FAIL_SUITES="StatefulTests", NO_ROWS="1", PASSED_CRASH="source")
        self.assertIn("crash or cancellation", self.retry_record()["reason"])

    def test_a_rowless_parameterized_sibling_rules_out_a_retry(self):
        self.run_groups(rc=1, FAIL_VERDICT="serial", FAIL_SUITES="StatefulTests", NO_ROWS="1", ROWLESS_SIBLING="source",
                        MISSING_SUITE="")
        self.assertIn("parameterized case with no rows", self.retry_record()["reason"])

    def test_a_retry_carrying_its_own_failure_message_is_refused(self):
        self.run_groups(rc=1, FAIL_VERDICT="serial", FAIL_SUITES="StatefulTests", NO_ROWS="1",
                        RETRY_NOTE="Issue recorded: during the retry")
        self.assertIn("the retry reports", self.retry_record()["reason"])

    def test_contradictory_or_unnamed_evidence_rules_out_a_retry(self):
        for odd, reason in (("failed-row", "a row that says 'Failed'"),
                            ("url-only", "parameterized case with no rows"),
                            ("unnamed-issue", "no message")):
            with self.subTest(odd=odd):
                for leftover in self.root.glob("*.started"):
                    leftover.unlink()
                for leftover in list(self.logs.iterdir()):
                    shutil.rmtree(leftover) if leftover.is_dir() else leftover.unlink()
                self.run_groups(rc=1, FAIL_VERDICT="serial", FAIL_SUITES="StatefulTests", NO_ROWS="1", ODD_SIBLING=odd)
                self.assertIn(reason, self.retry_record()["reason"])

    def test_a_retry_that_drops_parameter_rows_is_refused(self):
        self.run_groups(rc=1, FAIL_VERDICT="serial", FAIL_SUITES="StatefulTests", RETRY_DROP_ROWS="1")
        self.assertIn("every parameter row", self.retry_record()["reason"])

    def test_a_group_stopped_by_a_signal_is_never_retried(self):
        # A complete-looking result with one assertion failure, but xcodebuild was killed.
        self.run_groups(rc=1, FAIL_VERDICT="serial", FAIL_SUITES="StatefulTests",
                        XCODEBUILD_RC_GROUP="serial", XCODEBUILD_RC="143")
        self.assertIn("test failures alone", self.retry_record()["reason"])
        self.assertFalse((self.root / "retry-args.json").exists())

    def test_a_retry_whose_xcodebuild_fails_is_refused(self):
        self.run_groups(rc=1, FAIL_VERDICT="serial", FAIL_SUITES="StatefulTests",
                        XCODEBUILD_RC_GROUP="retry", XCODEBUILD_RC="70", NO_ROWS="1")
        self.assertIn("exited", self.retry_record()["reason"])

    def test_a_retry_that_runs_other_cases_is_refused(self):
        self.run_groups(rc=1, FAIL_VERDICT="serial", FAIL_SUITES="StatefulTests", RETRY_EXTRA="1")
        self.assertIn("beyond or short", self.retry_record()["reason"])

    def test_a_truncated_group_makes_the_retry_diagnostic_only(self):
        result = self.run_groups(rc=1, FAIL_VERDICT="serial", FAIL_SUITES="StatefulTests", ENUM_EXTRA="source",
                                 NO_ROWS="1")
        record = self.retry_record()
        self.assertFalse(record["completion_proven"])
        self.assertFalse(record["accepted"])
        self.assertEqual(record["completion"]["source"]["missing"], ["EnviousWisprTests/NeverRan/caseOne()"])
        self.assertIn("==> FLAKY:", result.stdout)  # it still ran and says what it found
        self.assertIn("diagnostic only", record["reason"])

    def test_a_crash_is_never_retried(self):
        self.run_groups(rc=1, FAIL_VERDICT="serial", FAIL_SUITES="StatefulTests",
                        FAIL_MESSAGE="Test crashed with signal trap.")
        self.assertIn("Test crashed with signal", self.retry_record()["reason"])
        self.assertFalse((self.root / "retry-args.json").exists())

    def test_more_than_two_failures_are_never_retried(self):
        self.run_groups(rc=1, FAIL_VERDICT="serial")
        record = self.retry_record()
        self.assertEqual(len(record["cases"]), 3)
        self.assertIn("at most 2", record["reason"])
        self.assertFalse((self.root / "retry-args.json").exists())

    def test_a_group_with_no_failing_case_is_a_setup_error(self):
        self.run_groups(rc=1, FAIL_GROUP="source", FAIL_VERDICT="serial", FAIL_SUITES="StatefulTests")
        self.assertFalse((self.root / "retry-args.json").exists())
        self.assertFalse(self.retry_record()["accepted"])

    def test_an_older_retry_record_is_removed_before_the_run(self):
        (self.logs / "retry.json").write_text(json.dumps({"accepted": True}))
        self.run_groups()
        self.assertFalse((self.logs / "retry.json").exists())

    def test_structured_failure_is_not_hidden_by_successful_worker_exit(self):
        self.run_groups(rc=1, FAIL_VERDICT="source")
        self.assertFalse((self.logs / "complete.xcresult").exists())

    def test_every_selected_suite_must_appear(self):
        self.assertIn("missing=", self.run_groups(rc=1, MISSING_SUITE="1").stderr)

    def test_duplicate_normalized_case_identity_fails_without_combined_log(self):
        self.assertIn("duplicate test case", self.run_groups(rc=1, DUPLICATE_IDENTITY="1").stderr)
        self.assertFalse((self.logs / "combined.log").exists())

    def test_source_suite_cannot_also_run_in_remainder(self):
        self.assertIn("also ran", self.run_groups(rc=1, LEAK_SOURCE="1").stderr)

    def test_merge_failure_has_no_complete_log(self):
        self.run_groups(rc=1, FAIL_MERGE="1")
        self.assertFalse((self.logs / "combined.log").exists())

    def test_merge_must_preserve_case_and_parameter_results(self):
        self.assertIn("every original", self.run_groups(rc=1, DROP_PARAMETER="1").stderr)

    def test_merge_cannot_drop_a_whole_case(self):
        self.assertIn("every original", self.run_groups(rc=1, DROP_MERGED_CASE="1").stderr)

    def test_existing_named_result_is_never_replaced(self):
        output = self.logs / "complete.xcresult"
        output.mkdir()
        marker = output / "keep"
        marker.write_text("existing")
        self.run_groups(rc=1)
        self.assertEqual(marker.read_text(), "existing")
        self.assertFalse((self.root / "source.started").exists())

    def test_missing_xctestrun_fails_closed(self):
        (self.products / "EnviousWispr_macosx-arm64.xctestrun").unlink()
        self.run_groups(rc=1)
        self.assertFalse((self.logs / "combined.log").exists())

    def test_completed_leader_stays_reserved_until_peer_cleanup(self):
        proc = subprocess.Popen(self.command, env=dict(self.env, HOLD_GROUP="serial"),
                                stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True)
        try:
            finished = self.root / "source.finished"
            deadline = time.monotonic() + 25
            while not finished.exists() and time.monotonic() < deadline:
                time.sleep(0.01)  # deadline-fallback: source body completion signal
            self.assertTrue(finished.exists())
            leader = int((self.root / "source-group.pid").read_text())
            state = "running"
            while time.monotonic() < deadline:
                result = subprocess.run(["ps", "-o", "stat=", "-p", str(leader)],
                                        capture_output=True, text=True)
                state = result.stdout.strip()
                if not state or state.startswith("Z"):
                    break
                time.sleep(0.01)  # deadline-fallback: leader's actual OS exit state
            self.assertTrue(state.startswith("Z"), f"completed leader lost its reservation: {state!r}")
            self.assertIsNone(proc.poll(), "peer should still be held")
            proc.terminate()
            proc.communicate(timeout=45)
            state = subprocess.run(["ps", "-o", "stat=", "-p", str(leader)],
                                   capture_output=True, text=True).stdout.strip()
            self.assertEqual(state, "", "cleanup must reap the reserved leader")
        finally:
            if proc.poll() is None:
                proc.terminate()
                proc.communicate(timeout=45)

    def test_cancellation_reaps_workers_and_their_descendants(self):
        self.cancellation_reaps(False)

    def test_cancellation_stops_a_descendant_that_ignores_term(self):
        self.cancellation_reaps(True)

    def cancellation_reaps(self, ignores_term):
        child_env = dict(self.env, HOLD_GROUP="serial")
        if ignores_term:
            child_env["IGNORE_CHILD_TERM"] = "1"
        proc = subprocess.Popen(self.command, env=child_env,
                                stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True)
        try:
            marker = self.root / "grandchild.pid"
            deadline = time.monotonic() + 25
            while not marker.exists() and time.monotonic() < deadline:
                time.sleep(0.01)
            self.assertTrue(marker.exists())
            proc.send_signal(signal.SIGTERM)
            out, _ = proc.communicate(timeout=45)
            self.assertNotEqual(proc.returncode, 0, out)
            self.assertFalse((self.logs / "combined.log").exists())
            pids = [int(marker.read_text()), int((self.root / "serial.started").read_text())]
            for pid in pids:
                state = self.wait_stopped_state(pid)
                self.assertTrue(not state or state.startswith("Z"),
                                f"owned process {pid} survived cancellation: {state}")
        finally:
            if proc.poll() is None:
                proc.terminate()
                proc.communicate(timeout=45)



class GroupSignalCensus(unittest.TestCase):
    """#4612: Darwin killpg says EPERM when it finds no member it can signal."""

    def setUp(self):
        import importlib.util
        spec = importlib.util.spec_from_file_location("local_test_groups", HERE / "local-test-groups.py")
        self.module = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(self.module)
        self.module.EPERM_SETTLE_SECONDS = 0.2
        self.proc = type("Proc", (), {"pid": 4242})()
        self.calls = []

        def killpg(pid, sig):
            self.calls.append((pid, sig))
            raise PermissionError(1, "Operation not permitted")
        original = self.module.os.killpg
        self.module.os.killpg = killpg
        self.addCleanup(setattr, self.module.os, "killpg", original)

    def census(self, members):
        self.module.group_census = lambda pgid: members

    def test_a_member_still_exiting_is_accepted(self):
        self.census([(4242, "Z", "bash"), (4250, "?E", "xctest")])
        self.module.signal_owned_group(self.proc, signal.SIGTERM)

    def test_a_live_member_is_still_refused_and_named(self):
        self.census([(4242, "Z", "bash"), (4250, "S", "xctest")])
        with self.assertRaises(PermissionError) as caught:
            self.module.signal_owned_group(self.proc, signal.SIGTERM)
        self.assertIn("4250 S xctest", str(caught.exception))
        self.assertGreater(len(self.calls), 1, "a live member must be retried before refusing")

    def test_a_missing_leader_is_refused(self):
        self.census([(4250, "Z", "xctest")])
        with self.assertRaises(PermissionError) as caught:
            self.module.signal_owned_group(self.proc, signal.SIGKILL)
        self.assertIn("leader listed: False", str(caught.exception))

if __name__ == "__main__":
    unittest.main()
