#!/usr/bin/env python3
"""The front door for Live UAT (#2775). Five verbs, in the order a session uses them:

    python3 Tests/RuntimeUAT/uat.py recipes            # what exists, what to trust, where it is written up
    python3 Tests/RuntimeUAT/uat.py preflight          # is THIS machine ready for UAT right now (nudge, never blocks)
    python3 Tests/RuntimeUAT/uat.py rig-check          # #3764: set up BlackHole + a paste target, prove, restore (no take)
    python3 Tests/RuntimeUAT/uat.py run <recipe> ...   # run a canonical recipe, read the verdict from the log
    python3 Tests/RuntimeUAT/uat.py verdict [--mark]   # read dictation verdicts from the log, whole, rotation-proof

Why a front door: sessions reached Live UAT with no entry point, rebuilt what
`wispr_eyes.py` already does, and repeated traps that were written down.
`preflight` prints the recipe index INTO the session as it runs, so the reading
is delivered rather than looked up, and checks the machine (right build running,
debug log on, room quiet). Every recording recipe runs inside `audio_rig.AudioRig`
(#3764): BlackHole and a proven paste target, or exit 3, which is never an app result. It is a NUDGE, never a gate
(founder 2026-09-10): it reports what is ready and never blocks anything.

This module imports `wispr_eyes` (PyObjC) and runs on the dev machine only.
Its pure halves (`uat_catalog`, `preflight`, `log_verdict`) carry the
self-tests and run on CI.
"""

import argparse
import datetime as dt
import filecmp
import glob
import json
import os
import platform
import re
import subprocess
import sys
import tempfile
import time

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE)

import app_log  # noqa: E402
import uat_catalog as cat  # noqa: E402
import preflight as pf  # noqa: E402
import log_verdict as lv  # noqa: E402
from instance_guard import running_enviouswispr_instances  # noqa: E402

MARK = "/tmp/.ew-uat-mark"
DEV_BUNDLE_SUFFIX = "/build/EnviousWispr Local.app/Contents/MacOS/EnviousWispr"
ARTIFACT_TOOL = os.path.expanduser("~/.claude/bin/artifact")
RUN_DIR_POINTER = os.path.join("build", "uat-run-dir.txt")


def _git(*args, cwd=HERE):
    return subprocess.run(["git", "-C", cwd, *args], capture_output=True, text=True, timeout=15).stdout.strip()


def this_worktree():
    return _git("rev-parse", "--show-toplevel")


def now_iso():
    return dt.datetime.now().astimezone().replace(microsecond=0).isoformat()


def _silent_wav(seconds=6.0, path="/tmp/ew_uat_silence.wav", rate=16000):
    """A file of TRUE silence to feed the occupied-room probe. `test_recording`
    with `audio=None` would call `tts(" ")`, which generates a real (near-silent)
    clip AND shortens the hold to that clip's duration (Codex diff review) — so
    the probe would neither be silent nor last the intended time. Playing this
    exact-length silent wav records genuine silence for `seconds` (stdlib `wave`,
    16-bit mono PCM zeros)."""
    import wave
    n = int(seconds * rate)
    with wave.open(path, "wb") as w:
        w.setnchannels(1)
        w.setsampwidth(2)
        w.setframerate(rate)
        w.writeframes(b"\x00\x00" * n)
    return path


# ---------------------------------------------------------------------------
# THE VERDICT CONTRACT (enumerated once, Codex diff review r2-r6).
#
# Every recipe verdict is PASS(0) / FAIL(1) / INSTRUMENT(2). Reaching PASS or
# FAIL (rather than INSTRUMENT) requires evidence that is:
#   1. ATTRIBUTABLE  — exactly ONE dictation record since the mark (else INSTRUMENT);
#   2. a VALID TERMINAL for the recipe — the take's `result` is in the recipe's
#      accepted set (KernelLifecycleTelemetrySink.terminalStateLabel emits eight:
#      completed, failed, audio_interrupted, asr_interrupted, discarded, no_speech,
#      asr_empty_despite_audio, cancelled);
#   3. PRESENT where the recipe reads text — a `completed` take whose transcript
#      row was lost to a competing log writer (code-tooling.md RULE:
#      uat-verdicts-from-app-log) proves nothing and is INSTRUMENT, never a pass.
#
# Per recipe:
#   heart-path / quality : accept {completed}; PASS iff delivered text (final_text,
#     which honours the empty-output recovery floor) is non-empty AND contains the
#     expected token. An --audio file with no --expect has no valid expectation and
#     is refused before running.
#   silent-probe         : accept {completed, no_speech}. no_speech -> quiet.
#     completed with a PRESENT transcript -> quiet(<2 words)/occupied(>=2).
#     completed with a MISSING transcript -> INSTRUMENT.
# ---------------------------------------------------------------------------

_SILENT_PROBE_TERMINALS = ("completed", "no_speech")


def classify_transcription(recs, expected_token):
    """The heart-path / quality verdict, PURE over the collected records so it is
    CI-testable (Codex diff review r2-r6 all landed on this logic). Returns
    (exit_code, observed_text, take, note): 0 pass, 1 fail, 2 instrument."""
    if len(recs) != 1:
        note = (f"{len(recs)} records since the mark; cannot attribute the verdict to this recipe"
                if len(recs) > 1 else "no dictation record since the mark")
        return 2, None, None, note
    rec = recs[0]
    take = rec.get("take")
    # Terminal result FIRST (Codex diff review r6). A non-`completed` take is a
    # CONFIRMED non-delivery — failed, cancelled, no_speech, interrupted — and
    # FAILS the recipe (exit 1). Only a take that DID complete but whose transcript
    # row is missing is lost evidence (exit 2); checking text first would misreport
    # a real early failure (which legitimately has no transcript) as an instrument
    # problem.
    if rec.get("result") != "completed":
        return 1, lv.final_text(rec), take, f"take ended {rec.get('result')!r} (reason={rec.get('reason')!r}); no delivery"
    observed = lv.final_text(rec)
    if observed is None:
        return 2, None, take, ("the take completed but the delivered text is not recoverable from app.log "
                               "(a lost transcript row, a snippet expansion, or an empty-output recovery); inconclusive")
    token_ok = bool(expected_token and expected_token.lower() in observed.lower())
    return (0 if token_ok else 1), observed, take, None


def classify_silent(recs):
    """The silent-probe verdict, PURE. Returns (state, words): state in
    quiet / occupied / inconclusive."""
    if len(recs) != 1:
        return "inconclusive", None
    rec = recs[0]
    result = rec.get("result")
    if result not in _SILENT_PROBE_TERMINALS:
        return "inconclusive", None
    if result == "no_speech":
        return "quiet", 0
    if rec.get("raw_asr") is None:  # completed but transcript row lost
        return "inconclusive", None
    words = len(rec["raw_asr"].split())
    return ("occupied" if words >= 2 else "quiet"), words


