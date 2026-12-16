"""Settings search arrival on the real Debug app (#3545 plan section 11.1).

    python3 Tests/RuntimeUAT/settings_search_uat.py --run-dir <existing dir> [--only <probe name>]
    python3 Tests/RuntimeUAT/uat.py run settings-search --run-dir <existing dir>
    python3 Tests/RuntimeUAT/settings_search_uat.py --self-test

Each probe starts on a Settings page (and tab), types a search into the sidebar's search field
through accessibility (AXValue), presses the named result row (AXPress) and then reads what the
app did: the process is still alive, a NEW `arrival landed=<kind> entry=<id> at=<id>` line for
that result is in `app.log` (written by the Debug build's `SettingsArrivalModifier`, category
`SettingsMap`), and the selected sidebar page (and tab, where the route table names tabs) is
the result's destination. Searching only navigates: no probe presses a setting or an action.

Every wait is bounded and ends on the observation it waits for. A probe whose own driving step
cannot be done (no search field, no result row, navigation refused) is INSTRUMENT, not FAIL.

Before the probes, the order check (#5406) types a few searches, the first one before the search
data has loaded, and fails when a row that was on screen moved or the wrong row came first. It
leaves two pictures of the list for a person: `search-list.png` and `search-list-down.png` (after
nine presses of Down).

Exit: 0 every probe PASS, 1 a probe FAIL, 2 an INSTRUMENT problem and no FAIL. Receipts:
<run dir>/settings-search.json (one row per probe) and the console.
"""
import argparse
import datetime as _dt
import json
import os
import re
import subprocess
import sys

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE)

