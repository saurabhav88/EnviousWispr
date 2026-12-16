#!/usr/bin/env python3
"""The closed sets behind `uat.py` (#2775): which recipes exist, which harness
functions can be trusted, and where the written recipes live.

ONE OWNER for facts that used to live in four places and disagreed: the
wispr-eyes skill, the wispr-eyes agent definition, `code-tooling.md`
FACT: uat-tool-boundaries, and each session's memory. `uat.py recipes` prints
this module; the docs point here rather than carrying their own copy.

The self-test parses `wispr_eyes.py` with `ast` (never imports it, so this runs
on the hosted runner, #2426) and requires `HARNESS_STATUS` to cover every
public top-level name in BOTH directions. A new public function with no row
FAILS CI; a row for a deleted function FAILS CI. That is the mechanism that
keeps the table honest, not anyone's diligence.

    python3 Tests/RuntimeUAT/uat_catalog.py --self-test
"""

import ast
import os
import re
import subprocess
import sys

HERE = os.path.dirname(os.path.abspath(__file__))
WISPR_EYES = os.path.join(HERE, "wispr_eyes.py")
SCENARIOS_MD = os.path.join(HERE, "SCENARIOS.md")

# --------------------------------------------------------------------------
# Recipes: the closed set `uat.py run <id>` accepts and the validators check.
# `function` must be a HARNESS_STATUS key with status `recipe`.
# `audio` says whether the recipe plays speech. Every recipe that records runs inside
# `audio_rig.AudioRig` (#3764): BlackHole and a proven paste target, or exit 3.
# --------------------------------------------------------------------------
RECIPES = {
    "heart-path": {
        "function": "test_recording",
        "purpose": "Menu-driven record -> TTS through BlackHole -> stop -> pipeline completes and pastes into the target. "
                   "The default Code-lane Live UAT: proves capture, ASR, polish and delivery still work.",
        "verdict": "app.log: `Pipeline timing TOTAL` + the CORRECTION_DEBUG chain; expected token in the final text",
        "audio": True,
        "needs": "one debug instance of THIS worktree's build; BlackHole 2ch + SwitchAudioSource; Accessibility",
    },
    "ptt": {
        "function": "test_ptt",
        "purpose": "Hold the configured push-to-talk key for the audio's duration; verifies overlay states and delivery.",
        "verdict": "app.log completion marker + overlay states seen; binding resolved by ptt_binding (refuses on doubt, #1997)",
        "audio": True,
        "needs": "push-to-talk mode in Settings; BlackHole 2ch + SwitchAudioSource; Accessibility",
    },
    "learn-from-edits": {
        # Script-backed (#996): a multi-case drill with its own restore, not one
        # wispr_eyes call. `uat.py run learn-from-edits --run-dir D --export E`
        # delegates to the script and returns its exit code.
        "script": "learn_from_edits_uat.py",
        "export": True,
        "purpose": "Learn-from-edits end to end on the real Debug app: dictate into TextEdit, fix a misheard word "
                   "through accessibility, card Accept / Reject / expiry into Pending, Pending Accept, the learned "
                   "word on the next take, a negative control, toggle off, and a new recording cancelling a watch.",
        "verdict": "app.log `[LearnFromEdits] learn_*` tokens per arm plus custom-words.json / correction-proposals.json "
                   "content; exit 0 PASS, 1 FAIL, 2 INSTRUMENT, 3 restore unverified (overrides all)",
        "audio": True,
        "needs": "screen unlocked and hands off; one debug instance of THIS worktree's build or none; BlackHole 2ch "
                 "installed (the drill routes audio through it and restores); --export <locked candidate fp32 dir>",
    },
    "settings-search": {
        # Script-backed (#3545): seven searches from plan section 11.1 and three EnviousMeet ones (#4058), each typed into the
        # sidebar field and pressed, with the arrival read from the log.
        "script": "settings_search_uat.py",
        "purpose": "Settings search end to end on the real Debug app: from a starting page, type a search, press "
                   "the result, and confirm the app stays up, a new `arrival landed=` line names that result and the "
                   "selected page and tab are its destination. Includes the Self-Learning Dictionary search that "
                   "crashed the dev build (#3545). Navigation only: nothing is switched or saved.",
        "verdict": "app.log `[SettingsMap] arrival landed=<kind> entry=<id>` per probe plus the selected sidebar page "
                   "and tab; exit 0 PASS, 1 FAIL, 2 INSTRUMENT",
        "audio": False,
        "needs": "one debug instance of THIS worktree's build with Debug Mode on (the arrival line is DEBUG-only); "
                 "Settings window reachable; Accessibility",
    },
    "meeting": {
        # Script-backed (#3972 plan section 11.1): EnviousMeet through the dev-control door.
        "script": "meeting_uat.py",
        "purpose": "EnviousMeet on the real Debug app, one scenario per run (feature, crash, latency, memory): a "
                   "scripted two-voice call with dictations during it, live words, notes, the ready transcript "
                   "(call-track WER, speakers, echo), audio, summary and Delete audio; SIGKILL recovery; ASR time "
                   "during a meeting pass; footprint peak with a meeting recording.",
        "verdict": "the dev-control door's meeting replies plus record_tts's app.log reading per dictation; exit 0 "
                   "PASS, 1 FAIL, 2 COULD NOT TELL, 3 SETUP FAILED; receipt <run dir>/meeting-<scenario>.json",
        "audio": True,
        "needs": "one debug instance of THIS worktree's build with Debug Mode on; the dev-app lock; BlackHole 2ch + "
                 "SwitchAudioSource; the call-sound permission for the dev build; push-to-talk mode; "
                 "run_in_background",
    },
    "paste-check-app": {
        # Script-backed (#4047): does a dictation land in ONE named app, and what does the paste
        # check say there. `uat.py run paste-check-app --target <bundle id> --run-dir D`.
        "script": "paste_check_app_uat.py",
        "target": True,
        "purpose": "N silent dictations into the frontmost field of the --target app (the founder's saved dictations, "
                   "loudness-normalised, under a -80 dBFS noise floor): per take the paste route, the PASTE_LANDING "
                   "verdict and VALID/INVALID. For per-app paste rules (#3863); landing itself needs a screenshot.",
        "verdict": "one ROW per take (exactly one cascade into the app and one landing line, no failed take check) "
                   "and <run dir>/paste-check-app.json; exit 0 all valid, 1 any invalid, 2 setup or clipboard restore",
        "audio": True,
        "needs": "the target app running with its field in front; one debug instance of the build; the dev-app lock; "
                 "BlackHole 2ch + SwitchAudioSource; push-to-talk mode; saved dictations in dictation-audio/; ffmpeg",
    },
    "quality": {
        "function": "record_tts",
        "kwargs": {"until_terminal": True, "wait": 30.0},
        "purpose": "One dictation whose raw ASR and polished output are read from the log. For transcription/polish quality questions.",
        "verdict": "app.log CORRECTION_DEBUG rows, read WHOLE by uat.py verdict (record_tts's own `polished` field is one line, #2547)",
        "audio": True,
        "needs": "push-to-talk mode; BlackHole 2ch + SwitchAudioSource; Accessibility",
    },
    "silent-probe": {
        "function": "test_recording",
        "purpose": "Record 6 s of TRUE silence (plays a silent wav, not a TTS clip). The control for an occupied "
                   "room: words in the transcript mean someone is talking near the mic and every audio verdict this "
                   "session is suspect (#2123).",
        "verdict": "WORD COUNT of the raw transcript on a COMPLETED take; a failed take is inconclusive, not quiet",
        "audio": False,
        "needs": "Accessibility. Safe during someone's call: it plays only silence",
        # No static kwargs: `uat.py run silent-probe` and `preflight --silent-probe`
        # route through `run_silent_probe`, which feeds a real silent wav so the
        # hold stays 6 s and no speech service is invoked.
    },
}

