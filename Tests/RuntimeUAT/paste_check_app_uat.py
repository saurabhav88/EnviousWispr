#!/usr/bin/env python3
"""Does a dictation land in one named app, and what does the paste check say there? (#4047)

    python3 Tests/RuntimeUAT/paste_check_app_uat.py --app <bundle id> [--takes N] [--source saved|tts]
        [--sentence TEXT] [--seed S] [--clear none|ctrl-u] [--wait MAX_SECONDS] [--run-dir D]
    python3 Tests/RuntimeUAT/uat.py run paste-check-app --target <bundle id> --run-dir D   (front door)

Put the app's text field (or terminal prompt) in front first; the script never stages a field.
Every take is a silent push-to-talk dictation through the audio rig (BlackHole in and out, the
app's microphone pinned, everything restored at the end). One row per take: the paste route, the
`PASTE_LANDING` verdict and whether the row is VALID. VALID means a usable observation, not that
the words landed: one recording through the virtual device that completed, no failed take check,
exactly one paste cascade (into the named app, on a known route) and, on a key-paste route, exactly
one landing line for that app and route (a direct `ax_direct` write or clipboard-only runs no
landing check and reads `not_applicable`). A take whose evidence is missing gets an INVALID row;
the run stops on a setup failure or a take not proven stopped, and still writes its results. Anything else (a panel took the focus, extra recordings started) is
INVALID and never evidence. Whether the words really landed is the caller's screenshot.

COPIES (#4664): with `--source tts` each row also reads the target app's focused text field through
Accessibility before and after the take and counts how many more times the DELIVERED text (this take's
final logged text from app.log, `log_verdict.final_text`, without final punctuation, case-insensitive;
not the spoken sentence, which polish or number formatting may change) appears in it: `copies=1` is one delivery, `copies=2` a
double paste. The cascade count cannot see a double that the DESTINATION produces (Telegram applies
an accessibility write that reports an error, and the app then pastes again: 28 takes read
`cascades=1` while every one doubled). `copies=-` means it could not be read (saved source, no
focused field, no readable value, the focused element changed during the take, or no single
delivered text in the take's log). In `--source tts` a valid take that reads `copies=-` makes the run
exit 1: could-not-tell is never a pass. Whitespace runs (line breaks included) compare as one space.
Known limits: one snapshot ~0.5 s after the cascade can miss a copy that lands later, and a copy
inserted INSIDE an existing occurrence of the same text (`a|b` + `ab`) can read 0. The field text is read on this Mac only and never stored.

`--source saved` (default) replays the founder's own saved dictations
(`~/Library/Application Support/EnviousWispr/dictation-audio/*/raw.wav`, completed, 2 to 8 s,
some speech above -30 dBFS). That folder is the retired DEBUG archive's historical raw corpus
(#1230); the app stopped writing it in #3147, and History's compressed recordings are not
equivalent raw samples. The archive is recorded at the mic's own low level, so each clip is
loudness-normalised into a temporary folder that is deleted at the end; nothing leaves the Mac.
`--source tts` speaks a fixed sentence instead.

Known limit: the cascade and landing reads use byte offsets into app.log, so a log rotation
inside a take makes that row INVALID (never a wrong VALID).

`--clear ctrl-u` empties a shell prompt after each take (terminals); `none` (default) leaves the
text for the caller to remove. Run `--takes 1` first as a smoke test.

Exit 0 when every take was valid and no measured take read other than `copies=1`, 1 when any was
invalid (including a failed take setup check) or any measured take read `copies` other than 1,
2 when the setup failed or the clipboard could not be restored.
"""
import argparse
import array
import glob
import json
import os
import random
import subprocess
import sys
import tempfile
import time
import wave

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE)

import last_dictation_uat as u  # noqa: E402
import learn_from_edits_apps_uat as apps  # noqa: E402
import paste_landing_uat as p  # noqa: E402
import take_gate as tg  # noqa: E402
import wispr_eyes as w  # noqa: E402
from log_verdict import collect_dictations, final_text  # noqa: E402
from ui_helpers import get_attr, get_ax_app  # noqa: E402
from audio_rig import AppTarget, AudioRig, _wait_frontmost  # noqa: E402

ARCHIVE = os.path.expanduser("~/Library/Application Support/EnviousWispr/dictation-audio")
SENTENCE = "Send the draft to Maya tomorrow morning."
KEY_TIERS = p.KEY_TIERS  # the routes that run the landing check (one owner)


