#!/usr/bin/env python3
"""scripts/lib/validation-receipt.py: the local validation receipt (#3729 PR-C).

A full, unfiltered, passing `scripts/xcode-test.sh` run proves one input tree.
This helper owns that proof's identity, schema and publication, so the producer
(xcode-test.sh) and the verifier (scripts/githooks/pre-push) read one contract.

Identity is the git INDEX tree (`git write-tree`), captured before generation and
checked again before publication. Staged changes are fine when the working files
match them; a tracked file that differs from the index, or an untracked file that
either input classifier calls an input, makes the run ineligible. The input
classifiers are the checkout's own scripts/ci/classify-changes.sh (build inputs)
and scripts/ci/needs-eval-packages.sh (eval-package inputs); this file keeps no
list of its own.

Known limit: the tree is checked at the start and the end, not continuously. An edit made during
the run and reverted before it ends is not detected; the lock stops a second run, not an editor.

Publication writes a complete temporary file in the receipt directory and
hard-links it to the final name, so a reader sees no file or a whole one, and an
existing final file is a failure, never an overwrite.

Usage:
  validation-receipt.py path       --root R
  validation-receipt.py invalidate --root R
  validation-receipt.py capture    --root R           identity JSON on stdout
  validation-receipt.py publish    --root R --start JSON --field KEY=VALUE ...
  validation-receipt.py validate   FILE [--tree T] [--toolchain B]
  validation-receipt.py adopt      --root R --start JSON --from FILE --tested-on HOST [--retry-evidence FILE]
  validation-receipt.py --self-test

Exit codes: 0 ok; 3 ineligible (reason on stderr, no receipt); 1 error.
"""
import json
import os
import subprocess
import sys
import tempfile
from datetime import datetime, timezone
from pathlib import Path

SCHEMA = 1
RECEIPT_REL = ".derivedData/Test/ew-validation-receipt.json"
REQUIRED = {
    "schema": int, "tree": str, "head": str, "toolchain": str,
    "configuration": str, "xcode_configuration": str, "scheme": str, "bundles": list, "executed_tests": int,
    "debug_verdict": str, "eval_verdict": str, "result_bundle": str, "utc": str,
}


# Source roots the full run compiles by glob: the app and test targets, and the three eval packages.
IGNORED_SWIFT_ROOTS = ("Sources", "Tests", "scripts/eval/apple_runner/Sources",
                       "scripts/eval/alias_runner/Sources", "scripts/eval/prompt_render/Sources")
# File types Xcode and SwiftPM compile from a sources glob.
COMPILED_SOURCE_SUFFIXES = (".swift", ".m", ".mm", ".c", ".cc", ".cpp", ".cxx", ".h", ".hh", ".hpp",
                            ".metal", ".s")
# The full Debug run's required bundles: lane-verdict.sh's default list.
EXPECTED_BUNDLES = {"EnviousWisprTests", "EnviousWisprDesktopEffectsTests", "EnviousWisprASRTests"}
# #4293: `configuration` names the logical lane (DEBUG compile conditions);
# `xcode_configuration` the Xcode configuration it actually built in. Locally that
# is Dev (shared with the dev app); a machine without the dev signing identity
# builds Debug. scripts/xcode-test.sh owns the choice.
XCODE_CONFIGURATIONS = {"Dev", "Debug"}


# #5106: optional. A run that passed only after the group supervisor's one isolated
# retry names the retried cases (space-separated identifiers, 1 or 2); the count is derived.
OPTIONAL = {"flaky_retried": int, "flaky_cases": list, "flaky_run_id": str, "tested_on": str,
            # The eval compile was not run again: identical inputs passed at this UTC time
            # (scripts/lib/eval-compile-cache.py).
            "eval_reused_from": str}


class Ineligible(Exception):
    pass


def receipt_path(root):
    return Path(root) / RECEIPT_REL


def git(root, *args, check=True):
    r = subprocess.run(["git", "-C", str(root), *args], capture_output=True)
    if check and r.returncode != 0:
        raise RuntimeError(f"git {' '.join(args)} failed: {r.stderr.decode(errors='replace').strip()}")
    return r