# --------------------------------------------------------------------------
# Every public top-level name in wispr_eyes.py, with what a session may trust
# it for. Statuses:
#   recipe     - drives an end-to-end flow and returns a verdict; RECIPES may use it
#   primitive  - a building block; fine to call, produces no verdict on its own
#   unreliable - known to lie in a named way; use only with the note's workaround
#   broken     - returns a verdict for something that did not happen; never use
# Source of the judgments: code-tooling.md FACT: uat-tool-boundaries and the
# issues cited. Change the table when the code changes, never the other way.
# --------------------------------------------------------------------------
HARNESS_STATUS = {
    # recipes
    "test_recording":  {"status": "recipe", "issue": None, "note": "menu-driven; log verdict, clipboard fallback only when Debug Mode is off"},
    "test_ptt":        {"status": "recipe", "issue": None, "note": "needs run_in_background (CGEvent); FAIL with `asr_empty_despite_audio` usually means TTS went to a Bluetooth output"},
    "record_tts":      {"status": "recipe", "issue": "#2547", "note": "`polished` is ONE LINE; read multi-line output with uat.py verdict. focus_app takes an APP NAME, not a bundle id"},
    "test_cancel":     {"status": "broken", "issue": "code-tooling", "note": "cancels via a synthetic Escape, which does NOT reach the Carbon hotkey (code-tooling.md FACT: synthetic-escape-does-not-reach-a-carbon-hotkey), so it reports FAIL on a working app. Not a runnable recipe; cancel needs a human press until a real driver exists"},
    # broken / unreliable
    "test_hands_free": {"status": "broken", "issue": "#2409", "note": "drives the MENU and cannot engage hands-free lock; returns PASS for a gesture that never fired. Use double_press_record_key"},
    "test_all": {"status": "primitive", "issue": None, "note": 'chains scan(toggle=True); passes only when every surface row is OK (#3385: FAIL/BLOCKED rows fail it). A long AX sweep: informational, never a release gate'},
    "check": {"status": "primitive", "issue": None, "note": 'check(page, *labels, tab=None): nav(page, tab) + read(label). Returns a ReadResult (dict + .missing/.ok); RAISES NavigationError when the route does not land (#3385). AX read: informational'},
    "verify": {"status": "primitive", "issue": None, "note": 'verify(page, {label: expected}, tab=None): returns {label: VERIFIED/ISSUE/INFO/MISSING}; RAISES NavigationError when the route does not land (#3385). AX read, informational'},
    "scan": {"status": "primitive", "issue": None, "note": 'scans settings_nav.SCAN: 17 release surfaces (each Dictation Settings and App Settings tab explicit) + DEBUG Diagnostics + remembered-tab nav; rows OK/FAIL/BLOCKED, absent conditional controls N/A only when the condition is known false; pickers and option groups read inside the row their "?" names; each Dictionary section selected and read; PR3 reads five row-scoped keybinds, seven provider tiles, Keyword, and opens/cancels an empty snippet draft to inspect Trigger/Text to paste (#3385). Offline instrument control: settings_nav.py --self-test; live rows unverified until Settings UAT'},
    "check_ai_diagnostics": {"status": "primitive", "issue": None, "note": "Selects Apple Intelligence and observes selection before reading its status/diagnostics; restores the original provider. Refuses unless Apple Intelligence, EG-1 or S1-mini is selected (other providers do not restore their saved model state exactly). No Copy Diagnostics press. Offline wrapper controlled; live topology pending PR3 UAT"},
    "gift": {"status": "primitive", "issue": None, "note": "opens the toolbar caption and observes the new popover heading and both footer actions; close observes AXCancel disappearance; no update action or link is pressed; live unverified"},
    "nav": {"status": "primitive", "issue": None, "note": 'nav(page, tab=None) via settings_nav (#3385): rows found in the sidebar, tabs in the strip, success = row/tab read Selected afterwards; removed names (Transcription, Sounds, Microphone, Clipboard...) raise RouteError before any press. Instrument certified offline only; live AX topology pending Settings UAT'},
    "tap":             {"status": "primitive", "issue": None, "note": "the #2511 NOT FOUND for a button whose AXValue holds a state (Dictionary sub-tabs) is FIXED: matching reads every text attribute via _names(), display still reads the first via _txt(). Bound by the self-test's see()/tap() property row"},
    "look": {"status": "primitive", "issue": None, "note": 'look(page=None, tab=None): no arguments only observes; a tab needs its page. Exploration only; never a pass/fail source'},
    "see":             {"status": "primitive", "issue": None, "note": "PRINTS the tree and returns None; capture with redirect_stdout, never str(see())"},
    "clipboard":       {"status": "primitive", "issue": None, "note": "fallback signal only; verdicts come from app.log (RULE: uat-verdicts-from-app-log)"},
    # primitives
    "connect":         {"status": "primitive", "issue": None, "note": "attaches to WHATEVER holds the dev slot; uat.py preflight proves it is this worktree's build"},
    "health":          {"status": "primitive", "issue": None, "note": ""},
    "read":            {"status": "primitive", "issue": None, "note": ""},
    "read_cards": {"status": "primitive", "issue": None, "note": "groups style/pill/chime; reads the window CONTENT only (sidebar subtree excluded, #3385); selection = value's first clause is Selected"},
    "menu":            {"status": "primitive", "issue": None, "note": ""},
    "type_text":       {"status": "primitive", "issue": None, "note": "CGEvent: run_in_background"},
    "press_key":       {"status": "primitive", "issue": None, "note": "CGEvent: run_in_background"},
    "hold_key":        {"status": "primitive", "issue": None, "note": "CGEvent: run_in_background"},
    "scroll":          {"status": "primitive", "issue": None, "note": "CGEvent: run_in_background"},
    "wait_for":        {"status": "primitive", "issue": None, "note": ""},
    "select_word_at":  {"status": "primitive", "issue": None, "note": ""},
    "status_menu_snapshot_real": {"status": "primitive", "issue": "#3106", "note": "REAL CGEvent clicks open/close the status menu and read every row; never AXPress, because the Paste Last row samples its target in menuNeedsUpdate"},
    "click_status_menu_item_real": {"status": "primitive", "issue": "#3106", "note": "two REAL clicks; fails closed without a frame or on a disabled item"},
    "modifier_flags":  {"status": "primitive", "issue": None, "note": ""},
    "clear_modifier_flags": {"status": "primitive", "issue": None, "note": "after any CGEvent drive that could leave a modifier stuck"},
    "acquisition_verdict": {"status": "primitive", "issue": None, "note": "selection-acquisition route reading"},
    "screenshot":      {"status": "primitive", "issue": None, "note": "needs Screen Recording; WINDOW capture, never full screen"},
    "reach_diagnostic": {"status": "primitive", "issue": "#3764", "note": "why a control was not found: window off-desktop/hidden (window server lists it, AX does not; relaunch the dev app) or the UI changed; nav() prints it on failure. Ends with the repair-then-continue line"},
    "zoom":            {"status": "primitive", "issue": None, "note": ""},
    "record":          {"status": "primitive", "issue": None, "note": "screen video around a flow; pick the frame afterwards (README)"},
    "Recording":       {"status": "primitive", "issue": None, "note": "context manager behind record()"},
    "batch":           {"status": "primitive", "issue": None, "note": ""},
    "begin_test":      {"status": "primitive", "issue": None, "note": ""},
    "end_test":        {"status": "primitive", "issue": None, "note": ""},
    "close_window":    {"status": "primitive", "issue": None, "note": ""},
    "switch_backend": {"status": "primitive", "issue": None, "note": "#3990: writes selectedBackend through the dev control door (no Settings window) and polls status until selected == active == name, switchPhase idle; not_installed (choice put back) and failed raise; pipeline_active/recovery/loading are waited out to `wait`. Convergence, not readiness: recording oracles still decide the first take"},
    "choose_engine":   {"status": "primitive", "issue": None, "note": "on Dictation Settings > Engine: open Change in the SPEECH MODEL card, press the row of the named model (Parakeet Ultra, Cohere Large, Cohere Small, Whisper), prove the list closed and the card names it in use (#3385, #5414). Refuses a row whose action is not Use, so it never starts a download. Only for tests of the Engine screen itself; elsewhere switch_backend"},
    "door":            {"status": "primitive", "issue": "#3990", "note": "dev_control.DoorClient for the app connect() drives: pid, launch and executable pinned across calls and checked before every change; values() reads one settings list; changes need the dev-app lock"},
    "read_input_choice": {"status": "primitive", "issue": None, "note": "Microphone SCREEN tests only (the rig pins through the door, #3990). Microphone's STORED choice as InputChoice(uid, shown): uid from the shared preference preferredInputDeviceIDOverride ('' = Auto), never display text; refuses unreadable/ambiguous originals (#3385)"},
    "select_input_choice": {"status": "primitive", "issue": None, "note": "choose Auto or a device in the Input device control's OWN menu and prove the stored UID took it; AX cancel, never Escape (#3385). Native menu AX pending live UAT"},
    "restore_input_choice": {"status": "primitive", "issue": None, "note": "put back a captured InputChoice and prove the stored UID equals the captured one (#3385)"},
    "ReadResult":      {"status": "primitive", "issue": None, "note": "check()'s dict with .missing/.ok (#3385)"},
    "tts":             {"status": "primitive", "issue": None, "note": "OpenAI echo by default; macOS say offline; NEVER for non-English (Azure)"},
    "press_record_key": {"status": "primitive", "issue": None, "note": ""},
    "single_press_record_key": {"status": "primitive", "issue": None, "note": ""},
    "double_press_record_key": {"status": "primitive", "issue": None, "note": "the working hands-free gesture; retries and reads its own markers"},
    "stop_after_short_hold": {"status": "primitive", "issue": None, "note": ""},
    "log_lines_since": {"status": "primitive", "issue": None, "note": "rotation-proof reader of STAMPED lines; for content use log_entries_since"},
    "log_entries_since": {"status": "primitive", "issue": None, "note": "rotation-proof reader that keeps multi-line CORRECTION_DEBUG blocks whole; the content reader"},
    "launch_banners_since": {"status": "primitive", "issue": None, "note": "debug-build + Debug Mode proof"},
    "count_launch_banners": {"status": "primitive", "issue": None, "note": ""},
    "instances_stayed_single": {"status": "primitive", "issue": None, "note": ""},
    "list_scenarios":  {"status": "primitive", "issue": None, "note": "fault-injection menu (SCENARIOS.md)"},
    "run_scenario":    {"status": "primitive", "issue": None, "note": "needs the debug build launched with EW_FAULT_INJECTION=1"},
    "record_with_fault": {"status": "primitive", "issue": None, "note": ""},
}