# The seven probes of plan section 11.1, three EnviousMeet tab probes (#4058) and three #4105 rows. `row_has` is extra text the result row must also show
# when the title alone is ambiguous. `landings` are the (rung, anchor id) pairs this probe
# accepts, from the Settings Map: the result's own target (a choice's target is its parent
# control), or for a row the current state can hide, its declared fallbacks and section.
# `dest_tab` on Dictionary is the selected section of its rail.
PROBES = [
    {"name": "self-learning-dictionary", "page": "Dictionary", "tab": None,
     "query": "self-learning", "title": "Learn new words", "row_has": None,
     "entry": "selfLearningDictionary", "dest_page": "Dictionary", "dest_tab": "Self-Learning",
     "landings": {("target", "selfLearningDictionary")}},
    {"name": "unload-model-from-clipboard", "page": "Dictation Settings", "tab": "Clipboard",
     "query": "unload model", "title": "Unload model after", "row_has": None,
     "entry": "unloadModel", "dest_page": "Dictation Settings", "dest_tab": "Engine",
     "landings": {("target", "unloadModel")}},
    {"name": "auto-copy-from-engine", "page": "Dictation Settings", "tab": "Engine",
     "query": "auto-copy", "title": "Auto-copy to clipboard", "row_has": None,
     "entry": "autoCopyToClipboard", "dest_page": "Dictation Settings", "dest_tab": "Clipboard",
     "landings": {("target", "autoCopyToClipboard")}},
    {"name": "microphone-tab-from-keybinds", "page": "Keybinds", "tab": None,
     "query": "microphone", "title": "Microphone", "row_has": "Dictation",
     "entry": "dictation.tab.microphone", "dest_page": "Dictation Settings",
     "dest_tab": "Microphone", "landings": {("target", "dictation.tab.microphone")}},
    {"name": "enable-dictionary-from-app-settings", "page": "App Settings", "tab": "Appearance",
     "query": "enable dictionary", "title": "Enable Dictionary", "row_has": None,
     "entry": "enableDictionary", "dest_page": "Dictionary", "dest_tab": None,
     "landings": {("target", "enableDictionary")}},
    {"name": "chime-choice-from-engine", "page": "Dictation Settings", "tab": "Engine",
     "query": "dust mote", "title": "Dust Mote", "row_has": None,
     "entry": "recordingChime.dustMote", "dest_page": "Dictation Settings", "dest_tab": "Chimes",
     "landings": {("target", "recordingChime")}},
    # Save shows only while a key is being typed; with no draft the row is hidden and the
    # arrival lands on a lower rung of its ladder. The probe never types or saves a key.
    {"name": "api-key-save", "page": "AI Polish", "tab": None,
     "query": "api key save", "title": "Save", "row_has": None,
     "entry": "apiKey.save", "dest_page": "AI Polish", "dest_tab": None,
     "landings": {("target", "apiKey.save"), ("fallback", "aiPolishProvider"),
                  ("fallback", "enableAIPolish"), ("section", "aiPolish.providerSection")}},
    # #4058: the EnviousMeet tabs. A row on another tab, and a tab node from another page.
    {"name": "notice-calls-from-meet-general", "page": "EnviousMeet", "tab": "General",
     "query": "notice calls", "title": "Notice calls in", "row_has": None,
     "entry": "meetingCallApps", "dest_page": "EnviousMeet", "dest_tab": "Call Apps",
     "landings": {("target", "meetingCallApps")}},
    {"name": "only-my-voice-from-meet-call-apps", "page": "EnviousMeet", "tab": "Call Apps",
     "query": "only my voice", "title": "Record only my voice", "row_has": None,
     "entry": "meetingCaptureCallSound", "dest_page": "EnviousMeet", "dest_tab": "General",
     "landings": {("target", "meetingCaptureCallSound")}},
    {"name": "meet-permissions-tab-from-keybinds", "page": "Keybinds", "tab": None,
     "query": "enviousmeet permissions", "title": "Permissions", "row_has": "EnviousMeet",
     "entry": "meetings.tab.permissions", "dest_page": "EnviousMeet", "dest_tab": "Permissions",
     "landings": {("target", "meetings.tab.permissions")}},
    # #4105 / #4320: the Live Preview (formerly Live words) and Transcript language rows, and an
    # engine choice, which lands on its row (the choice's target is its parent control). #4320
    # founder decision 9: "live preview" shows both dictation's and EnviousMeet's; each probe
    # names its own row (EnviousMeet's by its breadcrumb) so one cannot pass on the other's.
    {"name": "live-preview-meeting-from-keybinds", "page": "Keybinds", "tab": None,
     "query": "live preview", "title": "Live Preview", "row_has": "EnviousMeet",
     "entry": "meetingLiveWords", "dest_page": "EnviousMeet", "dest_tab": "Transcription",
     "landings": {("target", "meetingLiveWords")}},
    {"name": "live-preview-dictation-from-keybinds", "page": "Keybinds", "tab": None,
     "query": "live preview", "title": "Show words while you speak", "row_has": None,
     "entry": "livePreview", "dest_page": "Dictation Settings", "dest_tab": "Live Preview",
     "landings": {("target", "livePreview")}},
    {"name": "transcript-language-from-meet-call-apps", "page": "EnviousMeet", "tab": "Call Apps",
     "query": "transcript language", "title": "Transcript language", "row_has": None,
     "entry": "meetingTranscriptLanguage", "dest_page": "EnviousMeet", "dest_tab": "Transcription",
     "landings": {("target", "meetingTranscriptLanguage")}},
    {"name": "live-preview-universal-from-engine", "page": "Dictation Settings", "tab": "Engine",
     "query": "universal live preview meeting", "title": "Universal", "row_has": "EnviousMeet",
     "entry": "meetingLiveWords.universal", "dest_page": "EnviousMeet", "dest_tab": "Transcription",
     "landings": {("target", "meetingLiveWords")}},
    # #4841: the silent-microphone warning switch, found by what a user calls it.
    {"name": "silent-mic-warning-from-keybinds", "page": "Keybinds", "tab": None,
     "query": "silent microphone", "title": "Warn when the microphone is silent", "row_has": None,
     "entry": "silentMicWarning", "dest_page": "Dictation Settings", "dest_tab": "Microphone",
     "landings": {("target", "silentMicWarning")}},
]

# #5406: (search, title its first row must have or None). The first one runs on the app as launched.
ORDER_SEARCHES = [("polish", None), ("polish", None), ("shortcut", "Start / stop recording"),
                  ("Tastenkürzel", "Start / stop recording"), ("raccourci", "Start / stop recording"),
                  ("atajo", "Start / stop recording")]


def moved(lists):
    """The first pair of consecutive lists where a shown row changed place, or None."""
    for before, after in zip(lists, lists[1:]):
        if after[:len(before)] != before:
            return before, after
    return None