def toolchain():
    r = subprocess.run(["xcodebuild", "-version"], capture_output=True, text=True)
    if r.returncode != 0:
        raise RuntimeError(f"xcodebuild -version failed (exit {r.returncode})")
    for line in r.stdout.splitlines():
        if line.startswith("Build version "):
            build = line[len("Build version "):].strip()
            if build:
                return build
    raise RuntimeError("xcodebuild -version printed no 'Build version' line")


def name_inputs(root, script, key, files, limit=5, budget=40):
    """Name the untracked paths that ARE inputs (#3729): ask the classifier one path at a
    time, up to `budget` paths, so harmless scratch files are not reported. The aggregate
    verdict already decided; this is only the message."""
    hits = []
    for path in sorted(files)[:budget]:
        if classifier_says_input(root, script, key, [path]):
            hits.append(path)
            if len(hits) == limit:
                break
    if not hits:
        return f"(input name not located within the first {budget} paths; remaining paths were not checked)"
    more = " ..." if len(files) > budget or len(hits) == limit else ""
    return ", ".join(hits) + more


def classifier_says_input(root, script, key, files):
    """Run one input classifier on a newline file list; True when it calls any an input."""
    out = tempfile.NamedTemporaryFile(prefix="ew-receipt-classify.", delete=False)
    out.close()
    try:
        env = dict(os.environ, GITHUB_OUTPUT=out.name)
        r = subprocess.run(["bash", str(Path(root) / script), "--classify-only"],
                           input="\n".join(files) + "\n", text=True, env=env,
                           capture_output=True)
        if r.returncode != 0:
            raise RuntimeError(f"{script} --classify-only exited {r.returncode}")
        values = [ln.split("=", 1)[1].strip() for ln in Path(out.name).read_text().splitlines()
                  if ln.startswith(key + "=")]
        if len(values) != 1 or values[0] not in ("true", "false"):
            raise RuntimeError(f"{script} wrote no single {key}=true|false line")
        return values[0] == "true"
    finally:
        os.unlink(out.name)


def capture(root):
    root = Path(root)
    tree = git(root, "write-tree").stdout.decode().strip()
    head = git(root, "rev-parse", "HEAD").stdout.decode().strip()
    # A tracked file flagged assume-unchanged or skip-worktree can differ from the index while
    # `git diff` reports clean, and the build still compiles the working copy.
    flags = [e for e in git(root, "ls-files", "-v", "-z").stdout.decode().split("\0") if e]
    if any(e[0].islower() or e[0] == "S" for e in flags):
        raise Ineligible("a tracked file is flagged assume-unchanged or skip-worktree (clear the flag)")
    if git(root, "diff", "--quiet", "--no-ext-diff", check=False).returncode != 0:
        raise Ineligible("a tracked file differs from the index (stage it, or restore it)")
    # The build globs Sources/ and Tests/, and each eval package compiles its own Sources/, so an
    # IGNORED compilable source there (Swift, C-family, Metal, assembly) is compiled yet outside the
    # index tree. (Ignored files elsewhere, such as an eval package's .build/checkouts or an
    # uncompiled runner, are not inputs; ignored DATA files under a compiled root, such as
    # benchmark audio, are not compiled and are not checked here.)
    ignored = [p for p in git(root, "ls-files", "--others", "--ignored", "--exclude-standard", "-z",
                              "--", *IGNORED_SWIFT_ROOTS).stdout.decode().split("\0") if p]
    if any(p.lower().endswith(COMPILED_SOURCE_SUFFIXES) for p in ignored):
        raise Ineligible("an ignored source file under a compiled source root is outside the index tree")
    untracked = [p for p in git(root, "ls-files", "--others", "--exclude-standard", "-z")
                 .stdout.decode().split("\0") if p]
    if untracked:
        for script, key, what in (("scripts/ci/classify-changes.sh", "needs_build", "a build input"),
                                   ("scripts/ci/needs-eval-packages.sh", "needs_eval_packages",
                                    "an eval-package input")):
            if classifier_says_input(root, script, key, untracked):
                try:
                    detail = name_inputs(root, script, key, untracked)
                except (RuntimeError, OSError, ValueError) as error:
                    detail = f"(input names unavailable: {error})"
                raise Ineligible(f"an untracked file is {what} (add it, or remove it): " + detail)
    return {"tree": tree, "head": head, "toolchain": toolchain()}