# --------------------------------------------------------------------------
# Where the written recipes live. Gitignored files are reached through the MAIN
# worktree, because a feature worktree has no `.claude/` at all and a relative
# read there returns "no such file" (validation-discipline.md silent-empty table).
# --------------------------------------------------------------------------
DOC_FILES = (
    ".claude/knowledge/uat-testing.md",
    ".claude/rules/code-uat.md",
    ".claude/rules/code-tooling.md",
)
HEADING = re.compile(r"^## (FACT|RULE|PROC): (.*)$")
SCENARIO_HEADING = re.compile(r"^### (\S+)")


class DocsUnreadable(RuntimeError):
    pass


def main_worktree(start=HERE):
    """Absolute path of the MAIN worktree for the repo containing `start`.
    `git worktree list --porcelain` prints the main worktree first."""
    try:
        out = subprocess.run(["git", "-C", start, "worktree", "list", "--porcelain"],
                             capture_output=True, text=True, timeout=10, check=True).stdout
    except (OSError, subprocess.SubprocessError) as e:
        raise DocsUnreadable(f"git worktree list failed: {e}")
    for line in out.splitlines():
        if line.startswith("worktree "):
            return line[len("worktree "):].strip()
    raise DocsUnreadable("git worktree list printed no worktree line")


def doc_index(main_root=None, scenarios_md=SCENARIOS_MD):
    """[(file, line, heading)] for every recipe heading. Raises DocsUnreadable
    naming the first missing file: an EMPTY index would read as 'no recipes',
    which is the failure this whole module exists to stop."""
    root = main_root or main_worktree()
    entries = []
    for rel in DOC_FILES:
        path = os.path.join(root, rel)
        try:
            with open(path, encoding="utf-8", errors="replace") as fh:
                for n, line in enumerate(fh, 1):
                    m = HEADING.match(line.rstrip("\n"))
                    if m:
                        entries.append((rel, n, f"{m.group(1)}: {m.group(2)}"))
        except OSError:
            raise DocsUnreadable(path)
    try:
        with open(scenarios_md, encoding="utf-8", errors="replace") as fh:
            for n, line in enumerate(fh, 1):
                m = SCENARIO_HEADING.match(line)
                if m:
                    entries.append(("Tests/RuntimeUAT/SCENARIOS.md", n, f"SCENARIO: {m.group(1)}"))
    except OSError:
        raise DocsUnreadable(scenarios_md)
    return entries