def order_check(w, u, run_dir):
    """Types ORDER_SEARCHES and watches each list for four seconds. Returns one row per search."""
    def instrument(reason):
        return [{"name": "order", "outcome": "INSTRUMENT", "reason": reason}]

    if not w.nav("App Settings", "Appearance"):
        return instrument("navigation to the starting page was refused")
    ax = w._ax()
    placeholders = tuple(t.casefold() for t in ax.terms("Search settings"))
    fields = [e for e in u.find_all_elements(w._app, role="AXTextField")
              if (u.get_attr(e, "AXPlaceholderValue") or "").casefold().startswith(placeholders)]
    if len(fields) != 1:
        return instrument(f"expected one search field, found {len(fields)}")
    field = fields[0]
    print(f"search field focused before any search: {u.get_attr(field, 'AXFocused')}")
    page_buttons = {_label(u, b).strip() for b in u.find_all_elements(w._app, role="AXButton")}

    def shown():
        labels = (_label(u, b).strip() for b in u.find_all_elements(w._app, role="AXButton"))
        return [label for label in labels if label and label not in page_buttons and ", " in label]

    rows = []
    for number, (query, first) in enumerate(ORDER_SEARCHES):
        u.set_attr(field, "AXFocused", True)
        u.set_attr(field, "AXValue", "")
        u.wait_for_condition(lambda: not shown(), timeout=2.0, description="the list to close")
        u.set_attr(field, "AXValue", query)
        lists, began = [], _dt.datetime.now()
        while (_dt.datetime.now() - began).total_seconds() < 4:
            now = shown()
            if now and (not lists or lists[-1] != now):
                lists.append(now)
        row = {"name": f"order-{number}-{query}", "lists": lists}
        change = moved(lists)
        if not lists:
            row.update(outcome="FAIL", reason="no result row")
        elif change:
            row.update(outcome="FAIL", reason=f"a shown row moved: {change[0][:5]} -> {change[1][:5]}")
        elif first and not any(lists[0][0].startswith(t) for t in ax.terms(first)):
            row.update(outcome="FAIL", reason=f"first row is {lists[0][0]!r}, expected {first!r}")
        else:
            row.update(outcome="PASS", reason=f"{len(lists)} list(s), first row {lists[0][0]!r}")
        rows.append(row)
        if query == "shortcut":
            w.screenshot(os.path.join(run_dir, "search-list.png"))
            for _ in range(9):
                w.press_key("down")
            w.screenshot(os.path.join(run_dir, "search-list-down.png"))
    u.set_attr(field, "AXValue", "")
    return rows


ARRIVAL = re.compile(r"arrival landed=(\w+) entry=(\S+) at=(\S+)( upgrade=true)?")


def arrival_lines(lines, entry):
    """The arrival lines for `entry` in `lines`, oldest first, as (kind, at, upgrade)."""
    found = []
    for line in lines:
        m = ARRIVAL.search(line)
        if m and m.group(2) == entry:
            found.append((m.group(1), m.group(3), bool(m.group(4))))
    return found


def verdict(probe, alive, arrivals, page, tab):
    """PASS / FAIL with the reason, from what the run observed."""
    if not alive:
        return "FAIL", "the app is no longer running"
    if not arrivals:
        return "FAIL", "no arrival line for this result was logged"
    kind, anchor, _ = arrivals[-1]
    if (kind, anchor) not in probe["landings"]:
        return "FAIL", f"unexpected landing {(kind, anchor)!r}, expected one of {sorted(probe['landings'])}"
    if page != probe["dest_page"]:
        return "FAIL", f"the selected page is {page!r}, expected {probe['dest_page']!r}"
    if probe["dest_tab"] is not None and tab != probe["dest_tab"]:
        return "FAIL", f"the selected tab is {tab!r}, expected {probe['dest_tab']!r}"
    return "PASS", f"landed on {kind}"


def _label(u, el):
    return " ".join(str(u.get_attr(el, a) or "") for a in ("AXTitle", "AXDescription", "AXValue"))