def invalidate(root):
    p = receipt_path(root)
    try:
        p.unlink()
    except FileNotFoundError:
        pass
    if p.exists():
        raise RuntimeError(f"could not remove {p}")


def validate(data, tree=None, build=None, root=None):
    """Raise ValueError unless data is a complete schema-1 receipt (and matches tree/build)."""
    if not isinstance(data, dict):
        raise ValueError("receipt is not a JSON object")
    for key, kind in REQUIRED.items():
        if key not in data:
            raise ValueError(f"receipt lacks {key}")
        value = data[key]
        if kind is int and (isinstance(value, bool) or not isinstance(value, int)):
            raise ValueError(f"receipt {key} is not an integer")
        if not isinstance(value, kind):
            raise ValueError(f"receipt {key} is not a {kind.__name__}")
    for key, kind in REQUIRED.items():
        if kind is str and not data[key].strip():
            raise ValueError(f"receipt {key} is empty")
    bundles = data["bundles"]
    if (any(not isinstance(b, str) for b in bundles)
            or len(bundles) != len(EXPECTED_BUNDLES)
            or set(bundles) != EXPECTED_BUNDLES):
        raise ValueError("receipt does not record all three required Debug bundles")
    if data["scheme"] != "EnviousWispr":
        raise ValueError("receipt does not record the canonical Debug scheme")
    if data["schema"] != SCHEMA:
        raise ValueError(f"receipt schema {data['schema']} is not {SCHEMA}")
    if len(data["tree"]) != 40 or any(c not in "0123456789abcdef" for c in data["tree"]):
        raise ValueError("receipt tree is not a full object id")
    if data["configuration"] != "Debug" or data["debug_verdict"] != "PASS" or data["eval_verdict"] != "PASS":
        raise ValueError("receipt does not record a passing Debug and eval run")
    if data["xcode_configuration"] not in XCODE_CONFIGURATIONS:
        raise ValueError("receipt xcode_configuration is not Dev or Debug")
    if data["executed_tests"] < 1 or not data["bundles"]:
        raise ValueError("receipt records no executed tests or bundles")
    for key, kind in OPTIONAL.items():
        if key in data and (not isinstance(data[key], kind) or isinstance(data[key], bool)):
            raise ValueError(f"receipt {key} is not a {kind.__name__}")
    if len({key in data for key in ("flaky_retried", "flaky_cases", "flaky_run_id")}) != 1:
        raise ValueError("receipt names some of flaky_retried, flaky_cases and flaky_run_id but not all")
    if "flaky_run_id" in data and not data["flaky_run_id"].strip():
        raise ValueError("receipt flaky_run_id is empty")
    if "flaky_cases" in data:
        cases = data["flaky_cases"]
        if (not 1 <= len(cases) <= 2 or data["flaky_retried"] != len(cases) or len(set(cases)) != len(cases)
                or any(not isinstance(c, str) or not c or any(ch.isspace() for ch in c) for c in cases)):
            raise ValueError("receipt flaky_cases must name 1 or 2 distinct cases, matching flaky_retried")
    if tree is not None and data["tree"] != tree:
        raise ValueError("receipt tree does not match")
    if build is not None and data["toolchain"] != build:
        raise ValueError(f"receipt toolchain {data['toolchain']} is not the selected {build}")
    if root is not None:
        if git(root, "cat-file", "-t", data["tree"], check=False).stdout.decode().strip() != "tree":
            raise ValueError("receipt tree is not a tree object in this repository")
    return data


