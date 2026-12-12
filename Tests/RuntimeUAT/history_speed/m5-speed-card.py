"""Card actions on a recorded dictation: Show edits and Play (#4586 WP-A, parent scope 2026-11-17).

On the Dictations tab of a running subject, the driver picks the first visible card that has both a
"Play" and a "Show edits" button, then for each of N repeats:

- Show edits: press it (AXPress, timestamp taken right before the press), confirm by AX that the
  card now offers "Hide edits" and keeps offering it for HOLD_MS. Then press "Hide edits" and wait
  until the card shows "Show edits" again (untimed).
- Play: press Play, confirm by AX that the card shows "Pause" and keeps it; then press Pause.

Number per press: `first_change_ms`, press to the first captured frame of the list that differs from
the last frame before the press (the first visible response). Neither view holds a still picture
(the playing card animates; the edits view can keep changing), so no "final picture" endpoint is
claimed; for Show edits the driver watches for EDITS_HOLD_MS and `edits_settled_ms` is the last
change when the picture was still at the end (the opened view finished drawing); `last_change_before_hold_end_ms` records when the picture last changed before the hold
ended, and `still_at_hold_end` whether it was still. Upper bounds: capture misses some frames. The Mac's sound output is switched to "BlackHole 2ch"
  for the run and restored afterwards, so the room stays silent.

Both are upper bounds on the first correct picture (capture misses some frames). The AX labels
("Hide edits", "Pause") are read from the card's row only.

Usage: python3 m5-speed-card.py <pid> <subject .app> <new out dir> [--repeats 10]
The caller holds the dev-app lock and runs the subject inside fixture.ContainedSession.
"""
import json
from math import ceil
from pathlib import Path
import signal
import statistics
import subprocess
import sys
import time

HERE = Path(__file__).resolve().parent
RUNTIME_UAT = HERE.parent
HOLD_MS = 300
EDITS_HOLD_MS = 2000   # the edits view keeps changing after it opens: watch long enough to see it settle
DEADLINE_S = 10.0
SCROLL_BAR = 20
SILENT_OUTPUT = "BlackHole 2ch"


def percentiles(values):
    values = sorted(values)
    if not values:
        return {"n": 0}
    return {"n": len(values), "p50": statistics.median(values), "p95": values[ceil(len(values) * .95) - 1],
            "max": values[-1]}


def main():
    argv = sys.argv[1:]
    if len(argv) < 3 or argv[0] in ("-h", "--help"):
        print(__doc__)
        return 2
    sys.path.insert(0, str(RUNTIME_UAT))
    import audio_route_lease
    try:
        # #4312: before the output folder, the app or the UI: no other harness may switch the
        # Mac's audio, or lose its focus to this one, while this one holds the output. The
        # original output is kept in memory only, so a SIGKILL here still leaves no journal.
        held = audio_route_lease.acquire("m5-speed-card")
    except (audio_route_lease.RouteBusy, RuntimeError) as busy:
        print(f"refusing to run: {busy}", file=sys.stderr)
        return 2
    try:
        return _main(argv)
    finally:
        held.release()