def collect_settled(w, mark, grace=3.0, stable_reads=3, interval=0.2,
                    _read=None, _now=time.time, _sleep=time.sleep):
    """Collect dictation records after the harness reports completion, waiting
    for the record set to be STABLE (its length unchanged across `stable_reads`
    consecutive non-empty reads) or until `grace` elapses.

    The harness returns as soon as it sees `Pipeline timing TOTAL`, but the
    `dictation_terminal` row that ANCHORS a record is written by a separate
    async task in TelemetryService and lands a beat later (cloud Codex review,
    PR #2780). Reading immediately misses it, so a good take reports as lost
    evidence (exit 2). Gating on STABILITY, not on the first non-empty read, is
    load-bearing: when TWO takes finish close together — two instances answering
    one PTT gesture — their terminals are separately scheduled, so stopping at
    the first record would miss the second and attribute a single-take verdict
    where the honest answer is `cannot attribute` (two records -> exit 2). This
    is FACT: ew-watcher-classification (gate on stability, not a count); it also
    restores the two-in-one-second safety `_line_in_window` relies on.

    `_read`/`_now`/`_sleep` are test seams; the defaults drive the live app."""
    read = _read if _read is not None else (lambda: lv.collect_dictations(w.log_entries_since(*mark)))
    deadline = _now() + grace
    recs = read()
    stable, last_n = 0, len(recs)
    while _now() < deadline:
        _sleep(interval)  # settle: poll interval around the STABILITY signal below (count unchanged across `stable_reads`), with `grace` as the deadline fallback
        recs = read()
        n = len(recs)
        if n and n == last_n:
            stable += 1
            if stable >= stable_reads:
                break
        else:
            stable, last_n = 0, n
    return recs


def run_silent_probe(w, seconds=6.0):
    """Record `seconds` of true silence and report what the mic heard.

    Returns (state, words, records), records being every settled record:
      "quiet"        -> an attributable take with a PRESENT transcript of < 2 words,
                        or a `no_speech` take (a genuinely quiet room)
      "occupied"     -> a completed take whose transcript has >= 2 words
      "inconclusive" -> not attributable, a non-accepted terminal, or a `completed`
                        take whose transcript row was lost; `words` is None
    """
    audio = _silent_wav(seconds)
    mark = w._take_start()
    w.test_recording(audio=audio, expect="\x00nomatch")
    recs = collect_settled(w, mark)
    state, words = classify_silent(recs)
    # #5325: every settled record, so the receipt can see a terminal from another app.
    return state, words, recs


# --------------------------------------------------------------- preflight --

def cmd_recipes(args):
    try:
        entries = cat.doc_index()
    except cat.DocsUnreadable as e:
        print(cat.render([], False))
        print(f"\nDOCS UNREADABLE: {e}", file=sys.stderr)
        return 3
    if args.names:
        print("\n".join(cat.RECIPES))
        return 0
    if args.json:
        print(json.dumps({"recipes": cat.RECIPES, "status": cat.HARNESS_STATUS,
                          "docs": [{"file": f, "line": n, "heading": h} for f, n, h in entries]}, indent=2))
        return 0
    print(cat.render(entries))
    return 0


def cmd_preflight(args):
    warnings, fails = [], []
    worktree = this_worktree()

    # 1. The written recipes, into the transcript, before anything else.
    try:
        entries = cat.doc_index()
        print(cat.render(entries))
    except cat.DocsUnreadable as e:
        print(cat.render([], False))
        fails.append(f"docs: cannot read the written recipes at {e}; the index above is incomplete")

    print("\n== PREFLIGHT ==")

    # 2. Exactly one instance, and it is THIS worktree's build.
    pid, app_path = None, None
    instances = running_enviouswispr_instances()
    if len(instances) == 0:
        fails.append("app: no EnviousWispr instance is running; launch this worktree's debug build (/wispr-rebuild-debug)")
    elif len(instances) > 1:
        listing = "; ".join(f"pid {p} {x}" for p, x in instances.items())
        fails.append(f"app: {len(instances)} instances running ({listing}); every verdict would be unattributable. "
                     "Refuse rather than pick (tools-and-apps.md RULE: peer-occupancy-procedure)")
    else:
        (pid, app_path), = instances.items()
        expected = worktree + DEV_BUNDLE_SUFFIX
        if app_path != expected:
            fails.append(f"app: the running instance is {app_path}, not this worktree's build ({expected}). "
                         "A verdict from it is about someone else's code. Build and launch here, or run UAT from "
                         "the worktree that owns that build")
        else:
            print(f"OK    app               pid {pid}, this worktree's build")

    # 3. Debug build with Debug Mode on: a launch banner at or after the process start.
    app_start = None
    if pid is not None:
        app_start = pf.proc_start_epoch(int(pid))
        if app_start is None:
            fails.append(f"app: could not read the start time of pid {pid}")
        else:
            # The running IMAGE must not predate the on-disk build (stale-process
            # trap, faultInjection proc_start_epoch note): the binary's mtime is
            # when this worktree last built; it must be OLDER than the launch.
            try:
                bin_mtime = os.path.getmtime(app_path)
                if bin_mtime > app_start + 1:
                    fails.append("app: the on-disk build is NEWER than the running image; you built but did not "
                                 "relaunch. Relaunch via /wispr-rebuild-debug before UAT")
            except OSError:
                bin_mtime = None
            try:
                import wispr_eyes as w  # heavy; only once an instance is established
            except ImportError as e:
                # Preflight EXISTS to diagnose readiness, so a missing PyObjC must be
                # a reported NOT-READY item, never a crash before the report prints
                # (local Codex review, PR #2780). Skip the banner check (it needs the
                # driver); the machine probes below still run.
                w = None
                fails.append(f"harness: cannot import the driver in this Python ({e}); PyObjC is missing. "
                             "Run uat.py with the dev Python that has pyobjc (or `pip install pyobjc`). "
                             "Skipping the Debug-mode banner check")
            since = dt.datetime.fromtimestamp(app_start).astimezone()
            banners = w.launch_banners_since(since) if w is not None else None
            if banners is None:
                pass  # harness import failed above; the fail item is already recorded
            elif banners == 0:
                fails.append("log: no `[AppLogger] Debug mode enabled` banner since the app started. Either this "
                             "is not a debug build (use /wispr-rebuild-debug) or Debug Mode is off "
                             "(Settings > Diagnostics > Enable debug mode). Without it, app.log carries no verdicts")
            else:
                # The banner proves Debug Mode was on AT SOME POINT since launch, not
                # that it is on NOW: toggling it off closes the file sink but leaves the
                # banner (Codex diff review r4). The real current-logging proof is a
                # `uat.py run` returning exit 2 when no record lands, so this stays a
                # heads-up rather than a hard READY signal.
                print(f"OK    log               a Debug-mode banner is present since launch ({since.isoformat()})")
                print("NOTE  log-staleness      if Debug Mode was toggled OFF since, `uat.py run` will report "
                      "instrument failure — that, not this banner, is the current-logging proof")

    # 4. Machine probes. `fail` is hard, `warn`/`info` are recorded.
    for name, level, detail in pf.run_all():
        print(f"{level.upper():5} {name:17} {detail}")
        if level == "fail":
            fails.append(f"{name}: {detail}")
        elif level == "warn":
            warnings.append(f"{name}: {detail}")

    # 5. Reminders that are not probes but that every audio UAT has paid for.
    print("NOTE  real-data          custom-words.json is SHARED with the shipped app; snapshot before an import UAT "
          "(code-uat.md RULE: uat-writes-reach-the-founders-REAL-data)")
    print("NOTE  background         type_text/press_key/hold_key/scroll and every recipe that uses them need "
          "run_in_background: true")

    # 6. Optional occupied-room control (#2123): record 6 s of TRUE silence and
    # report the word count. Words with nothing to hear means someone is talking
    # near the mic and audio verdicts this session are suspect.
    if args.silent_probe and not fails:
        print("\n== SILENT PROBE (6 s of true silence) ==")
        import wispr_eyes as w
        import audio_rig
        # #3764: the probe must hear the real room (no BlackHole), and still paste only into a
        # proven target; the reason is restored afterwards.
        saved_reason = os.environ.get("EW_UAT_SPEAKER_REASON")
        os.environ["EW_UAT_SPEAKER_REASON"] = "silent-probe measures the real room"
        try:
            with audio_rig.AudioRig(route=False):
                state, words, _recs = run_silent_probe(w)
        except Exception as exc:  # SETUP FAILED / COULD NOT TELL: not a room verdict
            print(f"WARN  silent-probe      {exc}")
            state, words = "inconclusive", None
        finally:
            if saved_reason is None:
                os.environ.pop("EW_UAT_SPEAKER_REASON", None)
            else:
                os.environ["EW_UAT_SPEAKER_REASON"] = saved_reason
        if state == "inconclusive":
            warnings.append("silent-probe: no completed, attributable take; cannot tell whether the room is quiet. Re-run")
        elif state == "occupied":
            warnings.append(f"silent-probe: {words} words transcribed from silence; someone is talking near the mic and "
                            "every audio verdict would be theirs (#2123). Wait, or use the BlackHole recipe")
        else:
            print(f"OK    silent-probe      {words} word(s) from silence: room is quiet")

    # This is a NUDGE, not a gate (founder 2026-09-10): it reports what is and is
    # not ready and never blocks. `fails` are things that would make an audio UAT
    # meaningless (no app, wrong build, no debug log); a session reads them and
    # decides. Exit code mirrors the verdict for a caller that wants it, but
    # nothing downstream refuses on it.
    verdict = "READY" if not fails else "NOT-READY"
    print("\n== VERDICT ==")
    for f in fails:
        print(f"NOT READY  {f}")
    for wv in warnings:
        print(f"HEADS UP   {wv}")
    print(verdict)
    print("Recipes: " + ", ".join(cat.RECIPES) + "   ->   python3 Tests/RuntimeUAT/uat.py run <recipe>")
    return 0 if verdict == "READY" else 1