def field_text(bundle_id):
    """(element, text) of the focused text field in `bundle_id`'s app, or None when unreadable.

    The element itself is kept so a count never compares two different fields (`same_field`)."""
    from AppKit import NSRunningApplication
    running = NSRunningApplication.runningApplicationsWithBundleIdentifier_(bundle_id)
    if len(running) != 1:
        return None
    focused = get_attr(get_ax_app(running[0].processIdentifier()), "AXFocusedUIElement")
    if focused is None:
        return None
    value = get_attr(focused, "AXValue")
    if not isinstance(value, str):
        return None
    return focused, str(value)


def delivered_text(take_log):
    """This take's delivered text from its app.log slice, or None unless exactly one dictation."""
    records = collect_dictations(take_log.splitlines())
    return final_text(records[0]) if len(records) == 1 else None


def same_field(a, b):
    """Whether two AX element references name the same element (CFEqual, not Python identity)."""
    from CoreFoundation import CFEqual
    return bool(CFEqual(a, b))


def _norm(text):
    return " ".join(text.split()).lower()


def copies_of(sentence, before, after):
    """How many more times `sentence` (no final punctuation, any case, whitespace runs as one
    space) appears after the take. `before`/`after` are `field_text` results; None when either is
    unreadable or they name different fields."""
    if sentence is None or before is None or after is None or not same_field(before[0], after[0]):
        return None
    core = _norm(sentence).rstrip(".!?").strip()
    if not core:
        return None
    return _norm(after[1]).count(core) - _norm(before[1]).count(core)


def saved_clips(seed):
    """Completed saved dictations of 2-8 s with some speech above -30 dBFS, shuffled by `seed`."""
    clips = []
    for meta in glob.glob(os.path.join(ARCHIVE, "*", "meta.json")):
        try:
            with open(meta) as fh:
                info = json.load(fh)
        except (OSError, ValueError):
            continue
        wav = os.path.join(os.path.dirname(meta), "raw.wav")
        if info.get("outcome") != "completed" or not 2000 <= info.get("durationMs", 0) <= 8000:
            continue
        try:
            with wave.open(wav) as fh:
                if fh.getsampwidth() != 2:
                    continue
                samples = array.array("h", fh.readframes(fh.getnframes()))
        except (OSError, wave.Error):
            continue
        if samples and max(abs(x) for x in samples) >= 1000:
            clips.append(wav)
    clips.sort()
    random.Random(seed).shuffle(clips)
    return clips


def normalised(clip, folder, n):
    """The clip at speech level (the archive is recorded at the mic's own low level)."""
    out = os.path.join(folder, f"take-{n}.wav")
    subprocess.run(["ffmpeg", "-y", "-loglevel", "error", "-i", clip, "-af", "loudnorm=I=-18:TP=-2",
                    "-ar", "48000", out], check=True)
    return out


class NoiseFloor:
    """A -80 dBFS noise floor on BlackHole for the whole run. Between takes BlackHole otherwise
    carries exact digital zeros, the dead-air detector retires the warm source, and the next take
    ends `zero_signal` (measured 2026-10-24: take 2 onwards, once takes ran back to back; the old
    100 s stall had hidden it). Recipe: code-tooling.md FACT: a-specific-input-CHANNEL-is-drivable-
    with-a-loopback-device."""

    def __init__(self, folder):
        self.path = os.path.join(folder, "noise-floor.wav")
        self.proc = None

    def __enter__(self):
        subprocess.run(["ffmpeg", "-y", "-loglevel", "error", "-f", "lavfi", "-i",
                        "anoisesrc=color=white:amplitude=0.0001:sample_rate=48000:duration=3600",
                        self.path], check=True)
        # Output is BlackHole inside the rig, so nothing is audible.
        self.proc = subprocess.Popen(["afplay", self.path], stdout=subprocess.DEVNULL,
                                     stderr=subprocess.DEVNULL)
        time.sleep(0.5)  # settle: afplay opens the device; no ack
        return self

    def __exit__(self, *_):
        if self.proc is not None and self.proc.poll() is None:
            self.proc.terminate()
            try:
                self.proc.wait(timeout=5)
            except subprocess.TimeoutExpired:
                self.proc.kill()
        return False


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--app", required=True, help="bundle id of the frontmost target app")
    parser.add_argument("--takes", type=int, default=1)
    parser.add_argument("--source", choices=["saved", "tts"], default="saved")
    parser.add_argument("--sentence", default=SENTENCE,
                        help="what --source tts speaks (default: the fixed sentence)")
    parser.add_argument("--seed", type=int, default=4047)
    parser.add_argument("--clear", choices=["none", "ctrl-u"], default="none")
    parser.add_argument("--wait", type=float, default=30.0,
                        help="most seconds to wait after key release for the take's dictation_terminal line")
    parser.add_argument("--run-dir", help="write the rows to <run dir>/paste-check-app.json (uat.py run passes it)")
    args = parser.parse_args()
    if args.takes < 1:
        parser.error("--takes must be at least 1")
    if not args.sentence.strip():
        parser.error("--sentence must not be empty")
    clips = saved_clips(args.seed) if args.source == "saved" else []
    if args.source == "saved" and len(clips) < args.takes:
        print(f"SETUP: only {len(clips)} usable saved dictations for {args.takes} takes")
        _refusal_receipt(args)
        return 2
    import audio_route_lease
    try:
        # #4312: one owner of the Mac's audio for the whole run, before the clipboard is saved.
        held = audio_route_lease.acquire("paste_check_app_uat")
    except (audio_route_lease.RouteBusy, RuntimeError, OSError) as busy:
        print(f"SETUP: {busy}")
        _refusal_receipt(args)
        return 2  # a setup refusal, as uat_catalog documents for paste-check-app
    try:
        return _run(args, clips)
    finally:
        held.release()