def _main(argv):
    sys.path.insert(0, str(HERE))
    import ctypes
    import ui_helpers as ui
    import wispr_eyes as eyes
    import fixture
    import history_reader as hr
    import load_tools
    import search_frames

    pid, subject, out = int(argv[0]), Path(argv[1]), Path(argv[2])
    repeats = int(argv[argv.index("--repeats") + 1]) if "--repeats" in argv else 10
    fixture._default_owner_check()
    expected_executable = fixture.require_subject_pid(pid, subject)
    recorder_bin = RUNTIME_UAT.parent.parent / "build" / "history_speed" / "frame_recorder"
    out.mkdir(parents=True, exist_ok=False)
    libc = ctypes.CDLL("/usr/lib/libSystem.dylib")
    libc.mach_absolute_time.restype = ctypes.c_uint64

    class Timebase(ctypes.Structure):
        _fields_ = [("numer", ctypes.c_uint32), ("denom", ctypes.c_uint32)]
    tb = Timebase()
    libc.mach_timebase_info(ctypes.byref(tb))
    ms = lambda ticks: ticks * tb.numer / tb.denom / 1e6

    eyes.find_app_pid = ui.find_app_pid = lambda *a, **kw: pid
    eyes.connect()
    ui.activate_app(pid)
    assert eyes.nav("History"), "History did not open"
    window = (ui.get_attr(eyes._app, "AXWindows") or [None])[0]
    control = hr.find_button(window, "Dictations")
    assert control is not None and ui.perform_action(control, "AXPress") is not False

    def wait(predicate, timeout, what):
        deadline = time.monotonic() + timeout
        while time.monotonic() < deadline:
            value = predicate()
            if value:
                return value
            time.sleep(0.01)  # deadline-fallback: paced AX read inside a deadline-bounded signal wait
        raise RuntimeError(f"timed out waiting for {what}")

    table, area = wait(lambda: (lambda t: t if t[0] is not None else None)(hr.find_list(window)), 15, "the list")
    hr.require_unfiltered(window, "Dictations")

    def button(row, title):
        for element in ui.find_all_elements(row, "AXButton", max_depth=12):
            if ui.get_attr(element, "AXTitle") == title or ui.get_attr(element, "AXDescription") == title:
                return element
        return None

    def pick_row():
        for row in ui.get_attr(table, "AXVisibleRows") or []:
            if button(row, "Play") is not None and button(row, "Show edits") is not None:
                return row
        return None

    row = wait(pick_row, 15, "a visible card with Play and Show edits")
    row_index = ui.get_attr(row, "AXIndex")

    def current_row():
        for candidate in ui.get_attr(table, "AXVisibleRows") or []:
            if ui.get_attr(candidate, "AXIndex") == row_index:
                return candidate
        return None

    a, w = ui.element_frame(area), ui.element_frame(window)
    crop = f"{a['x'] - w['x']},{a['y'] - w['y']},{a['width'] - SCROLL_BAR},{a['height']}"

    def start_recorder(path):
        recorder = subprocess.Popen([str(recorder_bin), "--pid", str(pid), "--seconds", "60", "--out", str(path),
                                     "--crop", crop], stdout=subprocess.PIPE, text=True, bufsize=1)
        if not recorder.stdout.readline().startswith('{"ready"'):
            recorder.kill()
            raise RuntimeError("frame recorder did not start")
        return recorder

    def stop_recorder(recorder, path):
        recorder.send_signal(signal.SIGTERM)
        recorder.communicate(timeout=60)  # deadline-fallback: waits for the recorder to write and exit
        lines = [json.loads(l) for l in path.read_text().splitlines() if l.strip()]
        if lines[0].get("stopped_by") != "signal" or lines[0].get("stop_error"):
            raise RuntimeError(f"capture invalid: stopped by {lines[0].get('stopped_by')}, error {lines[0].get('stop_error')}")
        return lines[0], lines[1:]

    def restore_card(press_title, undo_title):
        """Undo the press (Hide edits / Pause) and VERIFY the card is back to `press_title`; raises
        when it is not, so no later measurement runs on an expanded or playing card."""
        row = current_row()
        undo = button(row, undo_title) if row is not None else None
        if undo is not None:
            ui.perform_action(undo, "AXPress")
        wait(lambda: current_row() is not None and button(current_row(), press_title) is not None, DEADLINE_S,
             f"{press_title} back on the card")

    def timed_press(name, press_title, done_title, undo_title, rep, hold_ms=HOLD_MS):
        restore = lambda: restore_card(press_title, undo_title)
        """Press `press_title` on the card, confirm `done_title` appears and holds, time the picture,
        then press `undo_title` and wait for `press_title` to return (untimed)."""
        path = out / f"{name}-{rep}.jsonl"
        recorder = start_recorder(path)
        stopped = False
        try:
            target = button(current_row(), press_title)
            if target is None:
                return {"result": "invalid", "reason": f"no {press_title} button"}
            pressed = libc.mach_absolute_time()
            ui.perform_action(target, "AXPress")
            wait(lambda: current_row() is not None and button(current_row(), done_title) is not None, DEADLINE_S,
                 f"{done_title} on the card")
            confirmed = libc.mach_absolute_time()
            hold_end = time.monotonic() + hold_ms / 1000
            held = True
            while time.monotonic() < hold_end:
                if button(current_row(), done_title) is None:
                    held = False
                time.sleep(0.03)  # deadline-fallback: paced AX read inside the hold
            held_until = libc.mach_absolute_time()
            header, frames = stop_recorder(recorder, path)
            stopped = True
        finally:
            if not stopped:
                recorder.kill()
                recorder.wait()
                restore()   # an error after the press must not leave edits open or audio playing
        record = {"ax_confirm_ms": round(ms(confirmed - pressed), 1), "held_by_ax": held}
        reference, _ = search_frames.reference_from_frames(frames, held_until, header["timebase_numer"],
                                                           header["timebase_denom"], HOLD_MS)
        complete = search_frames.complete_frames(frames)
        before = [f for f in complete if f["display"] < pressed]
        after = [f for f in complete if f["display"] >= pressed]
        if not held:
            record.update(result="unknown", reason=f"the card stopped showing {done_title} during the hold")
        elif not before or not after:
            record.update(result="unknown", reason="no captured frame before or after the press")
        else:
            base = before[-1]["hash"]
            first = next((f for f in after if f["hash"] != base), None)
            if first is None:
                record.update(result="unknown", reason="the picture never changed after the press")
            else:
                # The last frame before the press starts the chain, so a view that draws in one
                # captured update still has a last change (cloud review).
                changes = [before[-1]] + [f for f in after if f["display"] <= held_until]
                last_change = None
                for previous, current in zip(changes, changes[1:]):
                    if current["hash"] != previous["hash"]:
                        last_change = current
                record.update(result="timed", first_change_ms=round(ms(first["display"] - pressed), 1),
                              last_change_before_hold_end_ms=round(ms(last_change["display"] - pressed), 1)
                              if last_change else None,
                              still_at_hold_end=reference is not None)
        restore()
        time.sleep(0.5)  # settle: let the card finish collapsing before the next recording starts
        return record

    return _timed_run(out, pid, expected_executable, row_index, repeats, timed_press, load_tools)