def run_probe(probe, w, u, sn, pid):
    row = {"name": probe["name"], "start": [probe["page"], probe["tab"]], "query": probe["query"],
           "entry": probe["entry"]}

    def instrument(reason):
        row.update(outcome="INSTRUMENT", reason=reason)
        return row

    if not w.nav(probe["page"], probe["tab"]):
        return instrument("navigation to the starting page was refused")
    # Labels in every shipped interface language (the app may run in German).
    ax = w._ax()
    placeholders = tuple(t.casefold() for t in ax.terms("Search settings"))
    titles = [t for t in ax.terms(probe["title"])]
    hints = None if probe["row_has"] is None else ax.terms(probe["row_has"])
    fields = [e for e in u.find_all_elements(w._app, role="AXTextField")
              if (u.get_attr(e, "AXPlaceholderValue") or "").casefold().startswith(placeholders)]
    if len(fields) != 1:
        return instrument(f"expected one search field, found {len(fields)}")
    field = fields[0]
    u.set_attr(field, "AXFocused", True)
    u.set_attr(field, "AXValue", "")
    # The log is stamped to the second and its reader folds identical lines, so the search starts
    # in a fresh second: every arrival line in the window was written after this point.
    start = _dt.datetime.now().astimezone().replace(microsecond=0) + _dt.timedelta(seconds=1)
    if not u.wait_for_condition(lambda: _dt.datetime.now().astimezone() >= start, timeout=2.0,
                                interval=0.01, description="a fresh log second"):
        return instrument("could not start in a fresh log second")
    u.set_attr(field, "AXValue", probe["query"])

    def matching_rows():
        rows, titled = [], []
        for b in u.find_all_elements(w._app, role="AXButton"):
            label = _label(u, b).strip()  # an empty AXTitle leaves a space in front
            if any(label.startswith(t) or (" " + t) in (" " + label) for t in titles) and (
                    hints is None or any(h in label for h in hints)):
                rows.append((b, label))
                if any(label.startswith(t) for t in titles):
                    titled.append((b, label))
        return titled, rows

    found = {}

    def titled_shown():
        found["titled"], found["rows"] = matching_rows()
        return bool(found["titled"])

    # A row whose own title is the probe's beats one that only shows it in its path
    # ("Forget learning memory, Dictionary › Self-Learning › Learn new words", #5007). Results
    # arrive in two passes, so wait for a titled row before settling for a path match.
    u.wait_for_condition(titled_shown, timeout=5.0, description="a result row titled by the probe")
    chosen = found.get("titled") or found.get("rows")
    if not chosen:
        return instrument(f"no result row titled {probe['title']!r}")
    element, label = chosen[0]
    row["chosen_row"] = label.strip()
    u.perform_action(element, "AXPress")

    def arrived():
        found["arrivals"] = arrival_lines(w.log_lines_since(start), probe["entry"])
        return bool(found["arrivals"])

    u.wait_for_condition(arrived, timeout=8.0, interval=0.3, description="arrival line")
    alive = subprocess.run(["ps", "-p", str(pid)], capture_output=True).returncode == 0
    arrivals = found.get("arrivals", [])
    page = tab = None
    if alive:
        ax = w._ax()
        root = w._app
        side = sn.sidebar(ax, root)
        selected = [p for p in sn.PAGES
                    if sn.selection_state(ax, ax.get_attr(sn.unique_control(ax, side, p), "AXValue"))]
        page = selected[0] if len(selected) == 1 else None
        if page == "Dictionary":
            tab = sn.selected_section(ax, root)
        elif page in sn.TABS:
            tab = sn.current_tab(ax, root, page)
    outcome, reason = verdict(probe, alive, arrivals, page, tab)
    row.update(outcome=outcome, reason=reason, alive=alive, arrivals=arrivals,
               selected=[page, tab], log_window_start=start.isoformat())
    u.set_attr(field, "AXValue", "")
    return row