def _refusal_receipt(args):
    """A refused run's receipt: no takes, setup failed, the clipboard never touched. It goes to
    its own per-attempt file: a refused run holds no lock, so it never writes the report another
    run may be writing. Exit 2 is the verdict; a report already in the folder is not this run's."""
    if not args.run_dir:
        return
    try:
        _write_refusal(args)
    except OSError as error:
        # Best effort: the setup verdict is exit 2 whether or not the receipt can be written.
        print(f"SETUP: the refusal receipt could not be written: {error!r}")


def _write_refusal(args):
    if args.run_dir:
        name = f"paste-check-app.refused-{os.getpid()}-{int(time.time())}.json"
        with open(os.path.join(args.run_dir, name), "w") as fh:
            json.dump({"app": args.app, "source": args.source, "seed": args.seed,
                       "sentence": args.sentence if args.source == "tts" else None,
                       "clipboard_restored": True, "setup_failed": True, "rows": []}, fh, indent=2)


def _run(args, clips):
    w._INPUT_WARN = False
    w.connect()
    try:
        snapshot = u.pasteboard_snapshot()
    except u.Aborted as e:
        print(f"SETUP: {e}")
        return 2
    rows = []
    restored = False
    run_failed = False
    known_tiers = {"ax_direct", "clipboard_only", *KEY_TIERS}

    try:
        with tempfile.TemporaryDirectory(prefix="ew-paste-check-") as folder, \
                AudioRig(target=AppTarget(args.app)) as rig, NoiseFloor(folder):
            for n in range(1, args.takes + 1):
                start = time.monotonic()
                checks_before = len(u.results)
                base = None
                lines, cascades = [], []
                text = ""
                error = ""
                field_before = field_after = None

                try:
                    audio = (normalised(clips[n - 1], folder, n)
                             if args.source == "saved" else None)
                    rig.target.activate()
                    if not _wait_frontmost(args.app):
                        raise tg.SetupFailed(
                            "paste-target", f"{args.app} did not come to the front")
                    base = u.log_size()
                    if audio is None:
                        field_before = field_text(args.app)
                    # The cascade line first: only a key paste writes a PASTE_LANDING line, so
                    # the landing check is waited for only when the route was one (#4047).
                    lines, cascades = p.take(
                        args.app, base, bundle=args.app, route=rig.route,
                        sentence=args.sentence if audio is None else "(saved dictation)",
                        audio=audio, wait=args.wait, until_terminal=True,
                        expect_landing=False)

                    mine = [c for c in cascades if c[1].strip() == args.app]
                    if len(mine) == 1 and mine[0][0] in KEY_TIERS:
                        u.wait_for(
                            "a PASTE_LANDING line",
                            lambda: p.LANDING.search(u.log_since(base)),
                            deadline=25.0)

                    # Judge on the final evidence: recordings and cascades that appeared during
                    # that wait count too.
                    if not u.stop_any_live_take(base_offset=base):
                        p.TAKE_STUCK["stuck"] = True
                        raise p.LiveTakeNotStopped("the take was not proven stopped")
                    text = u.log_since(base)
                    lines = p.LANDING.findall(text)
                    cascades = p.CASCADE.findall(text)
                    if audio is None:
                        time.sleep(0.5)  # settle: a late second copy lands after the cascade; no ack
                        field_after = field_text(args.app)

                except (tg.SetupFailed, tg.CouldNotTell, u.Aborted,
                        OSError, subprocess.SubprocessError) as exc:
                    error = str(exc)
                    # Only a missing signal with the take proven over may continue the run.
                    recoverable = (
                        isinstance(exc, tg.CouldNotTell)
                        and not p.TAKE_STUCK["stuck"]
                        and tg.stop_active_take() == (True, True))
                    if not recoverable:
                        run_failed = True

                mine = [c for c in cascades if c[1].strip() == args.app]
                tier = mine[0][0] if mine else "-"
                key_route = len(mine) == 1 and tier in KEY_TIERS
                landing_matches = (
                    len(lines) == 1
                    and lines[0][0] == tier
                    and lines[0][3] == args.app)
                failed = [
                    r for r in u.results[checks_before:]
                    if r[1] in ("FAIL", "ABORT")]

                valid = (
                    not error and not failed
                    and len(cascades) == len(mine) == 1
                    and tier in known_tiers
                    and text.count("Recording started") == 1
                    and tg.TRANSPORT.findall(text) == ["virtual"]
                    and tg.TERMINAL.findall(text) == ["completed"]
                    and (landing_matches if key_route else len(lines) == 0))
                verdict = (
                    f"{lines[0][1]}/{lines[0][2]}"
                    if key_route and landing_matches else
                    "not_applicable"
                    if len(mine) == 1 and tier in known_tiers
                    and not key_route and not lines else "-")
                copies = (copies_of(delivered_text(text), field_before, field_after)
                          if args.source == "tts" and text else None)
                rows.append((n, valid, tier, verdict, time.monotonic() - start, copies))
                print(
                    f"ROW {n} {'VALID' if valid else 'INVALID'} "
                    f"tier={tier} verdict={verdict} "
                    f"copies={'-' if copies is None else copies} cascades={len(cascades)} "
                    f"landing_lines={len(lines)} failed_checks={len(failed)} "
                    f"secs={rows[-1][4]:.0f} error={error!r}", flush=True)

                if run_failed:
                    break
                if args.clear == "ctrl-u":
                    rig.target.activate()
                    apps.press("u", args.app, ctrl=True)
                    time.sleep(0.3)  # settle: the shell redraws the emptied prompt; no ack

    except (tg.SetupFailed, tg.CouldNotTell, u.Aborted,
            OSError, subprocess.SubprocessError) as exc:
        print(f"SETUP: {exc}")
        run_failed = True
    finally:
        try:
            restored = bool(u.pasteboard_restore(snapshot))
        except Exception as exc:
            print(f"SETUP: clipboard restore raised {exc!r}")
        print(f"clipboard restored: {restored}")

    valid_rows = [r for r in rows if r[1]]
    counts = {}
    for row in valid_rows:
        counts[row[3]] = counts.get(row[3], 0) + 1
    copy_counts = {}
    for row in valid_rows:
        key = "-" if row[5] is None else row[5]
        copy_counts[key] = copy_counts.get(key, 0) + 1
    print(f"SUMMARY {len(rows)} takes, {len(valid_rows)} valid; verdicts {counts}; "
          f"copies {copy_counts}")
    if args.run_dir:
        with open(os.path.join(args.run_dir, "paste-check-app.json"), "w") as fh:
            json.dump({
                "app": args.app, "source": args.source, "seed": args.seed,
                "sentence": args.sentence if args.source == "tts" else None,
                "clipboard_restored": restored, "setup_failed": run_failed,
                "rows": [
                    {"take": r[0], "valid": r[1], "tier": r[2],
                     "verdict": r[3], "seconds": round(r[4], 1), "copies": r[5]}
                    for r in rows]
            }, fh, indent=2)
    if run_failed or not restored:
        return 2
    doubled = [r for r in valid_rows if r[5] is not None and r[5] != 1]
    unmeasured = [r for r in valid_rows if args.source == "tts" and r[5] is None]
    if unmeasured:
        print(f"COPIES: could not tell on {len(unmeasured)} valid take(s); not a pass")
    return (0 if len(valid_rows) == len(rows) == args.takes and not doubled and not unmeasured
            else 1)

if __name__ == "__main__":
    sys.exit(main())