# --------------------------------------------------------------------- run --

def resolve_run_dir(explicit, worktree, tool=ARTIFACT_TOOL):
    """Where to save the take, or None. Saving is a CONVENIENCE, never a gate: with no folder
    the take still runs and is only printed (founder 2026-09-10: nudge, do not block). Without
    --run-dir it is one artifact library run per worktree, so an earlier result can be found."""
    if explicit:
        explicit = os.path.abspath(explicit)
        return explicit if os.path.isdir(explicit) else None
    pointer = os.path.join(worktree, RUN_DIR_POINTER)
    try:
        with open(pointer) as fh:
            saved = fh.read().strip()
    except (OSError, UnicodeDecodeError):
        saved = ""
    # A sealed (closed) run is read-only, so it is replaced like a deleted one.
    if os.path.isabs(saved) and os.path.isdir(saved) and os.access(saved, os.W_OK):
        return saved
    try:
        branch = _git("branch", "--show-current", cwd=worktree)
        slug = re.sub(r"[^a-z0-9]+", "-", ("uat-takes-" + (branch or "detached")).lower())[:48].strip("-")
        found = re.search(r"(?:^|[/_-])([0-9]{3,6})(?=$|[/_-])", branch)
        if not found:
            # Only this branch's own commits: main's newest subject names someone else's issue.
            found = re.search(r"#([0-9]+)", _git("log", "--format=%s", "origin/main..HEAD", cwd=worktree))
        command = [tool, "new", slug] + (["--issue", found.group(1)] if found else [])
        made = subprocess.run(command, cwd=worktree, capture_output=True, text=True, timeout=30)
    except (OSError, subprocess.TimeoutExpired):
        return None
    lines = made.stdout.strip().splitlines()
    if made.returncode != 0 or not lines or not os.path.isdir(lines[-1]):
        return None
    try:
        os.makedirs(os.path.dirname(pointer), exist_ok=True)
        with open(pointer, "w") as fh:
            fh.write(lines[-1] + "\n")
    except OSError as exc:
        print(f"HEADS UP: could not remember the run folder for the next take ({exc})")
    return lines[-1]


def utc_stamp():
    return dt.datetime.now(dt.timezone.utc).strftime("%Y%m%dT%H%M%SZ")


def _numbered(stem, suffix=""):
    yield stem + suffix
    for n in range(2, 100):
        yield f"{stem}-{n}{suffix}"


def script_run_dir(explicit, worktree, recipe_id, tool=ARTIFACT_TOOL):
    """The folder a script-backed recipe writes its receipts into, or None. Without --run-dir
    each run gets a new subfolder, so the script's fixed file names never overwrite."""
    base = resolve_run_dir(explicit, worktree, tool)
    if explicit or not base:
        return base
    for path in _numbered(os.path.join(base, f"{recipe_id}-{utc_stamp()}")):
        try:
            os.mkdir(path)
            return path
        except FileExistsError:
            continue
        except OSError:
            break
    return None


def write_take(run_dir, recipe_id, evidence):
    """This take's own file, plus `live-uat.json` as the latest one. Returns both paths."""
    for path in _numbered(os.path.join(run_dir, f"take-{utc_stamp()}-{recipe_id}"), ".json"):
        try:
            with open(path, "x") as fh:
                json.dump(evidence, fh, indent=2)
            break
        except FileExistsError:
            continue
    latest = os.path.join(run_dir, "live-uat.json")
    tmp = latest + ".tmp"
    with open(tmp, "w") as fh:
        json.dump(evidence, fh, indent=2)
    os.replace(tmp, latest)
    return path, latest


def take_inputs(recipe_id, recipe, sentence, audio):
    """(sentence, clip) as a take's evidence records them."""
    if recipe_id == "silent-probe":
        return None, None
    if recipe.get("function") == "record_tts":
        sentence = sentence or DEFAULT_SENTENCE
    return sentence or None, os.path.abspath(audio) if audio else None


def passed_take(run_dir, recipe_id, sentence, clip, head):
    """(file, time, details) of the newest saved pass of these inputs on this commit, or None."""
    best = None
    for path in glob.glob(os.path.join(glob.escape(run_dir), "take-*.json")):
        try:
            with open(path) as fh:
                take = json.load(fh)
            same = (take["recipe"], take["sentence"], take["audio_clip"], take["head_sha"]) == (
                recipe_id, sentence, clip, head)
            if same and take["exit_code"] == 0 and take["build_matches_head"] is True:
                details = (f"expected {take.get('expected_token')!r}, speech {take.get('speech_engine')}, "
                           f"polish {take.get('polish_setting')}")
                found = (str(take["ran_at"]), path, details)
                best = max(best, found) if best else found
        # An unreadable or older-shaped file is not evidence of a pass.
        except (OSError, ValueError, KeyError, TypeError):
            continue
    return (best[1], best[0], best[2]) if best else None


def _read_line(command):
    try:
        out = subprocess.run(command, capture_output=True, text=True, timeout=5)
    except (OSError, subprocess.TimeoutExpired):
        return None
    return (out.stdout.strip() or None) if out.returncode == 0 else None


def machine_fields():
    return {"mac_model": _read_line(["sysctl", "-n", "hw.model"]), "host_name": platform.node() or None,
            "macos_version": platform.mac_ver()[0] or None}