def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("--run-dir")
    parser.add_argument("--only", choices=[p["name"] for p in PROBES])
    parser.add_argument("--self-test", action="store_true")
    args = parser.parse_args(argv)
    if args.self_test:
        return _self_test()
    if not args.run_dir or not os.path.isdir(args.run_dir):
        print("REFUSED: pass --run-dir <existing directory>")
        return 2
    import settings_nav as sn
    import ui_helpers as u
    import wispr_eyes as w
    w.connect()
    pid = w._pid
    rows = [] if args.only else order_check(w, u, args.run_dir)
    for row in rows:
        print(f"{row['outcome']:<10} {row['name']}: {row['reason']}")
    for probe in PROBES:
        if args.only and probe["name"] != args.only:
            continue
        row = run_probe(probe, w, u, sn, pid)
        rows.append(row)
        print(f"{row['outcome']:<10} {row['name']}: {row.get('reason')} "
              f"selected={row.get('selected')} arrivals={row.get('arrivals')}")
        if row.get("alive") is False:
            break
    with open(os.path.join(args.run_dir, "settings-search.json"), "w") as fh:
        json.dump({"pid": pid, "probes": rows}, fh, indent=2)
    outcomes = {r["outcome"] for r in rows}
    if "FAIL" in outcomes:
        return 1
    if "INSTRUMENT" in outcomes or not rows:
        return 2
    return 0


def _self_test():
    failures = []

    def check(name, cond):
        print(("  PASS  " if cond else "  FAIL  ") + name)
        if not cond:
            failures.append(name)

    lines = [
        "[2026-10-09 01:00:00] [SettingsMap] arrival landed=section entry=apiKey.save at=aiPolish.providerSection",
        "[2026-10-09 01:00:01] [SettingsMap] arrival landed=target entry=apiKey.save at=apiKey.save upgrade=true",
        "[2026-10-09 01:00:02] [SettingsMap] arrival landed=target entry=other at=other",
    ]
    check("arrival lines are read per entry, in order, with the upgrade flag",
          arrival_lines(lines, "apiKey.save") == [("section", "aiPolish.providerSection", False),
                                                  ("target", "apiKey.save", True)])
    check("no line for another entry", arrival_lines(lines, "missing") == [])
    probe = PROBES[1]
    good = [("target", "unloadModel", False)]
    check("dead app fails", verdict(probe, False, good, "Dictation Settings", "Engine")[0] == "FAIL")
    check("no arrival fails", verdict(probe, True, [], "Dictation Settings", "Engine")[0] == "FAIL")
    check("wrong rung fails", verdict(probe, True, [("section", "unloadModel", False)], "Dictation Settings", "Engine")[0] == "FAIL")
    check("wrong anchor fails", verdict(probe, True, [("target", "unloadModel.never", False)], "Dictation Settings", "Engine")[0] == "FAIL")
    check("wrong page fails", verdict(probe, True, good, "Keybinds", None)[0] == "FAIL")
    check("wrong tab fails", verdict(probe, True, good, "Dictation Settings", "Clipboard")[0] == "FAIL")
    check("the right rung, anchor, page and tab pass", verdict(probe, True, good, "Dictation Settings", "Engine")[0] == "PASS")
    check("the last line decides (an upgrade to the row passes)",
          verdict(probe, True, [("section", "section.engineShared", False)] + [("target", "unloadModel", True)],
                  "Dictation Settings", "Engine")[0] == "PASS")
    dictionary = PROBES[0]
    sld = [("target", "selfLearningDictionary", False)]
    check("Dictionary: the wrong section fails", verdict(dictionary, True, sld, "Dictionary", "Your Words")[0] == "FAIL")
    check("Dictionary: Self-Learning passes", verdict(dictionary, True, sld, "Dictionary", "Self-Learning")[0] == "PASS")
    chime = PROBES[5]
    check("a choice lands on its parent control", verdict(chime, True, [("target", "recordingChime", False)], "Dictation Settings", "Chimes")[0] == "PASS")
    save = PROBES[6]
    check("Save hidden: its declared section passes",
          verdict(save, True, [("section", "aiPolish.providerSection", False)], "AI Polish", None)[0] == "PASS")
    check("Save: an undeclared landing fails",
          verdict(save, True, [("landing", "page.aiPolish", False)], "AI Polish", None)[0] == "FAIL")
    check("a row added below does not count as a move", moved([["a", "b"], ["a", "b", "c"]]) is None)
    check("a row that changes place is a move", moved([["a", "b"], ["b", "a"]]) is not None)
    check("a row that disappears is a move", moved([["a", "b"], ["a"]]) is not None)
    check("fifteen probes with unique names", len(PROBES) == 15 and len({p["name"] for p in PROBES}) == 15)
    print("self-test:", "FAIL" if failures else "PASS")
    return 1 if failures else 0


if __name__ == "__main__":
    sys.exit(main())