def public_names(path=WISPR_EYES):
    """Top-level public def/class names of wispr_eyes.py by STATIC parse."""
    tree = ast.parse(open(path, encoding="utf-8").read(), filename=path)
    return sorted(n.name for n in tree.body
                  if isinstance(n, (ast.FunctionDef, ast.AsyncFunctionDef, ast.ClassDef))
                  and not n.name.startswith("_"))


# ---------------------------------------------------------------- printing --

def render(entries=None, include_docs=True):
    lines = ["== RECIPES (uat.py run <id>) =="]
    for rid, r in RECIPES.items():
        target = f"{r['function']}()" if "function" in r else f"script {r['script']}"
        lines.append(f"  {rid:13} -> {target}  [{'audio' if r['audio'] else 'no audio'}]")
        lines.append(f"      {r['purpose']}")
        lines.append(f"      verdict: {r['verdict']}")
        lines.append(f"      needs:   {r['needs']}")
    lines.append("")
    lines.append("== HARNESS FUNCTION STATUS (Tests/RuntimeUAT/wispr_eyes.py) ==")
    order = {"recipe": 0, "broken": 1, "unreliable": 2, "primitive": 3}
    for name, row in sorted(HARNESS_STATUS.items(), key=lambda kv: (order[kv[1]["status"]], kv[0])):
        tag = row["status"].upper() + (f" {row['issue']}" if row["issue"] else "")
        note = f"  - {row['note']}" if row["note"] else ""
        lines.append(f"  {tag:18} {name}{note}")
    if include_docs:
        lines.append("")
        lines.append("== WRITTEN RECIPES (read the entry with: sed -n '<line>,+40p' <main-worktree>/<file>) ==")
        for rel, n, heading in entries or []:
            lines.append(f"  {rel}:{n}  {heading}")
    return "\n".join(lines)