def _timed_run(out, pid, expected_executable, row_index, repeats, timed_press, load_tools):
    import audio_route_lease
    previous_output = subprocess.run(["SwitchAudioSource", "-c", "-t", "output"], capture_output=True,
                                     text=True).stdout.strip()
    if not previous_output:
        raise SystemExit("cannot read the current sound output; refusing to switch it")
    report = {"pid": pid, "executable": expected_executable, "row_index": row_index,
              "conditions_start": load_tools.machine_conditions(), "edits": [], "play": [],
              "output_during_run": SILENT_OUTPUT, "output_restored_to": previous_output}
    try:
        # The switch sits inside the try, so the finally restores the output whatever happens next.
        subprocess.run(["SwitchAudioSource", "-t", "output", "-s", SILENT_OUTPUT], check=True, capture_output=True,
                       pass_fds=audio_route_lease.held_fds())
        now = subprocess.run(["SwitchAudioSource", "-c", "-t", "output"], capture_output=True, text=True).stdout.strip()
        if now != SILENT_OUTPUT:
            raise RuntimeError(f"sound output is {now!r}, not {SILENT_OUTPUT!r}; refusing to play")
        for rep in range(repeats):
            report["edits"].append(timed_press("edits", "Show edits", "Hide edits", "Hide edits", rep,
                                               EDITS_HOLD_MS))
            report["play"].append(timed_press("play", "Play", "Pause", "Pause", rep))
            print(json.dumps({"rep": rep, "edits": report["edits"][-1], "play": report["play"][-1]}), flush=True)
    finally:
        subprocess.run(["SwitchAudioSource", "-t", "output", "-s", previous_output], capture_output=True,
                       pass_fds=audio_route_lease.held_fds())
        report["output_after"] = subprocess.run(["SwitchAudioSource", "-c", "-t", "output"], capture_output=True,
                                                text=True).stdout.strip()
        if report["output_after"] != previous_output:   # loud on every exit path, including an exception
            print(f"SOUND OUTPUT NOT RESTORED: {report['output_after']!r}, was {previous_output!r}", file=sys.stderr)
    report["edits_settled_ms"] = percentiles([r["last_change_before_hold_end_ms"] for r in report["edits"]
                                              if r.get("result") == "timed" and r.get("still_at_hold_end")
                                              and r.get("last_change_before_hold_end_ms") is not None])
    for key in ("edits", "play"):
        report[f"{key}_first_change_ms"] = percentiles([r["first_change_ms"] for r in report[key]
                                                        if r.get("result") == "timed"])
        report[f"{key}_untimed"] = sum(1 for r in report[key] if r.get("result") != "timed")
    report["conditions_end"] = load_tools.machine_conditions()
    restored = report["output_after"] == previous_output
    report["output_restored"] = restored
    (out / "report.json").write_text(json.dumps(report, indent=1))
    print(json.dumps({k: report[k] for k in ("edits_first_change_ms", "edits_settled_ms", "play_first_change_ms", "edits_untimed",
                                             "play_untimed", "output_after")}))
    if not restored:
        print(f"SOUND OUTPUT NOT RESTORED: {report['output_after']!r}, was {previous_output!r}", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