def publish(root, start, fields):
    end = capture(root)  # Ineligible propagates: nothing is published
    if end["tree"] != start["tree"]:
        raise Ineligible("the index tree changed during the run")
    if end["toolchain"] != start["toolchain"]:
        raise Ineligible("the selected Xcode changed during the run")
    data = {"schema": SCHEMA, "tree": start["tree"], "head": start["head"],
            "toolchain": start["toolchain"],
            "utc": datetime.now(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")}
    for item in fields:
        key, sep, value = item.partition("=")
        if not sep:
            raise RuntimeError(f"field {item!r} is not KEY=VALUE")
        if key == "executed_tests":
            value = int(value)
        elif key in ("bundles", "flaky_cases"):
            value = value.split()
        data[key] = value
    if "flaky_cases" in data:
        data["flaky_retried"] = len(data["flaky_cases"])
    validate(data, root=root)
    final = receipt_path(root)
    final.parent.mkdir(parents=True, exist_ok=True)
    fd, tmp = tempfile.mkstemp(prefix=".ew-validation-receipt.", dir=str(final.parent))
    try:
        with os.fdopen(fd, "w") as f:
            json.dump(data, f, indent=2, sort_keys=True)
            f.write("\n")
            f.flush()
            os.fsync(f.fileno())
        os.link(tmp, final)  # FileExistsError: never overwrite another receipt
    finally:
        os.unlink(tmp)
    return final


def retry_evidence_problem(data, evidence):
    """#5106: None when the fetched lane's retry.json backs the receipt's flaky label, else why not."""
    try:
        record = json.loads(Path(evidence).read_text()) if evidence else None
    except (OSError, ValueError) as error:
        return f"its retry record cannot be read ({error})"
    if not isinstance(record, dict):
        return "no retry record came back with it"
    named = sorted(f"{c.get('bundle')}/{c.get('node_identifier')}" for c in record.get("cases") or []
                   if isinstance(c, dict))
    if record.get("accepted") is not True or record.get("completion_proven") is not True:
        return "its retry record does not accept the retry"
    if record.get("run_id") != data["flaky_run_id"]:
        return "its retry record is from another run"
    if named != sorted(data["flaky_cases"]):
        return "its retry record names other cases"
    return None


def adopt(root, start, remote_file, host, evidence=None):
    """#4507: publish a backup Mac's receipt as this checkout's proof.

    The backup Mac ran the full lane on the tree this checkout captured at its
    start (shipped as is). Its receipt must be a complete passing receipt for that
    same tree and the same Xcode build; this checkout must still hold that tree
    (publish re-captures). Filtered runs never reach here (they issue no receipt)."""
    data = validate(json.loads(Path(remote_file).read_text()), tree=start["tree"], build=start["toolchain"])
    fields = [f"{key}={data[key]}" for key in ("configuration", "xcode_configuration", "scheme",
                                                 "executed_tests", "debug_verdict", "eval_verdict")]
    fields += ["bundles=" + " ".join(data["bundles"]), f"result_bundle={host}:{data['result_bundle']}",
               f"tested_on={host}"]
    if "flaky_cases" in data:  # #5106: a retried pass stays labelled, and only with its own record
        problem = retry_evidence_problem(data, evidence)
        if problem:
            raise ValueError(f"the backup Mac's receipt is labelled flaky, but {problem}")
        fields += ["flaky_cases=" + " ".join(data["flaky_cases"]), f"flaky_run_id={data['flaky_run_id']}"]
    if "eval_reused_from" in data:  # the backup Mac reused a passed eval compile: say so here too
        fields.append(f"eval_reused_from={data['eval_reused_from']}")
    return publish(root, start, fields)


def main(argv):
    if argv[:1] == ["--self-test"]:
        return self_test()
    if not argv:
        print(__doc__, file=sys.stderr)
        return 1
    cmd, rest = argv[0], argv[1:]
    opts, fields, positional = {}, [], []
    i = 0
    while i < len(rest):
        a = rest[i]
        if a in ("--root", "--start", "--tree", "--toolchain", "--from", "--tested-on",
                 "--retry-evidence") and i + 1 < len(rest):
            opts[a[2:]] = rest[i + 1]; i += 2
        elif a == "--field" and i + 1 < len(rest):
            fields.append(rest[i + 1]); i += 2
        else:
            positional.append(a); i += 1
    try:
        if cmd == "path":
            print(receipt_path(opts["root"]))
        elif cmd == "invalidate":
            invalidate(opts["root"])
        elif cmd == "capture":
            print(json.dumps(capture(opts["root"])))
        elif cmd == "publish":
            print(publish(opts["root"], json.loads(opts["start"]), fields))
        elif cmd == "adopt":
            print(adopt(opts["root"], json.loads(opts["start"]), opts["from"], opts["tested-on"],
                        opts.get("retry-evidence")))
        elif cmd == "validate":
            data = json.loads(Path(positional[0]).read_text())
            validate(data, tree=opts.get("tree"), build=opts.get("toolchain"), root=opts.get("root"))
            print("valid")
        else:
            print(f"unknown command {cmd}", file=sys.stderr)
            return 1
    except Ineligible as e:
        print(f"no validation receipt: {e}", file=sys.stderr)
        return 3
    except (KeyError, IndexError):
        print(f"{cmd}: missing argument (see --help in the file header)", file=sys.stderr)
        return 1
    except (RuntimeError, ValueError, OSError, json.JSONDecodeError) as e:
        print(f"validation receipt error: {e}", file=sys.stderr)
        return 1
    return 0


def self_test():
    import shutil
    import stat
    import threading
    here = Path(__file__).resolve()
    results = []

    def case(name, ok, detail=""):
        results.append(ok)
        print(f"{'ok  ' if ok else 'FAIL'} [{name}]{' ' + detail if detail and not ok else ''}")

    tmp = Path(tempfile.mkdtemp(prefix="ew-receipt-selftest-"))
    try:
        root = tmp / "repo"
        (root / "scripts/ci").mkdir(parents=True)
        (root / "scripts/lib").mkdir(parents=True)
        (root / "Sources").mkdir()
        shutil.copyfile(here, root / "scripts/lib/validation-receipt.py")
        # Owned classifier stand-ins with the real output contract: a path under
        # Sources/ is a build input, a path under scripts/eval/ an eval input.
        for name, key, prefix in (("classify-changes.sh", "needs_build", "Sources/"),
                                  ("needs-eval-packages.sh", "needs_eval_packages", "scripts/eval/")):
            (root / "scripts/ci" / name).write_text(
                "#!/usr/bin/env bash\n"
                f"if grep -q '^{prefix}'; then v=true; else v=false; fi\n"
                f"printf '{key}=%s\\n' \"$v\" >>\"$GITHUB_OUTPUT\"\n")
        bindir = tmp / "bin"
        bindir.mkdir()
        xb = bindir / "xcodebuild"
        xb.write_text("#!/usr/bin/env bash\necho 'Xcode 27.0'\necho \"Build version ${FAKE_XCODE_BUILD:-27A266a}\"\n")
        xb.chmod(xb.stat().st_mode | stat.S_IEXEC)
        os.environ["PATH"] = f"{bindir}{os.pathsep}{os.environ['PATH']}"
        os.environ.pop("FAKE_XCODE_BUILD", None)
        run = lambda *a: subprocess.run(["git", "-C", str(root), *a], capture_output=True, check=True)
        run("init", "-q")
        run("config", "user.email", "t@t"); run("config", "user.name", "t")
        (root / "Sources/A.swift").write_text("let a = 1\n")
        run("add", "-A"); run("commit", "-qm", "base")
        fields = ["configuration=Debug", "xcode_configuration=Dev", "scheme=EnviousWispr", "bundles=EnviousWisprTests EnviousWisprDesktopEffectsTests EnviousWisprASRTests", "executed_tests=5",
                  "debug_verdict=PASS", "eval_verdict=PASS", "result_bundle=/x.xcresult"]

        start = capture(root)
        p = publish(root, start, fields)
        data = json.loads(p.read_text())
        case("a clean tree publishes a valid receipt", data["tree"] == start["tree"] and data["executed_tests"] == 5)
        case("publication leaves no temporary file",
             [x.name for x in p.parent.iterdir()] == [p.name])
        try:
            publish(root, start, fields); case("an existing receipt is never overwritten", False)
        except FileExistsError:
            case("an existing receipt is never overwritten", True)
        invalidate(root)
        case("invalidate removes the receipt", not p.exists())

        # #4507: a backup Mac's receipt is adopted only for the same tree and Xcode build.
        remote = tmp / "remote-receipt.json"
        remote.write_text(json.dumps(data))
        adopted = json.loads(adopt(root, start, remote, "m6").read_text())
        case("adopt publishes a backup Mac's receipt for the same tree",
             adopted["tree"] == start["tree"] and adopted["tested_on"] == "m6"
             and adopted["executed_tests"] == 5)
        case("adopt of a fresh compile names no eval reuse", "eval_reused_from" not in adopted)
        invalidate(root)
        remote.write_text(json.dumps(dict(data, eval_reused_from="2026-12-12T18:00:00Z")))
        adopted = json.loads(adopt(root, start, remote, "m6").read_text())
        case("adopt keeps a backup Mac's eval reuse", adopted.get("eval_reused_from") == "2026-12-12T18:00:00Z")
        invalidate(root)
        # #5106: a retried pass names its cases, and adoption keeps the label.
        remote.write_text(json.dumps(dict(data, flaky_cases=["B/S/a()"], flaky_retried=1, flaky_run_id="r1")))
        evidence = tmp / "retry.json"
        record = {"accepted": True, "completion_proven": True, "run_id": "r1",
                  "cases": [{"bundle": "B", "node_identifier": "S/a()"}]}
        for name, ev in (("no retry record", None),
                         ("a refused retry record", dict(record, accepted=False)),
                         ("another run's record", dict(record, run_id="r0")),
                         ("a record for another case", dict(record, cases=[{"bundle": "B", "node_identifier": "S/b()"}]))):
            if ev is not None:
                evidence.write_text(json.dumps(ev))
            try:
                adopt(root, start, remote, "m6", str(evidence) if ev is not None else None)
                case(f"adopt refuses a flaky receipt with {name}", False)
            except ValueError:
                case(f"adopt refuses a flaky receipt with {name}", not receipt_path(root).exists())
        evidence.write_text(json.dumps(record))
        adopted = json.loads(adopt(root, start, remote, "m6", str(evidence)).read_text())
        case("adopt keeps a retried pass's flaky cases with its own record",
             adopted.get("flaky_cases") == ["B/S/a()"] and adopted.get("flaky_retried") == 1
             and adopted.get("flaky_run_id") == "r1")
        invalidate(root)
        other = dict(data, tree="0" * 40)
        remote.write_text(json.dumps(other))
        try:
            adopt(root, start, remote, "m6"); case("adopt refuses a receipt for another tree", False)
        except ValueError:
            case("adopt refuses a receipt for another tree", not receipt_path(root).exists())

        (root / "Sources/A.swift").write_text("let a = 2\n")
        run("add", "Sources/A.swift")
        s2 = capture(root)
        case("staged matching changes are eligible, bound to the index tree",
             s2["tree"] != start["tree"] and s2["head"] == start["head"])
        (root / "Sources/A.swift").write_text("let a = 3\n")
        try:
            capture(root); case("an unstaged tracked change is ineligible", False)
        except Ineligible:
            case("an unstaged tracked change is ineligible", True)
        run("checkout", "--", "Sources/A.swift")
        (root / "Sources/New.swift").write_text("x\n")
        try:
            capture(root); case("an untracked build input is ineligible", False)
        except Ineligible as e:
            case("an untracked build input is ineligible", "build input" in str(e))
        (root / "Sources/New.swift").unlink()
        (root / "scripts/eval").mkdir()
        (root / "scripts/eval/x.swift").write_text("x\n")
        try:
            capture(root); case("an untracked eval input is ineligible", False)
        except Ineligible as e:
            case("an untracked eval input is ineligible", "eval-package input" in str(e))
        shutil.rmtree(root / "scripts/eval")
        run("update-index", "--assume-unchanged", "Sources/A.swift")
        try:
            capture(root); case("an assume-unchanged tracked file is ineligible", False)
        except Ineligible as e:
            case("an assume-unchanged tracked file is ineligible", "assume-unchanged" in str(e))
        run("update-index", "--no-assume-unchanged", "Sources/A.swift")
        run("update-index", "--skip-worktree", "Sources/A.swift")
        try:
            capture(root); case("a skip-worktree tracked file is ineligible", False)
        except Ineligible as e:
            case("a skip-worktree tracked file is ineligible", "skip-worktree" in str(e))
        run("update-index", "--no-skip-worktree", "Sources/A.swift")
        exclude = root / ".git/info/exclude"
        exclude.write_text("Sources/Hidden.swift\nSources/Hidden.metal\nSources/hidden.wav\nscripts/eval/x/.build/\n")
        for hidden, label in (("Hidden.swift", "Swift"), ("Hidden.metal", "Metal")):
            (root / "Sources" / hidden).write_text("x\n")
            try:
                capture(root); case(f"an ignored {label} file under Sources/ is ineligible", False)
            except Ineligible as e:
                case(f"an ignored {label} file under Sources/ is ineligible", "ignored source" in str(e))
            (root / "Sources" / hidden).unlink()
        (root / "Sources/hidden.wav").write_text("data\n")
        try:
            capture(root); case("an ignored data file under Sources/ is not a compiled input", True)
        except Ineligible as e:
            case("an ignored data file under Sources/ is not a compiled input", False, str(e))
        (root / "Sources/hidden.wav").unlink()
        (root / "scripts/eval/x/.build").mkdir(parents=True)
        (root / "scripts/eval/x/.build/Dep.swift").write_text("let dep = 1\n")
        try:
            capture(root); case("an ignored Swift file in a package build dir is not an input", True)
        except Ineligible as e:
            case("an ignored Swift file in a package build dir is not an input", False, str(e))
        shutil.rmtree(root / "scripts/eval")
        exclude.write_text("")
        (root / "notes.txt").write_text("scratch\n")
        try:
            capture(root); case("an unrelated untracked file is eligible", True)
        except Ineligible:
            case("an unrelated untracked file is eligible", False)
        (root / "notes.txt").unlink()

        s3 = capture(root)
        (root / "Sources/A.swift").write_text("let a = 4\n")
        run("add", "Sources/A.swift")
        try:
            publish(root, s3, fields); case("an index change during the run publishes nothing", False)
        except Ineligible:
            case("an index change during the run publishes nothing", not receipt_path(root).exists())
        s4 = capture(root)
        os.environ["FAKE_XCODE_BUILD"] = "28A1"
        try:
            publish(root, s4, fields); case("a toolchain change during the run publishes nothing", False)
        except Ineligible:
            case("a toolchain change during the run publishes nothing", not receipt_path(root).exists())
        os.environ.pop("FAKE_XCODE_BUILD")
        try:
            publish(root, s4, [f for f in fields if not f.startswith("debug_verdict")] + ["debug_verdict=FAIL"])
            case("a failed verdict cannot be published", False)
        except ValueError:
            case("a failed verdict cannot be published", not receipt_path(root).exists())
        try:
            publish(root, s4, [f for f in fields if not f.startswith("executed")] + ["executed_tests=0"])
            case("zero executed tests cannot be published", False)
        except ValueError:
            case("zero executed tests cannot be published", not receipt_path(root).exists())

        good = json.loads(publish(root, s4, fields).read_text())
        def rejects(name, mutate, **kw):
            d = json.loads(json.dumps(good)); mutate(d)
            try:
                validate(d, **kw); case(name, False)
            except ValueError:
                case(name, True)
        rejects("validate rejects a missing field", lambda d: d.pop("toolchain"))
        rejects("validate rejects a wrong schema", lambda d: d.update(schema=2))
        rejects("validate rejects a boolean count", lambda d: d.update(executed_tests=True))
        rejects("validate rejects a short tree", lambda d: d.update(tree="abc"))
        rejects("validate rejects an unknown tree object", lambda d: d.update(tree="0" * 40), root=root)
        rejects("validate rejects another toolchain", lambda d: None, build="99Z9")
        rejects("validate rejects another tree", lambda d: None, tree="f" * 40)
        rejects("validate rejects a missing bundle", lambda d: d.update(bundles=d["bundles"][:2]))
        rejects("validate rejects a duplicate bundle",
                lambda d: d.update(bundles=[d["bundles"][0]] * 2 + d["bundles"][1:2]))
        rejects("validate rejects a non-string bundle", lambda d: d.update(bundles=d["bundles"][:2] + [None]))
        rejects("validate rejects an unexpected bundle", lambda d: d.update(bundles=d["bundles"][:2] + ["Other"]))
        rejects("validate rejects another scheme", lambda d: d.update(scheme="EnviousWispr-Release"))
        rejects("validate rejects a receipt without xcode_configuration (written before #4293)",
                lambda d: d.pop("xcode_configuration"))
        rejects("validate rejects an unknown xcode_configuration", lambda d: d.update(xcode_configuration="Release"))
        debug_built = json.loads(json.dumps(good)); debug_built["xcode_configuration"] = "Debug"
        try:
            validate(debug_built); case("validate accepts a Debug-configuration receipt (no dev identity)", True)
        except ValueError as e:
            case("validate accepts a Debug-configuration receipt (no dev identity)", False, str(e))
        invalidate(root)
        flaky = json.loads(publish(root, s4, fields + ["flaky_cases=S/a() S/b(value:)", "flaky_run_id=r1"]).read_text())
        invalidate(root)
        case("publish records flaky cases and derives their count",
             flaky.get("flaky_cases") == ["S/a()", "S/b(value:)"] and flaky.get("flaky_retried") == 2)
        try:
            validate(flaky); case("validate accepts a retried pass", True)
        except ValueError as e:
            case("validate accepts a retried pass", False, str(e))
        rejects("validate rejects flaky_cases without flaky_retried", lambda d: d.update(flaky_cases=["S/a()"], flaky_run_id="r1"))
        rejects("validate rejects a flaky count that disagrees",
                lambda d: d.update(flaky_cases=["S/a()"], flaky_retried=2, flaky_run_id="r1"))
        rejects("validate rejects three flaky cases",
                lambda d: d.update(flaky_cases=["S/a()", "S/b()", "S/c()"], flaky_retried=3, flaky_run_id="r1"))
        rejects("validate rejects a repeated flaky case",
                lambda d: d.update(flaky_cases=["S/a()", "S/a()"], flaky_retried=2, flaky_run_id="r1"))
        rejects("validate rejects a flaky case with a space",
                lambda d: d.update(flaky_cases=["S/a b()"], flaky_retried=1, flaky_run_id="r1"))
        rejects("validate rejects a non-list flaky_cases", lambda d: d.update(flaky_cases="S/a()", flaky_retried=1, flaky_run_id="r1"))
        rejects("validate rejects flaky cases without a run id", lambda d: d.update(flaky_cases=["S/a()"], flaky_retried=1))
        rejects("validate rejects an empty toolchain", lambda d: d.update(toolchain="  "))
        rejects("validate rejects an empty result bundle path", lambda d: d.update(result_bundle=""))
        try:
            validate(good, tree=s4["tree"], build="27A266a", root=root); case("validate accepts the published receipt", True)
        except ValueError as e:
            case("validate accepts the published receipt", False, str(e))
        bad = tmp / "bad.json"
        bad.write_text("{not json")
        r = subprocess.run([sys.executable, str(root / "scripts/lib/validation-receipt.py"), "validate", str(bad)],
                           capture_output=True, text=True)
        case("malformed JSON exits 1 with a named error", r.returncode == 1 and "receipt error" in r.stderr)

        # Racing reader: a reader polling during repeated publications sees no
        # file or one complete valid receipt, never a partial one.
        invalidate(root)
        seen, stop = [], threading.Event()
        def reader():
            path = receipt_path(root)
            while not stop.is_set():
                try:
                    text = path.read_text()
                except FileNotFoundError:
                    seen.append("absent"); continue
                try:
                    validate(json.loads(text)); seen.append("valid")
                except (ValueError, json.JSONDecodeError):
                    seen.append("PARTIAL")
        t = threading.Thread(target=reader); t.start()
        for _ in range(40):
            publish(root, s4, fields); invalidate(root)
        stop.set(); t.join()
        case("a racing reader never sees a partial receipt",
             "PARTIAL" not in seen and "valid" in seen and "absent" in seen,
             f"seen={sorted(set(seen))}")

        r = subprocess.run([sys.executable, str(root / "scripts/lib/validation-receipt.py"), "capture",
                            "--root", str(root)], capture_output=True, text=True)
        (root / "Sources/A.swift").write_text("dirty\n")
        r2 = subprocess.run([sys.executable, str(root / "scripts/lib/validation-receipt.py"), "capture",
                             "--root", str(root)], capture_output=True, text=True)
        case("the CLI exits 0 when eligible and 3 when not", r.returncode == 0 and r2.returncode == 3,
             f"{r.returncode}/{r2.returncode}")
    finally:
        shutil.rmtree(tmp, ignore_errors=True)
    failed = results.count(False)
    print(f"validation-receipt self-test: executed={len(results)} passed={len(results) - failed} failed={failed}")
    return 0 if results and failed == 0 else 1


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