# ---------------------------------------------------------------- self-test --

def _self_test():
    import tempfile
    failures, ran = [], []

    def check(name, cond):
        print(("  PASS  " if cond else "  FAIL  ") + name)
        ran.append(name)
        if not cond:
            failures.append(name)

    names = set(public_names())
    rows = set(HARNESS_STATUS)
    missing = sorted(names - rows)
    stale = sorted(rows - names)
    check(f"every public wispr_eyes name has a status row (missing: {missing})", not missing)
    check(f"every status row names a live function (stale: {stale})", not stale)
    check("statuses are from the closed set",
          all(r["status"] in ("recipe", "primitive", "unreliable", "broken") for r in HARNESS_STATUS.values()))
    check("broken/unreliable rows cite an issue",
          all(r["issue"] for r in HARNESS_STATUS.values() if r["status"] in ("broken", "unreliable")))
    check("every function-backed recipe is a `recipe`-status row",
          all(HARNESS_STATUS.get(r["function"], {}).get("status") == "recipe"
              for r in RECIPES.values() if "function" in r))
    check("every recipe is function-backed XOR script-backed",
          all(("function" in r) != ("script" in r) for r in RECIPES.values()))
    check("every script-backed recipe names a script beside this catalog",
          all(os.path.isfile(os.path.join(HERE, r["script"])) for r in RECIPES.values() if "script" in r))
    check("learn-from-edits is script-backed", RECIPES["learn-from-edits"].get("script") == "learn_from_edits_uat.py")
    check("only learn-from-edits needs --export",
          [rid for rid, r in RECIPES.items() if r.get("export")] == ["learn-from-edits"])
    check("settings-search is script-backed", RECIPES["settings-search"].get("script") == "settings_search_uat.py")
    check("meeting is script-backed", RECIPES["meeting"].get("script") == "meeting_uat.py")
    check("only paste-check-app takes --target as its app",
          [rid for rid, r in RECIPES.items() if r.get("target")] == ["paste-check-app"])
    check("quality waits for its take to finish, including slow polish (#5013)",
          RECIPES["quality"].get("kwargs", {}).get("until_terminal") is True
          and RECIPES["quality"].get("kwargs", {}).get("wait", 0) > 10)
    check("recipe ids are shell-safe", all(re.fullmatch(r"[a-z][a-z0-9-]*", rid) for rid in RECIPES))
    check("test_hands_free is broken (#2409)", HARNESS_STATUS["test_hands_free"]["status"] == "broken")

    with tempfile.TemporaryDirectory() as tmp:
        for rel in DOC_FILES:
            os.makedirs(os.path.dirname(os.path.join(tmp, rel)), exist_ok=True)
            with open(os.path.join(tmp, rel), "w") as fh:
                fh.write("# x\n\n## FACT: planted-heading\nbody\n## not a heading\n")
        scen = os.path.join(tmp, "SCENARIOS.md")
        with open(scen, "w") as fh:
            fh.write("# s\n### A1_planted (Lane A)\n")
        idx = doc_index(tmp, scen)
        check("doc_index finds planted headings with line numbers",
              len(idx) == len(DOC_FILES) + 1 and idx[0][1] == 3 and idx[-1][2] == "SCENARIO: A1_planted")
        os.remove(os.path.join(tmp, DOC_FILES[1]))
        try:
            doc_index(tmp, scen)
            check("doc_index raises on a missing file", False)
        except DocsUnreadable as e:
            check("doc_index raises on a missing file (names it)", DOC_FILES[1] in str(e))

    check("render() lists every recipe id", all(rid in render([], False) for rid in RECIPES))

    total = len(ran)
    if failures:
        print(f"\nuat_catalog self-test: {len(failures)} of {total} FAILED")
        return 1
    print(f"\nuat_catalog self-test: {total}/{total} passed")
    return 0


if __name__ == "__main__":
    if "--self-test" in sys.argv:
        sys.exit(_self_test())
    if "--names" in sys.argv:
        print("\n".join(RECIPES))
        sys.exit(0)
    try:
        print(render(doc_index()))
    except DocsUnreadable as e:
        print(render([], False))
        print(f"\nDOCS UNREADABLE: {e}", file=sys.stderr)
        sys.exit(3)