def engine_fields(recs, attribution, door):
    """Speech engine from the take's own terminal rows; polish from the pinned app's settings,
    read after the take. Null unless the take is proven to be that app's."""
    speech, polish = None, None
    if attribution["ok"]:
        backends = {r.get("backend") for r in recs}
        speech = backends.pop() if len(backends) == 1 else None
    if attribution["ok"] and door is not None:
        import dev_control
        try:
            v = door.values("llmProvider", "llmModel", "ollamaModel")
            provider = v["llmProvider"]
            model = (v["ollamaModel"] if provider == "ollama"
                     else v["llmModel"] if provider in ("openAI", "gemini", "claude") else None)
            polish = {"provider": provider, "model": model or None}
        except (dev_control.DoorRefused, OSError, RuntimeError) as exc:
            print(f"NOTE: polish setting not recorded ({exc})")
    return {"speech_engine": speech, "polish_setting": polish}


DEFAULT_SENTENCE = "The quick brown fox jumps over the lazy dog"


def derive_expected(sentence):
    """Same rule `test_recording` applies when `expect` is not given."""
    if "fox" in sentence.lower():
        return "fox"
    words = sentence.split()
    return words[len(words) // 2].lower() if words else ""


def build_identity(worktree, expected_bin, app_start, head):
    """(matches, why) for the app running from `expected_bin`. File times cannot say which commit a
    build is of (an incremental build keeps older files, #4759), so True needs both the Dev build
    receipt of `head` and the deployed code being that build's code. False: rebuilt, not relaunched.
    Known limit: the receipt names the build's inputs, not a digest of the compiled code."""
    code = "EnviousWispr.debug.dylib"
    contents = os.path.dirname(os.path.dirname(expected_bin))
    deployed = os.path.join(contents, "MacOS", code)

    def outdated():
        """Why the running process may not be the files on disk, or None."""
        try:
            files = [os.stat(expected_bin), os.stat(deployed)]
        except OSError as exc:
            return None, f"cannot read the app's code: {exc}"
        if app_start is None:
            return None, "cannot read when the running app started"
        if max(f.st_mtime for f in files) > app_start + 1:
            return False, "rebuilt, but not relaunched"
        if max(f.st_ctime for f in files) > app_start + 1:
            return None, "the app's files were replaced or changed after it launched"

    if (answer := outdated()) is not None:
        return answer
    derived = os.path.join(worktree, ".derivedData", "Dev")
    try:
        # The receipt check reads the selected Xcode; the build used the pinned one.
        receipt = subprocess.run(
            ["bash", "-c", '. "$1"; ew_use_pinned_xcode; shift; exec "$@"', "_",
             os.path.join(worktree, "scripts/lib/pinned-xcode.sh"),
             sys.executable, os.path.join(worktree, "scripts/lib/l10n-build-receipt.py"), "verify", "--receipt",
             os.path.join(derived, "ew-l10n-receipt.json"), "--repo", worktree, "--commit", head,
             "--derived-data", derived, "--configuration", "Dev"], capture_output=True, text=True, errors="replace",
            timeout=60)
        if receipt.returncode != 0:
            return None, (receipt.stdout + receipt.stderr).strip() or f"receipt check exited {receipt.returncode}"
        built = os.path.join(derived, "Build/Products/Dev", "EnviousWispr Local.app/Contents")
        # CodeResources holds a digest of every resource and nested program in the bundle.
        for part in ("MacOS/EnviousWispr", f"MacOS/{code}", "_CodeSignature/CodeResources"):
            if not filecmp.cmp(os.path.join(built, part), os.path.join(contents, part), shallow=False):
                return None, f"the deployed app is not the last Dev build ({part} differs)"
    except (OSError, subprocess.TimeoutExpired) as exc:
        return None, f"cannot check the build: {exc}"
    # Read the times again: a build that landed during the checks above was what they compared.
    return outdated() or (True, "the Dev build receipt is of HEAD and the app holds that build")


def pin_door(pid, expected_bin):
    """(door, None) or (None, reason): one dev-control connection pinned to the app checked
    before the take (#5325). The door owns launch identity; this only records its answer."""
    import dev_control
    try:
        door = dev_control.DoorClient(pid)
        if door.executable != expected_bin:
            return None, f"door pinned {door.executable}, not this worktree's build"
        door.status()
        return door, None
    # RuntimeError: the door re-reads the process table and `ps` can fail (instance_guard).
    except (dev_control.DoorRefused, OSError, RuntimeError) as exc:
        return None, f"door not reachable before the take ({exc})"


def attribute_take(recs, pinned_pid, door_reason, post_check):
    """Who wrote the collected terminal rows (#5325). PURE apart from `post_check`, which
    re-reads the pinned door after the take and returns None or a reason. A foreign pid is
    checked first: it decides the verdict even when the door could not be pinned."""
    def out(ok, reason, foreign=False):
        return {"ok": ok, "foreign": foreign, "pid": pinned_pid, "reason": reason}
    if pinned_pid is None:
        return out(False, "no single app from this worktree")
    foreign = sorted({r.get("pid") for r in recs if r.get("pid") is not None and r.get("pid") != int(pinned_pid)})
    if foreign:
        return out(False, f"terminal from pid {', '.join(map(str, foreign))}, not {pinned_pid}", True)
    if not recs:
        return out(False, "no terminal")
    if any(r.get("pid") is None for r in recs):
        return out(False, "terminal has no valid pid (app build predates #5325 or malformed)")
    if door_reason:
        return out(False, door_reason)
    reason = post_check()
    if reason:
        return out(False, reason)
    return out(True, "every terminal names the pinned pid and the same launch answered before and after")


def settle_attribution(recs, exit_code, build_matches_head, pinned_pid, door, door_reason):
    """(exit_code, build_matches_head, attribution) for the receipt (#5325, plan §0 contract):
    the pre-take build answer survives only a proven attribution; a foreign terminal is 2."""
    def post_check():
        import dev_control
        try:
            door.status()
        except (dev_control.DoorRefused, OSError, RuntimeError) as exc:
            return f"app relaunched or stopped answering during the take ({exc})"
        return None
    attribution = attribute_take(recs, pinned_pid, door_reason, post_check)
    attribution["launch"] = getattr(door, "launch", None)
    if attribution["foreign"]:
        exit_code = 2
    return exit_code, (build_matches_head if attribution["ok"] else None), attribution


def cmd_run(args):
    worktree = this_worktree()
    recipe = cat.RECIPES.get(args.recipe)
    if recipe is None:
        raise SystemExit(f"unknown recipe {args.recipe!r}; one of: {', '.join(cat.RECIPES)}")
    full_head = _git("rev-parse", "HEAD")
    # Whether the running app is HEAD's build, for the receipt (PR #2780, #4759). The front door does
    # not prove it (the push gate does); it records True, False or None. A heads-up, never a gate.
    expected_bin = worktree + DEV_BUNDLE_SUFFIX
    running_here = [p for p, path in running_enviouswispr_instances().items() if path == expected_bin]
    build_matches_head, why = None, "no single app is running from this worktree"
    pinned_pid = int(running_here[0]) if len(running_here) == 1 else None
    door, door_reason = None, None
    if pinned_pid is not None and "script" not in recipe:
        door, door_reason = pin_door(pinned_pid, expected_bin)
    if len(running_here) == 1:
        build_matches_head, why = build_identity(
            worktree, expected_bin, pf.proc_start_epoch(int(running_here[0])), full_head)
    if build_matches_head is False:
        print(f"HEADS UP (preliminary; the receipt decides): the running app is NOT this commit's build ({why}), so these results are from older "
              "code; head_sha would misattribute them. Rebuild + relaunch via /wispr-rebuild-debug before "
              "trusting the saved revision.")
    elif build_matches_head is None:
        print(f"HEADS UP (preliminary; the receipt decides): cannot tell whether the running app is this commit's build: {why}")
    if "script" not in recipe:
        run_dir = resolve_run_dir(args.run_dir, worktree)
        if run_dir:
            sentence, clip = take_inputs(args.recipe, recipe, args.sentence, args.audio)
            earlier = passed_take(run_dir, args.recipe, sentence, clip, full_head)
            if earlier:
                print(f"Earlier passed take on this commit: {earlier[0]}, {earlier[1]} ({earlier[2]}).")

    # Script-backed recipe (#996 learn-from-edits): the script owns its cases,
    # verdicts, restore and receipt files; the front door only resolves the run
    # directory, forwards the recipe's own arguments and returns its exit code.
    if "script" in recipe:
        if args.audio or args.sentence or args.expect:
            raise SystemExit(f"REFUSED: recipe {args.recipe!r} is script-backed and takes no --audio / --sentence / "
                             "--expect; it speaks its own sentences")
        run_dir = script_run_dir(args.run_dir, worktree, args.recipe)
        if not run_dir:
            raise SystemExit(f"REFUSED: recipe {args.recipe!r} writes its receipts into --run-dir; pass an existing directory")
        command = [sys.executable, "-u", os.path.join(HERE, recipe["script"]), "--run-dir", run_dir]
        if recipe.get("target"):
            if not args.target:
                raise SystemExit(f"REFUSED: recipe {args.recipe!r} needs --target <bundle id of the app in front>")
            command += ["--app", args.target]
        print(f"== RUN {args.recipe} -> {recipe['script']} (run dir {run_dir}) ==", flush=True)
        completed = subprocess.run(command)
        return completed.returncode

    import wispr_eyes as w
    import audio_rig
    import take_gate as tg

    # #3764: every in-process recipe records, so it runs inside a rig: BlackHole and a proven
    # paste target (TextEdit unless --target). The silent probe must hear the real room, so it
    # keeps the real microphone and still pastes only into the target. A setup failure exits 3
    # and is never an app result.
    target = audio_rig.AppTarget(args.target) if args.target else audio_rig.TextEditTarget()
    saved_reason = os.environ.get("EW_UAT_SPEAKER_REASON")
    if args.recipe == "silent-probe":
        os.environ["EW_UAT_SPEAKER_REASON"] = "silent-probe measures the real room"
    try:
        with audio_rig.AudioRig(target=target, route=args.recipe != "silent-probe"):
            return _run_in_rig(args, recipe, w, run_dir, full_head, build_matches_head,
                               pinned_pid, door, door_reason,
                               {"executable": expected_bin, "why": why} if len(running_here) == 1 else None)
    except tg.SetupFailed as exc:
        print(exc, flush=True)
        return 3
    except tg.CouldNotTell as exc:
        print(exc, flush=True)
        return 2
    finally:
        if saved_reason is None:
            os.environ.pop("EW_UAT_SPEAKER_REASON", None)
        else:
            os.environ["EW_UAT_SPEAKER_REASON"] = saved_reason


def _run_in_rig(args, recipe, w, run_dir, full_head, build_matches_head, pinned_pid=None, door=None,
                door_reason=None, app_build=None):
    # silent-probe always plays its OWN generated silence and derives its own
    # empty expectation, so --audio / --sentence / --expect are silently ignored.
    # A caller passing `--audio speech.wav` would believe they tested speech while
    # the probe played silence (cloud Codex review, PR #2780). Refuse them.
    if args.recipe == "silent-probe" and (args.audio or args.sentence or args.expect):
        raise SystemExit("REFUSED: silent-probe plays its own 6 s of silence and takes no --audio / "
                         "--sentence / --expect; drop them, or use heart-path / ptt to test a clip")

    # Reject inputs the recipe cannot honor rather than silently substituting the
    # default (Codex diff review r2): `record_tts` generates speech from a
    # sentence and has no audio-file input, so `--audio` there would be dropped
    # and the fox default could pass, testing nothing the caller asked for.
    if recipe["function"] == "record_tts" and args.audio:
        raise SystemExit(f"REFUSED: recipe {args.recipe!r} speaks --sentence and has no audio-file input; "
                         "drop --audio, or use heart-path / ptt, which accept --audio")
    # An --audio file with no --expect has no valid expectation: the default token
    # is derived from the FOX sentence, which the file never played, so a perfectly
    # transcribed clip would fail on `fox` (Codex diff review r4). Require --expect.
    if args.audio and not args.expect and args.recipe != "silent-probe":
        raise SystemExit(f"REFUSED: --audio needs --expect (a word the clip actually says); without it the "
                         "check would look for the default sentence the clip never played")
    # A missing, unreadable or empty --audio file makes `afplay` fail silently
    # (its stderr is suppressed and its exit is never checked in test_recording /
    # test_ptt), so the app records SILENCE and the front door would report a
    # false pass on a clip that never played (cloud Codex review, PR #2780).
    # Reject it up front rather than at the recipe.
    if args.audio:
        if not os.path.isfile(args.audio) or not os.access(args.audio, os.R_OK):
            raise SystemExit(f"REFUSED: --audio {args.audio!r} is not a readable file; the app would record "
                             "silence and the verdict would be a false pass")
        if os.path.getsize(args.audio) == 0:
            raise SystemExit(f"REFUSED: --audio {args.audio!r} is empty (0 bytes); nothing would play")

    sentence = args.sentence

    # The silent probe is not a generic recipe: it must play TRUE silence, not a
    # TTS clip, and its verdict is a word count gated on a completed take.
    if args.recipe == "silent-probe":
        print("== RUN silent-probe -> 6 s of true silence ==")
        state, words, recs = run_silent_probe(w)
        newest = recs[-1] if recs else None
        observed = (newest or {}).get("raw_asr") if newest else None
        take = (newest or {}).get("take") if newest else None
        expected_token, sentence = "", None
        harness_verdict = state == "quiet"
        exit_code = {"quiet": 0, "occupied": 1, "inconclusive": 2}[state]
    else:
        fn = getattr(w, recipe["function"])
        kwargs = dict(recipe.get("kwargs", {}))
        if args.audio:
            kwargs["audio"] = args.audio
        elif sentence:
            kwargs["sentence"] = sentence
        if args.expect:
            kwargs["expect"] = args.expect
        if recipe["function"] == "record_tts":
            kwargs.pop("expect", None)
            kwargs.pop("audio", None)
            if not sentence:
                sentence = DEFAULT_SENTENCE
            kwargs["sentence"] = sentence
        expected_token = args.expect or derive_expected(sentence or DEFAULT_SENTENCE)

        mark = w._take_start()
        print(f"== RUN {args.recipe} -> {recipe['function']}({', '.join(f'{k}={v!r}' for k, v in kwargs.items())}) ==")
        result = fn(**kwargs)
        # Result adapter per recipe (r1 R6): record_tts returns a DICT whose
        # failure value is still truthy, so read its `success` field.
        if recipe["function"] == "record_tts":
            harness_verdict = bool(result.get("success")) if isinstance(result, dict) else False
        else:
            harness_verdict = bool(result)

        recs = collect_settled(w, mark)
        exit_code, observed, take, note = classify_transcription(recs, expected_token)
        if note:
            print(("INSTRUMENT: " if exit_code == 2 else "") + note)

    exit_code, build_matches_head, attribution = settle_attribution(
        recs, exit_code, build_matches_head, pinned_pid, door, door_reason)

    evidence = {
        "recipe": args.recipe,
        "function": recipe["function"],
        "sentence": sentence if args.recipe != "silent-probe" else None,
        "expected_token": expected_token,
        "observed_transcript": observed,
        "exit_code": exit_code,
        "harness_verdict": harness_verdict,
        "take": take,
        "head_sha": full_head,
        "build_matches_head": build_matches_head,
        "attribution": {k: attribution[k] for k in ("ok", "pid", "launch", "reason")},
        "skipped": False,
        "dictations": recs,
        "ran_at": now_iso(),
        "audio_clip": take_inputs(args.recipe, recipe, args.sentence, args.audio)[1],
        "app_build": app_build if attribution["ok"] else None,
        **machine_fields(),
        **engine_fields(recs, attribution, door),
    }
    print("\n== EVIDENCE ==")
    for n, r in enumerate(recs, 1):
        print(lv.format_record(n, r))
    print(f"expected_token={expected_token!r} observed_transcript={observed!r} exit_code={exit_code}")
    if run_dir:
        try:
            out, latest = write_take(run_dir, args.recipe, evidence)
            print(f"written: {out} (latest: {latest}; attach to the PR if you like; not required)")
        except OSError as exc:
            print(f"not written ({exc}); evidence printed above.")
    else:
        print("no run folder (--run-dir does not exist, or the artifact tool is missing or failed); "
              "evidence printed above, not written.")
    if attribution["foreign"]:
        print(f"INSTRUMENT: the take was finished by another app ({attribution['reason']}); cannot attribute it.")
    elif not attribution["ok"]:
        print(f"ATTRIBUTION: {attribution['reason']}; build_matches_head is null for this take.")
    if exit_code == 2 and not recs:
        print("INSTRUMENT: no dictation record landed in app.log after the run. Check Debug Mode, the running "
              "build, and whether a second process was writing the log (code-tooling.md RULE: uat-verdicts-from-app-log)")
    return exit_code


# ----------------------------------------------------------------- verdict --

def _parse_verdict_mark(raw):
    snapshot = json.loads(raw)
    start = dt.datetime.fromisoformat(snapshot["start"])
    entries = snapshot["entries"]
    if start.tzinfo is None or not isinstance(entries, list):
        raise ValueError("invalid verdict mark")
    if any(not isinstance(row, list) or len(row) != 3
           or any(type(value) is not int or value < 0 for value in row) for row in entries):
        raise ValueError("invalid log entry identity")
    return start, frozenset(((dev, inode), index) for dev, inode, index in entries)


def cmd_verdict(args):
    if args.mark:
        start, seen = app_log.take_start(app_log.APP_LOG_PATH)
        snapshot = {"start": start.isoformat(),
                    "entries": [[dev, inode, index] for (dev, inode), index in seen]}
        fd, tmp = tempfile.mkstemp(prefix=".ew-uat-mark-", dir=os.path.dirname(MARK))
        try:
            with os.fdopen(fd, "w") as fh:
                json.dump(snapshot, fh)
            os.replace(tmp, MARK)
        finally:
            if os.path.exists(tmp):
                os.unlink(tmp)
        print(f"marked {start.isoformat()} -> {MARK}. Do the dictations, then: python3 Tests/RuntimeUAT/uat.py verdict")
        return 0
    if args.since:
        start = dt.datetime.fromisoformat(args.since)
        seen = frozenset()
    else:
        try:
            with open(MARK) as fh:
                start, seen = _parse_verdict_mark(fh.read())
        except (OSError, ValueError, TypeError, KeyError):
            raise SystemExit("no usable mark; run `uat.py verdict --mark` BEFORE the dictations, or pass --since <ISO-8601>")
    if start.tzinfo is None:
        start = start.astimezone()
    recs = lv.collect_dictations(app_log.log_entries_since(app_log.APP_LOG_PATH, start, seen))
    if not recs:
        print(f"FAIL-CLOSED: no completed dictation since {start.isoformat()}. Either none ran, or the running app is "
              "not a debug build with Debug Mode on, or another process overwrote the log. An empty report is NOT a pass.")
        return 1
    print(f"{len(recs)} dictation(s) since {start.isoformat()}\n")
    for n, r in enumerate(recs, 1):
        print(lv.format_record(n, r, width=args.width))
        print()
    return 0


# -------------------------------------------------------------------- main --

def main(argv=None):
    p = argparse.ArgumentParser(prog="uat.py", description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    sub = p.add_subparsers(dest="verb", required=True)
    r = sub.add_parser("recipes", help="print recipes, harness function status, and the written-recipe index")
    r.add_argument("--names", action="store_true", help="recipe ids only, one per line")
    r.add_argument("--json", action="store_true")
    r.set_defaults(fn=cmd_recipes)
    pre = sub.add_parser("preflight", help="check this machine and write the receipt the gates read")
    pre.add_argument("--silent-probe", action="store_true", help="also record 6 s of silence to detect an occupied room")
    pre.set_defaults(fn=cmd_preflight)
    run = sub.add_parser("run", help="run a recipe and write live-uat.json")
    run.add_argument("recipe", choices=list(cat.RECIPES))
    run.add_argument("--sentence")
    run.add_argument("--expect")
    run.add_argument("--audio")
    run.add_argument("--run-dir", help="save here instead of this worktree's artifact library run")
    run.add_argument("--target", help="paste target bundle id (default: a new TextEdit document)")
    run.set_defaults(fn=cmd_run)
    rc = sub.add_parser("rig-check", help="set up BlackHole and a TextEdit target, prove both, restore; no take")
    rc.set_defaults(fn=lambda _a: 0 if __import__("audio_rig").check() else 3)
    v = sub.add_parser("verdict", help="dictation verdicts from app.log since the mark")
    v.add_argument("--mark", action="store_true")
    v.add_argument("--since")
    v.add_argument("--width", type=int, default=400)
    v.set_defaults(fn=cmd_verdict)
    args = p.parse_args(argv)
    return args.fn(args)


def _self_test():
    """Pure verdict-classifier control. uat.py imports no PyObjC at module level,
    so this runs on the hosted runner and locks the contract Codex diff review
    r2-r5 kept probing."""
    failures, ran = [], []

    def check(name, cond):
        print(("  PASS  " if cond else "  FAIL  ") + name)
        ran.append(name)
        if not cond:
            failures.append(name)

    def rec(result="completed", raw="the quick brown fox", steps=None, take="t1"):
        r = {"result": result, "raw_asr": raw, "steps": steps or {}, "take": take, "reason": "nil"}
        return r

    # #4133: real gate, fake OS reads. This group imports no PyObjC or running app.
    import take_gate
    check("loopback output mute admission", take_gate._output_mute_self_test())

    mark_start, mark_entries = _parse_verdict_mark(
        '{"start":"2026-12-03T23:00:00.900-05:00","entries":[[7,42,3],[7,42,4]]}')
    check("verdict mark preserves the original instant and both same-file log entries",
          mark_start.isoformat() == "2026-12-03T23:00:00.900000-05:00"
          and mark_entries == frozenset({((7, 42), 3), ((7, 42), 4)}))

    # --- classify_transcription ---
    ec, obs, _t, _n = classify_transcription([rec(steps={"LLM Polish": "the quick brown fox"})], "fox")
    check("completed + token present -> pass(0)", ec == 0 and obs == "the quick brown fox")
    ec, _o, _t, _n = classify_transcription([rec(steps={"LLM Polish": "the quick brown dog"})], "fox")
    check("completed + token absent -> fail(1)", ec == 1)
    ec, _o, _t, _n = classify_transcription([rec(result="failed", raw="fox")], "fox")
    check("failed terminal, even with the word -> fail(1)", ec == 1)
    # An early failure legitimately has NO transcript; that is a confirmed failure
    # (exit 1), never lost evidence (exit 2). Codex diff review r6.
    ec, _o, _t, _n = classify_transcription([rec(result="failed", raw=None, steps={})], "fox")
    check("failed terminal with NO transcript -> fail(1), not instrument", ec == 1)
    ec, _o, _t, _n = classify_transcription([rec(result="cancelled", raw=None, steps={})], "fox")
    check("cancelled terminal with no transcript -> fail(1)", ec == 1)
    ec, _o, _t, _n = classify_transcription([rec(result="completed", raw=None, steps={})], "fox")
    check("COMPLETED but no transcript -> instrument(2)", ec == 2)
    ec, _o, _t, _n = classify_transcription([rec(), rec(take="t2")], "fox")
    check("two records -> instrument(2), not 'the newest'", ec == 2)
    ec, _o, _t, _n = classify_transcription([], "fox")
    check("no record -> instrument(2)", ec == 2)
    # An empty final output is emptyOutputRecoveryFloor territory: the delivered
    # text is computed off-log, so a completed take is INCONCLUSIVE, never judged
    # against a pre-floor step (local Codex review, PR #2780).
    ec, obs, _t, _n = classify_transcription(
        [rec(steps={"Filler Removal": "the quick brown fox", "LLM Polish": ""})], "fox")
    check("empty final output -> instrument(2), not a pass on a pre-floor step", ec == 2 and obs is None)

    # --- classify_silent ---
    check("no_speech -> quiet", classify_silent([rec(result="no_speech", raw="")]) == ("quiet", 0))
    check("completed, <2 words from silence -> quiet", classify_silent([rec(result="completed", raw="")]) == ("quiet", 0))
    check("completed, >=2 words -> occupied",
          classify_silent([rec(result="completed", raw="two words here")]) == ("occupied", 3))
    check("completed but transcript lost -> inconclusive",
          classify_silent([rec(result="completed", raw=None)]) == ("inconclusive", None))
    check("failed take -> inconclusive", classify_silent([rec(result="failed", raw="")]) == ("inconclusive", None))
    check("cancelled take -> inconclusive", classify_silent([rec(result="cancelled", raw="")]) == ("inconclusive", None))
    check("no record -> inconclusive", classify_silent([]) == ("inconclusive", None))
    check("two records -> inconclusive", classify_silent([rec(), rec(take="t2")]) == ("inconclusive", None))

    # --- collect_settled gates on STABILITY, not the first record ---
    # A second terminal landing a beat later (two instances answering one PTT
    # gesture) must not be missed; the reader waits for the count to hold across
    # stable_reads (cloud Codex review, PR #2780). Scripted reader + fake clock,
    # no real app.
    def scripted(seq):
        state = {"i": 0}
        def _read():
            v = seq[min(state["i"], len(seq) - 1)]
            state["i"] += 1
            return v
        return _read
    clock = {"t": 0.0}
    def now():
        return clock["t"]
    def tick(_):
        clock["t"] += 0.2
    one, two = [{"take": "a"}], [{"take": "a"}, {"take": "b"}]
    # One record, stable -> returns the single record.
    clock["t"] = 0.0
    r_one = collect_settled(None, None, stable_reads=3, _read=scripted([one, one, one, one, one]), _now=now, _sleep=tick)
    check("collect_settled: one stable record -> 1", len(r_one) == 1)
    # A second terminal appears on read 2; must NOT stop at the first record.
    clock["t"] = 0.0
    r_two = collect_settled(None, None, stable_reads=3,
                            _read=scripted([one, two, two, two, two, two]), _now=now, _sleep=tick)
    check("collect_settled: a late second record is not missed -> 2", len(r_two) == 2)

    # --- which commit the running app is a build of (#4759) ---
    with tempfile.TemporaryDirectory() as tree:
        app_bin = tree + DEV_BUNDLE_SUFFIX
        built = os.path.join(tree, ".derivedData/Dev/Build/Products/Dev/EnviousWispr Local.app/Contents")
        bundles = (os.path.dirname(os.path.dirname(app_bin)), built)
        tool = os.path.join(tree, "scripts/lib/l10n-build-receipt.py")
        parts = ("MacOS/EnviousWispr", "MacOS/EnviousWispr.debug.dylib", "_CodeSignature/CodeResources")
        for path, text in (*((os.path.join(c, part), "a") for c in bundles for part in parts),
                           (tool, "import sys; print('receipt says', sys.argv[sys.argv.index('--commit') + 1]); "
                                  "sys.exit(sys.argv[sys.argv.index('--commit') + 1] != 'HEAD')")):
            os.makedirs(os.path.dirname(path), exist_ok=True)
            with open(path, "w") as fh:
                fh.write(text)
        later, at = os.path.getmtime(app_bin) + 60, lambda *a: build_identity(tree, app_bin, *a)[0]
        check("build identity: receipt of HEAD and the same code -> True, whatever the file times", at(later, "HEAD") is True)
        check("build identity: receipt of another commit -> None", at(later, "OTHER") is None)
        check("build identity: rebuilt, not relaunched -> False", at(later - 120, "HEAD") is False)
        check("build identity: unknown start -> None", at(None, "HEAD") is None)
        dylib = os.path.join(os.path.dirname(app_bin), "EnviousWispr.debug.dylib")
        os.utime(app_bin, (0, 0))
        check("build identity: only the code was rebuilt after launch -> False", at(later - 120, "HEAD") is False)
        os.utime(dylib, (0, 0))
        check("build identity: files swapped in with old times after launch -> None", at(later - 120, "HEAD") is None)
        for part in parts[1:]:
            with open(os.path.join(built, part), "w") as fh:
                fh.write("b")
            check(f"build identity: {part} is another build -> None", at(later, "HEAD") is None)
            with open(os.path.join(built, part), "w") as fh:
                fh.write("a")
        os.remove(tool)
        check("build identity: no receipt tool -> None", at(later, "HEAD") is None)

    # --- silent wav is real ---
    import wave
    p = _silent_wav(6.0)
    with wave.open(p) as wv:
        check("silent wav is ~6 s mono 16-bit", abs(wv.getnframes() / wv.getframerate() - 6.0) < 0.01
              and wv.getnchannels() == 1 and wv.getsampwidth() == 2)

    # --- #5325: who wrote the collected terminal rows ---
    ok_post = lambda: None
    def mine(pid=42, take="t1"):
        return {"result": "completed", "raw_asr": "fox", "steps": {}, "take": take, "pid": pid}
    a = attribute_take([mine()], 42, None, ok_post)
    check("attribution: pinned pid wrote it -> ok", a["ok"] and not a["foreign"])
    a = attribute_take([mine(99)], 42, None, ok_post)
    check("attribution: another pid -> foreign", a["foreign"] and not a["ok"])
    a = attribute_take([mine(), mine(99, "t2")], 42, None, ok_post)
    check("attribution: mixed list (silent probe) -> foreign", a["foreign"])
    a = attribute_take([mine(None)], 42, None, ok_post)
    check("attribution: no pid -> unknown, not foreign", not a["ok"] and not a["foreign"])
    a = attribute_take([mine()], 42, "door not reachable before the take", ok_post)
    check("attribution: pre-take door failed -> unknown", not a["ok"] and not a["foreign"])
    a = attribute_take([mine()], 42, None, lambda: "app relaunched or stopped answering during the take")
    check("attribution: post-take door failed -> unknown", not a["ok"] and "relaunched" in a["reason"])
    a = attribute_take([mine()], None, None, ok_post)
    check("attribution: no pinned pid -> unknown", not a["ok"])
    a = attribute_take([], 42, None, ok_post)
    check("attribution: no terminal -> unknown", not a["ok"] and a["reason"] == "no terminal")

    class _Door:
        launch = "L1"
        def __init__(self, fail=None):
            self.fail = fail
        def status(self):
            if self.fail:
                raise self.fail
            return {}
    code, head, att = settle_attribution([mine()], 0, True, 42, _Door(), None)
    check("receipt: proven attribution keeps build_matches_head and the verdict",
          (code, head, att["ok"], att["launch"]) == (0, True, True, "L1"))
    code, head, att = settle_attribution([mine(99)], 0, True, 42, None, "door not reachable before the take")
    check("receipt: foreign pass with a failed door -> verdict 2, head null", (code, head, att["foreign"]) == (2, None, True))
    code, head, att = settle_attribution([mine(), mine(99, "t2")], 0, True, 42, _Door(), None)
    check("receipt: silent-probe mixed list -> verdict 2, head null", (code, head) == (2, None))
    code, head, att = settle_attribution([mine()], 1, False, 42, _Door(OSError("gone")), None)
    check("receipt: lost door after the take keeps the verdict, head null", (code, head, att["ok"]) == (1, None, False))
    code, head, att = settle_attribution([mine()], 0, True, 42, _Door(RuntimeError("ps failed")), None)
    check("receipt: process listing failure after the take keeps the verdict, head null", (code, head) == (0, None))
    code, head, att = settle_attribution([mine(None)], 0, True, 42, _Door(), None)
    check("receipt: legacy terminal keeps the verdict, head null", (code, head) == (0, None))

    # --- a take is always saved, and an earlier pass can be found ---
    with tempfile.TemporaryDirectory() as temp:
        tree, library = os.path.join(temp, "tree"), os.path.join(temp, "library")
        os.makedirs(tree)
        os.makedirs(library)
        tool = os.path.join(temp, "artifact")
        with open(tool, "w") as fh:
            fh.write(f"#!{sys.executable}\nimport sys, tempfile\n"
                     f"assert sys.argv[1] == 'new' and sys.argv[2].startswith('uat-takes-')\n"
                     f"print(tempfile.mkdtemp(dir={library!r}))\n")
        os.chmod(tool, 0o755)
        first = resolve_run_dir(None, tree, tool)
        check("run folder: made by the artifact tool without --run-dir",
              first is not None and os.path.dirname(first) == library)
        check("run folder: the pointer is reused", resolve_run_dir(None, tree, tool) == first
              and len(os.listdir(library)) == 1)
        os.rmdir(first)
        second = resolve_run_dir(None, tree, tool)
        check("run folder: a deleted folder is replaced", second is not None and second != first
              and os.path.isdir(second))
        missing = os.path.join(temp, "no-such-tool")
        os.remove(os.path.join(tree, RUN_DIR_POINTER))
        check("run folder: missing tool -> None, no refusal", resolve_run_dir(None, tree, missing) is None)
        check("run folder: explicit --run-dir works without the tool", resolve_run_dir(temp, tree, missing) == temp)
        check("run folder: explicit --run-dir that does not exist -> None",
              resolve_run_dir(os.path.join(temp, "absent"), tree, tool) is None)
        a, b = (script_run_dir(None, tree, "meeting", tool) for _ in range(2))
        check("script recipe: each run gets its own subfolder", a and b and a != b
              and os.path.basename(a).startswith("meeting-") and os.path.dirname(a) == os.path.dirname(b))
        check("script recipe: explicit --run-dir is used as given",
              script_run_dir(temp, tree, "meeting", tool) == temp)
        check("script recipe: missing tool and no --run-dir -> None",
              script_run_dir(None, os.path.join(temp, "other"), "meeting", missing) is None)

        sentence, clip = take_inputs("quality", {"function": "record_tts"}, None, None)
        good = {"recipe": "quality", "sentence": sentence, "audio_clip": clip, "head_sha": "abc",
                "exit_code": 0, "build_matches_head": True, "ran_at": "2026-01-01T00:00:00+00:00",
                "speech_engine": "parakeet", "expected_token": "fox"}
        check("no saved take -> no earlier pass", passed_take(temp, "quality", sentence, clip, "abc") is None)
        one, latest = write_take(temp, "quality", good)
        two, _ = write_take(temp, "quality", dict(good, exit_code=1, ran_at="2026-01-02T00:00:00+00:00"))
        with open(latest) as fh:
            newest = json.load(fh)
        check("two takes give two files and live-uat.json is the latest",
              one != two and os.path.isfile(one) and os.path.isfile(two) and newest["exit_code"] == 1)
        check("earlier pass: found for the same recipe, sentence, clip and commit",
              passed_take(temp, "quality", sentence, clip, "abc")
              == (one, good["ran_at"], "expected 'fox', speech parakeet, polish None"))
        for name, key in (("recipe", ("ptt", sentence, clip, "abc")), ("sentence", ("quality", "other", clip, "abc")),
                          ("clip", ("quality", sentence, "/other.wav", "abc")),
                          ("commit", ("quality", sentence, clip, "def"))):
            check(f"earlier pass: another {name} -> none", passed_take(temp, *key) is None)
        for name, change in (("a failed take", {"exit_code": 1}), ("an unproven build", {"build_matches_head": None})):
            with open(one, "w") as fh:
                json.dump(dict(good, **change), fh)
            check(f"earlier pass: {name} is not one", passed_take(temp, "quality", sentence, clip, "abc") is None)

    check("engine fields: unproven take -> null",
          engine_fields([{"backend": "parakeet"}], {"ok": False}, None)
          == {"speech_engine": None, "polish_setting": None})

    class _Settings:
        def values(self, *keys):
            return {"llmProvider": "ollama", "llmModel": "cloud-model", "ollamaModel": "local-model"}

    check("engine fields: proven take names the speech engine and the polish model in use",
          engine_fields([{"backend": "parakeet"}], {"ok": True}, _Settings())
          == {"speech_engine": "parakeet", "polish_setting": {"provider": "ollama", "model": "local-model"}})

    # Counted from the rows that RAN, never a literal (a hardcoded total drifts
    # the first time a check is added and reports N/N+1 as a pass).
    total = len(ran)
    if failures:
        print(f"\nuat self-test: {len(failures)} of {total} FAILED")
        return 1
    print(f"\nuat self-test: {total}/{total} passed")
    return 0


if __name__ == "__main__":
    if "--self-test" in sys.argv:
        sys.exit(_self_test())
    sys.exit(main())
